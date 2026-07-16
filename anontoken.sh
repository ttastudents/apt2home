#!/usr/bin/env bash
# anontoken.sh — single-file portable installer for the proot + root wrapper
#
# Installs `proot` (binary) and `root` (bash wrapper) into $HOME/bin/
# WITHOUT requiring sudo. After install, `root` gives you fake-root shell,
# `root install <pkg>` extracts apt packages into ~/sysroot (apt2home-style),
# and bind-mounted apt tooling works against fake state dirs in ~/.fake-sys.
#
# Usage:
#   bash anontoken.sh           # install (idempotent; refreshes wrapper always)
#   bash anontoken.sh --force   # force re-download of proot even if present
#
# Strategies tried (in order):
#   A. sudo apt-get install proot libtalloc2   (if passwordless sudo works)
#   B. dynamic discovery: curl <pool>/ + grep proot_*_${ARCH}.deb from latest
#      listing, then dpkg-deb -x (fallback; no sudo, only network)
#   C. manual instructions (printed on failure)
#
# Files produced:
#   $HOME/bin/proot                       pre-built proot ELF
#   $HOME/bin/lib/libtalloc.so.2          samba talloc (proot's only .so dep)
#   $HOME/bin/root                        bash wrapper
#   $HOME/.fake-sys/, $HOME/sysroot/      created on first `root` invocation
#
# Override URLs (skips dynamic discovery):
#   PROOT_DEB_URL=https://... TALLOC_DEB_URL=https://... bash anontoken.sh --force
#
# After install:
#   root --help
#   root cmd whoami                                     # → root
#   root cmd 'apt-get update 2>&1 | tail -3'            # works (apt2home)
#   root install htop                                   # download + extract into ~/sysroot
#   root cmd htop --version                             # runs from sysroot
#
# Limitations:
#   - Currently Ubuntu 24.04 amd64 / Debian amd64 (dynamic URL works for arm64 too
#     because grep uses $ARCH variable)
#   - proot fakes getuid()/stat() but kernel still uses real UID for write checks
#     and capability checks → tools needing raw sockets (zmap scan, nmap -sS,
#     tcpdump) FAIL inside proot. Use nmap -sT, curl, nc -vz as workarounds.
#   - `root install` is destructive — wipes ~/sysroot/ on each call.

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration (override via env if needed)
# ---------------------------------------------------------------------------
INSTALL_DIR="${INSTALL_DIR:-$HOME/bin}"
LIB_DIR="${LIB_DIR:-$HOME/bin/lib}"
FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

# If PROOT_DEB_URL/TALLOC_DEB_URL are pre-set in env, dynamic discovery is
# skipped (useful for air-gapped or pinned-version installs).
PROOT_DEB_URL="${PROOT_DEB_URL:-}"
TALLOC_DEB_URL="${TALLOC_DEB_URL:-}"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
say()  { printf '\033[1;34m[anontoken]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[anontoken]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# Discover the latest .deb URL for a given (pool_root, prefix, arch) triple
# by parsing the directory listing. Returns the full URL on stdout.
# Args: pool_root_url, prefix, arch
discover_latest_deb() {
  local pool="$1" prefix="$2" arch="$3"
  local listing filename
  listing=$(curl -fsSL --connect-timeout 15 --max-time 60 "${pool}/" 2>/dev/null) || return 1
  filename=$(echo "$listing" | grep -oE "${prefix}_[^\"<>]+_${arch}\.deb" | sort -u | tail -1)
  [ -n "$filename" ] || return 1
  echo "${pool}/${filename}"
}

# ---------------------------------------------------------------------------
# Step 1: Environment check
# ---------------------------------------------------------------------------
say "Detecting environment..."

OS="$(. /etc/os-release 2>/dev/null && echo "$ID" || echo unknown)"
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)  ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) die "Unsupported arch: $ARCH (only amd64/arm64 supported)" ;;
esac

say "  OS=$OS  arch=$ARCH  force=$FORCE"

command -v curl     >/dev/null || die "curl required (not found)"
command -v tar      >/dev/null || die "tar required (not found)"
command -v dpkg-deb >/dev/null || die "dpkg-deb required (not found — should be stock on Debian/Ubuntu)"

mkdir -p "$INSTALL_DIR" "$LIB_DIR" || die "Cannot write to $INSTALL_DIR or $LIB_DIR"

# ---------------------------------------------------------------------------
# Step 2: Install proot + libtalloc.so.2
# ---------------------------------------------------------------------------

# Strategy A: passwordless sudo + apt-get install
install_apt() {
  command -v sudo     >/dev/null || return 1
  sudo -n true 2>/dev/null      || return 1
  say "  Strategy A: sudo apt-get install proot libtalloc2"
  sudo apt-get install -y --no-install-recommends proot libtalloc2 || return 1
  [ -f /usr/bin/proot ] || return 1
  cp /usr/bin/proot "$INSTALL_DIR/proot"
  cp /usr/lib/x86_64-linux-gnu/libtalloc.so.* "$LIB_DIR/" 2>/dev/null || true
  chmod +x "$INSTALL_DIR/proot"
}

# Strategy B: dynamic discovery + .deb extract (no sudo)
install_deb() {
  local tmpdir pool url
  tmpdir=$(mktemp -d)
  pushd "$tmpdir" >/dev/null

  # Safety net: if user hits Ctrl-C or curl hangs and is killed, cleanup happens.
  # bash trap inside a function runs in the function context, so pushd/popd
  # and $tmpdir are accessible.
  trap 'popd 2>/dev/null || true; rm -rf "$tmpdir" 2>/dev/null || true' EXIT INT TERM

  case "$OS" in
    ubuntu)
      say "  Strategy B: dynamic discovery on Ubuntu archive (https)"
      [ -z "$PROOT_DEB_URL" ]  && PROOT_DEB_URL=$(discover_latest_deb  "https://archive.ubuntu.com/ubuntu/pool/universe/p/proot"  proot      "$ARCH") || { err "  no proot .deb found for ${OS}/${ARCH}"; return 1; }
      [ -z "$TALLOC_DEB_URL" ] && TALLOC_DEB_URL=$(discover_latest_deb "https://archive.ubuntu.com/ubuntu/pool/main/t/talloc"   libtalloc2 "$ARCH") || { err "  no libtalloc2 .deb found for ${OS}/${ARCH}"; return 1; }
      ;;
    debian)
      say "  Strategy B: dynamic discovery on Debian archive (https)"
      [ -z "$PROOT_DEB_URL" ]  && PROOT_DEB_URL=$(discover_latest_deb  "https://deb.debian.org/debian/pool/main/p/proot"  proot      "$ARCH") || { err "  no proot .deb found for ${OS}/${ARCH}"; return 1; }
      [ -z "$TALLOC_DEB_URL" ] && TALLOC_DEB_URL=$(discover_latest_deb "https://deb.debian.org/debian/pool/main/t/talloc" libtalloc2 "$ARCH") || { err "  no libtalloc2 .deb found for ${OS}/${ARCH}"; return 1; }
      ;;
    *)
      err "  unknown distro '$OS' — set PROOT_DEB_URL/TALLOC_DEB_URL env vars manually"
      return 1
      ;;
  esac

  say "  proot:   $(basename "$PROOT_DEB_URL")"
  say "  talloc:  $(basename "$TALLOC_DEB_URL")"

  curl -fsSL --connect-timeout 15 --max-time 90 -o proot.deb  "$PROOT_DEB_URL"  || { err "  download failed: $PROOT_DEB_URL"; return 1; }
  curl -fsSL --connect-timeout 15 --max-time 90 -o talloc.deb "$TALLOC_DEB_URL" || { err "  download failed: $TALLOC_DEB_URL"; return 1; }

  say "  extracting .deb files (dpkg-deb -x — no sudo needed)..."
  mkdir extracted/
  dpkg-deb -x proot.deb   extracted/
  dpkg-deb -x talloc.deb extracted/

  # Find proot binary (regular file, executable). dpkg-deb -x preserves mode.
  local proot_bin
  proot_bin=$(find extracted -path '*/bin/proot' -type f -executable 2>/dev/null | head -1)
  [ -n "$proot_bin" ] || { err "  proot binary missing from extracted deb"; return 1; }
  cp "$proot_bin" "$INSTALL_DIR/proot"
  chmod +x "$INSTALL_DIR/proot"

  # Copy ALL libtalloc-related files (real + symlinks) with cp -a, which
  # preserves symlinks. The loader needs the `libtalloc.so.2` symlink to be
  # physically present in LD_LIBRARY_PATH — SONAME-matching of just the
  # versioned so file (.so.2.4.2) is NOT enough for direct dlopen-style lookup
  # on glibc/Ubuntu. Hence we drop the `-type f` filter and use cp -a.
  local lib_count=0 f
  for f in $(find extracted -name 'libtalloc.so*' 2>/dev/null); do
    cp -a "$f" "$LIB_DIR/" 2>/dev/null && lib_count=$((lib_count + 1))
  done
  [ "$lib_count" -gt 0 ] || { err "  libtalloc.so* missing from extracted deb"; return 1; }
  say "  copied $lib_count libtalloc file(s) (incl. symlinks) into $LIB_DIR"

  popd >/dev/null
  rm -rf "$tmpdir"
  trap - EXIT INT TERM   # clear trap once we're past the danger zone
}

if [ -x "$INSTALL_DIR/proot" ] && [ -f "$LIB_DIR/libtalloc.so.2" ] && [ "$FORCE" -ne 1 ]; then
  say "proot already installed at $INSTALL_DIR/proot — skipping download. Pass --force to refresh."
else
  say "Installing proot + libtalloc.so.2..."
  if    install_apt; then say "  ✓ strategy A (apt-get) succeeded"
  elif  install_deb; then say "  ✓ strategy B (dynamic discovery + dpkg-deb -x) succeeded"
  else  die "Strategies A and B both failed. Manual options:

  Option 1 — build proot from source:
    Prerequisites: gcc, make, libtalloc-dev (apt: libtalloc-dev) or build
    talloc from https://wiki.samba.org/index.php/Talloc
    Then:
      curl -fsSL https://github.com/termux/proot/archive/refs/tags/v5.4.0.tar.gz | tar -xz
      cd proot-v5.4.0/src && make
      cp proot '$INSTALL_DIR/proot'

  Option 2 — manual .deb URLs (override via env):
    Find the .deb files yourself (e.g. snapshot.debian.org) and:
      PROOT_DEB_URL=https://full/url/proot_X_amd64.deb \\
      TALLOC_DEB_URL=https://full/url/libtalloc2_X_amd64.deb \\
        bash anontoken.sh --force
"
  fi
fi

say "Verifying proot binary..."
LD_LIBRARY_PATH="$LIB_DIR" "$INSTALL_DIR/proot" --version 2>&1 | head -3 \
  || die "proot did not start — likely missing libtalloc.so.2 on \$LD_LIBRARY_PATH"

# ---------------------------------------------------------------------------
# Step 3: Install `root` wrapper (always refresh — this is the user-facing script)
# ---------------------------------------------------------------------------
say "Installing 'root' wrapper at $INSTALL_DIR/root ..."
cat > "$INSTALL_DIR/root" <<'WRAPPER_EOF'
#!/usr/bin/env bash
# ~/bin/root — proot-based fake-root helper (installed by anontoken.sh)
#
# Proot fakes getuid()/stat() ownership so `whoami` returns root inside,
# but actual writes still use your real UID. So:
#   - READ-ONLY ops work fully:    apt-get update, whoami, id, ls /etc/shadow
#   - WRITE ops to your own dirs:  fine (proot intercepts path-based fakes)
#   - WRITE to root-owned paths:   denied (use `root install <pkg>` for sysroot install)
#
# Subcommands:
#   root                      → interactive fake-root shell
#   root cmd <shell-cmd...>   → run a shell command via `bash -c` (pipes/redirects OK)
#   root apt <args...>        → apt-get wrapper with bind mounts (update/download OK)
#   root install <pkg...>     → apt-get install --download-only via proot, then
#                               dpkg-deb -x every .deb into ~/sysroot (apt2home pattern,
#                               captures the package AND all transitive deps)
#
# Files:
#   ~/bin/proot               → the proot binary (installed by anontoken.sh)
#   ~/bin/lib/                → libtalloc.so.2 (proot's runtime dep)
#   ~/.fake-sys/              → redirected /var/{lib/apt,lib/dpkg,cache/apt}
#   ~/sysroot/                → extracted package binaries
#
# Limitations:
#   - Tools needing raw sockets (zmap scan, nmap -sS, tcpdump) fail inside proot
#     because kernel still uses real UID for capability checks. Use nmap -sT
#     or nc -vz for TCP connect scans.
#   - `root install` is destructive — wipes ~/sysroot/ on each call.

set -e
set -o pipefail

PROOT=$HOME/bin/proot
FAKE=$HOME/.fake-sys
SYSROOT=$HOME/sysroot

# Lazy-init the fake apt state dirs. We no longer create $FAKE/var/lib/dpkg or
# copy system status — apt-get reads the REAL system status directly via
# -o Dir::State::status=... and Debug::NoLocking=1 sidesteps dpkg lock fs.
init_fake() {
  mkdir -p "$FAKE/var/lib/apt/lists/partial"
  mkdir -p "$FAKE/var/lib/apt/state"
  mkdir -p "$FAKE/var/cache/apt/archives/partial"
  mkdir -p "$FAKE/var/log/apt"
}

# Common proot args: bind our fake /var paths so apt/cache writes land in $HOME.
PROOT_ARGS=(
  -b "$FAKE/var/lib/apt:/var/lib/apt"
  -b "$FAKE/var/lib/dpkg:/var/lib/dpkg"
  -b "$FAKE/var/cache/apt:/var/cache/apt"
)

# LD_LIBRARY_PATH: HOST FIRST (libc, libm from real system), then proot's
# own libtalloc (if anontoken.sh installed it via dpkg-deb -x, it lives in
# $HOME/bin/lib), then sysroot libs (pkg-specific deps from `root install`),
# then any caller-supplied paths.
HOST_LIBS="/usr/lib/x86_64-linux-gnu"
PROOT_LIBS="$HOME/bin/lib"
SYSROOT_LIBS="$SYSROOT/usr/lib/x86_64-linux-gnu:$SYSROOT/lib/x86_64-linux-gnu"
SYSROOT_LDPATH="$HOST_LIBS:$PROOT_LIBS:$SYSROOT_LIBS${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# PATH: HOST first then sysroot bins appended (same convention as LDPATH).
SYSROOT_BINS="$SYSROOT/bin:$SYSROOT/sbin:$SYSROOT/usr/bin:$SYSROOT/usr/sbin"
SYSROOT_PATH="${PATH:-/usr/bin:/bin}:$SYSROOT_BINS"

# SCREENDIR: GNU screen needs this in user-writable space; screen also
# requires mode 0700. mkdir honors umask (typical 022 → 0755) so chmod 700.
SCREEN_DIR="$HOME/.run/screen"
mkdir -p "$SCREEN_DIR" 2>/dev/null || true
chmod 700 "$SCREEN_DIR" 2>/dev/null || true

# Wrapper around proot that injects PATH + LD_LIBRARY_PATH + SCREENDIR.
# proot has no -e flag — it inherits the parent's env, so we set variables
# inline before invoking proot. Caller's PATH/LDPATH are preserved via :APPEND.
# Usage: proot_run <proot-args...> <command> [args...]
proot_run() {
  mkdir -p "$SCREEN_DIR" 2>/dev/null || true
  chmod 700 "$SCREEN_DIR" 2>/dev/null || true
  PATH="$SYSROOT_PATH" LD_LIBRARY_PATH="$SYSROOT_LDPATH" SCREENDIR="$SCREEN_DIR" "$PROOT" -0 "$@"
}

case "${1:-shell}" in
  shell|"")
    init_fake
    proot_run "${PROOT_ARGS[@]}" bash
    ;;
  cmd)
    shift
    [ $# -eq 0 ] && { echo "Usage: root cmd <shell-command>"; exit 2; }
    init_fake
    proot_run "${PROOT_ARGS[@]}" bash -c "$*"
    ;;
  apt)
    shift
    [ $# -eq 0 ] && { echo "Usage: root apt <apt-get-args...>"; exit 2; }
    init_fake
    # Run apt-get directly (NOT through proot). `Debug::NoLocking=1` skips all
    # dpkg lock acquisitions (we can't lock as user); `Dir::State::status`
    # points apt at the real system status so it doesn't redundantly download
    # base libs; the other Dir:: redirects route all writes to user-owned paths
    # under $FAKE. This sidesteps proot's -b bind translation entirely.
    apt-get \
      -o Dir::Cache="$FAKE/var/cache/apt" \
      -o Dir::State="$FAKE/var/lib/apt" \
      -o Dir::State::status=/var/lib/dpkg/status \
      -o Dir::Cache::Archives="$FAKE/var/cache/apt/archives" \
      -o Dir::Log="$FAKE/var/log/apt" \
      -o Debug::NoLocking=1 \
      "$@" 2>&1
    ;;
  install)
    shift
    [ $# -eq 0 ] && { echo "Usage: root install <package> [package...]"; exit 2; }
    init_fake
    DEB_DIR=$(mktemp -d)
    rm -f "$FAKE/var/cache/apt/archives/"*.deb "$FAKE/var/cache/apt/archives/partial/"*.deb 2>/dev/null || true
    rm -rf "$SYSROOT"/* 2>/dev/null || true
    echo "==> Resolving deps + downloading via apt-get (user-mode, paths redirected)..."
    # Run apt-get directly (NOT through proot). See `apt` subcommand above for
    # rationale. apt's `-o Dir::*` flags redirect all writes, `Debug::NoLocking=1`
    # sidesteps dpkg locks, and `Dir::State::status` reuses the real system
    # status so base libs aren't re-downloaded.
    apt-get \
      -o Dir::Cache="$FAKE/var/cache/apt" \
      -o Dir::State="$FAKE/var/lib/apt" \
      -o Dir::State::status=/var/lib/dpkg/status \
      -o Dir::Cache::Archives="$FAKE/var/cache/apt/archives" \
      -o Dir::Log="$FAKE/var/log/apt" \
      -o Debug::NoLocking=1 \
      install -y --download-only "$@"
    shopt -s nullglob
    debs=( "$FAKE/var/cache/apt/archives/"*.deb )
    shopt -u nullglob
    if [ ${#debs[@]} -eq 0 ]; then
      echo "INFO: no .debs downloaded — package may already be installed on host, or not found in repo." >&2
      rm -rf "$DEB_DIR"
      exit 0
    fi
    cp "${debs[@]}" "$DEB_DIR"/
    echo "==> Extracting ${#debs[@]} package(s) to $SYSROOT ..."
    mkdir -p "$SYSROOT"
    for d in "$DEB_DIR"/*.deb; do
      dpkg-deb -x "$d" "$SYSROOT"
      echo "  + $(basename "$d")"
    done
    rm -rf "$DEB_DIR"
    echo
    echo "Done. Binaries in $SYSROOT/usr/bin/ (and sbin):"
    ls "$SYSROOT/usr/bin/" 2>/dev/null | head -30
    ;;
  -h|--help|help)
    cat <<'EOF'
root — proot-based fake-root helper for no-root containers

Proot fakes getuid()/stat() so whoami returns root inside, but actual
writes still use your real UID. So READ-ONLY ops work fully
(apt-get update, whoami, id, ls /etc/shadow), writes to your own dirs
work, but writes to root-owned paths are denied — use `root install`
for that (it extracts into ~/sysroot instead of /usr).

Subcommands:
  root                       interactive fake-root shell (proot -0 bash)
  root cmd <shell>           run a shell command via bash -c (pipes, redirects OK)
  root apt <args>            apt-get wrapper, paths redirected to ~/.fake-sys/
  root install <pkg...>      download pkg + deps via apt-get (user-mode), extract to ~/sysroot

After each `root install`, ~/sysroot/{bin,sbin,usr/bin,usr/sbin} is automatically
prepended to PATH inside every proot invocation (along with the matching
LD_LIBRARY_PATH for sysroot libs). GNU screen also works — SCREENDIR is
auto-set to $HOME/.run/screen (mode 0700) so /run/screen permission errors
go away.
EOF
    ;;
  *)
    echo "Unknown subcommand: $1"
    echo "Run 'root --help' for usage."
    exit 2
    ;;
esac
WRAPPER_EOF

chmod +x "$INSTALL_DIR/root"

# ---------------------------------------------------------------------------
# Step 4: Final verification
# ---------------------------------------------------------------------------
say "Verifying 'root' wrapper..."
"$INSTALL_DIR/root" --help 2>&1 | head -3 || die "'root' wrapper failed self-test"

say ""
say "Done! Installed:"
say "  $INSTALL_DIR/proot                  (binary)"
say "  $INSTALL_DIR/root                   (wrapper, 4 subcommands)"
say "  $LIB_DIR/libtalloc.so.2             (runtime lib)"
say ""
say "Try:"
say "  $INSTALL_DIR/root --help"
say "  $INSTALL_DIR/root cmd whoami                  # → root"
say "  $INSTALL_DIR/root cmd 'apt-get update | tail -3'"
say "  $INSTALL_DIR/root install htop                # download + extract into ~/sysroot"
say "  $INSTALL_DIR/root cmd htop --version          # runs htop from sysroot"
say ""
say "Add to PATH if needed:"
say "  export PATH=\"$INSTALL_DIR:\$PATH\""
