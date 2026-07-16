#!/usr/bin/env bash
# new.sh — single-file portable installer for the no-proot root wrapper
#
# USAGE (fresh machine):
#   bash new.sh                 # install: writes wrapper to $HOME/bin/root
#                               # (the wrapper is regenerated on every run, so
#                               # re-running always picks up the latest code)
#
# USAGE (after install):
#   root                        # fake-root shell (via Linux user namespace)
#   root cmd whoami             # one-shot shell command (pipes/redirects OK)
#   root apt <args>             # apt-get with paths redirected (no fake-uid)
#   root install <pkg...>       # download pkg+deps, dpkg-deb -x into ~/sysroot
#
# WHAT IT DOES:
#   1. Probes unshare user-namespace capability (always required for fake-uid)
#      - if works → wrapper gives `whoami`=root inside its subcommands
#      - if fails → wrapper still installs but `whoami` stays as real user
#        (apt/install subcommands are unaffected: they run user-mode anyway)
#   2. Generates $HOME/bin/root with no-proot multi-strategy logic
#
# NO PROOT. NO APT-INSTALL OF ANY PACKAGE. ZERO NETWORK DOWNLOAD REQUIRED.
# This is a pure-user-space tool that depends only on standard Linux utilities
# (bash, coreutils, dpkg-deb, apt-get, curl) and the unprivileged user
# namespace feature being allowed by the kernel.
#
# FILES PRODUCED:
#   $HOME/bin/root                   the wrapper
#   $HOME/.fake-sys/                 apt cache state (lazy-created)
#   $HOME/sysroot/                   extracted packages (lazy-created)
#   $HOME/.run/screen/               SCREENDIR for GNU screen (mode 0700)
#
# REQUIREMENTS:
#   - Linux kernel with /proc/sys/kernel/unprivileged_userns_clone=1
#     (default on most distros; some hardened containers disable it).
#   - bash, dpkg-deb, apt-get, curl, unshare (all stock on Debian/Ubuntu).
#
# LIMITATIONS:
#   - Raw-socket tools (nmap -sS, zmap scan, tcpdump) need real CAP_NET_RAW
#     which user namespaces can't grant from a no-cap host. Use nmap -sT
#     or `nc -vz` for TCP connect scans as a workaround.
#   - If unshare is DISABLED on the host, the wrapper still works for
#     apt/install (these use pure user-mode) but the shell/cmd subcommands
#     will report the real UID instead of root.
#   - `root install` is destructive — wipes ~/sysroot/ on each call.

set -euo pipefail

# ===========================================================================
# Configuration
# ===========================================================================
INSTALL_DIR="${INSTALL_DIR:-$HOME/bin}"

# ===========================================================================
# Helpers
# ===========================================================================
say()  { printf '\033[1;34m[anontoken]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[anontoken]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# CLI-arg check: warn (don't die) on unknown flags. Easier than --help UX,
# catches typos. Old invocations may still pass `--force` from prior versions
# — silently ignored is fine, but warn so user knows it's a no-op.
case "${1:-}" in
  '') ;;
  *) say "warning: '$1' ignored (no flags needed; wrapper regenerates each run)" ;;
esac

# ===========================================================================
# Phase 1 — Environment check + capability probe
# ===========================================================================
say "Detecting environment..."
OS="$(. /etc/os-release 2>/dev/null && echo "$ID" || echo unknown)"
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)  ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) die "Unsupported arch: $ARCH (only amd64/arm64 supported)" ;;
esac

say "  OS=$OS  arch=$ARCH"
command -v bash     >/dev/null || die "bash required (not found)"
command -v dpkg-deb >/dev/null || die "dpkg-deb required (not found — should be stock on Debian/Ubuntu)"
command -v apt-get  >/dev/null || die "apt-get required (not found)"
command -v unshare  >/dev/null || die "unshare required (not found)"

mkdir -p "$INSTALL_DIR" || die "Cannot write to $INSTALL_DIR"

# ===========================================================================
# Phase 2 — Always regenerate the wrapper
# Atomic write: write to .tmp first, syntax-check, then rename.
# ===========================================================================
say "Writing wrapper to $INSTALL_DIR/root ..."
cat > "$INSTALL_DIR/root.tmp" <<'WRAPPER_EOF'
#!/usr/bin/env bash
# ~/bin/root — no-proot fake-root helper (installed by new.sh)
#
# Auto-detects available fake-root capability and picks the best strategy:
#
#   unshare  — Linux user namespace via `unshare -U -r`
#              Requires /proc/sys/kernel/unprivileged_userns_clone=1 (default
#              on most modern kernels & containers). NoNewPrivs is fine.
#              Inside the namespace, whoami/id report root and the process
#              has full capabilities. However, raw sockets (nmap -sS, zmap,
#              tcpdump) still require the host to grant CAP_NET_RAW, so they
#              keep failing. Use nmap -sT or `nc -vz` for TCP connect scans.
#
#   user     — pure user-mode. whoami stays as jovyan.
#              apt/install subcommands still work via apt-get -o flags.
#
# Apt/install subcommands ALWAYS run in user-mode (no fake-uid), using
# `apt-get -o Dir::*` redirects + `Debug::NoLocking=1`. This is the apt2home
# pattern: zero proot-bind dependency, zero privileged-path touches.
#
# Usage:
#   root                       → interactive fake-root shell (userns) or plain shell
#   root cmd <shell>           → run shell via bash -c (pipes/redirects OK)
#   root apt <args>            → apt-get wrapper, paths redirected to ~/.fake-sys/
#   root install <pkg...>      → apt-get install --download-only + dpkg-deb -x →
#                                 ~/sysroot (apt2home pattern, captures all debs
#                                 including transitive deps in one shot)
#
# Files:
#   ~/.fake-sys/              → fake /var/{lib,cache}/apt dirs (per-invocation)
#   ~/sysroot/                → extracted package binaries (wiped on install)
#
# Env injection (PATH, LD_LIBRARY_PATH, SCREENDIR):
#   - Host libs first (glibc, libm from real system)
#   - sysroot libs/bins appended (pkg-specific deps from `root install`)
#   - Caller's PATH/LD_LIBRARY_PATH preserved (append)
#   - SCREENDIR auto-created in $HOME/.run/screen with mode 0700

set -e
set -o pipefail

FAKE="$HOME/.fake-sys"
SYSROOT="$HOME/sysroot"
SCREEN_DIR="$HOME/.run/screen"

HOST_LIBS="/usr/lib/x86_64-linux-gnu"
SYSROOT_LIBS="$SYSROOT/usr/lib/x86_64-linux-gnu:$SYSROOT/lib/x86_64-linux-gnu"
SYSROOT_BINS="$SYSROOT/bin:$SYSROOT/sbin:$SYSROOT/usr/bin:$SYSROOT/usr/sbin"

# ---------------------------------------------------------------------------
# Strategy detection (run once per invocation; ~10ms cost)
# ---------------------------------------------------------------------------
detect_strategy() {
  # 1. Try unshare user namespace — silent probe tells us whether the kernel
  #    actually permits it RIGHT NOW (regardless of static sysctl reading).
  if unshare -U -r true 2>/dev/null; then
    echo unshare
    return
  fi
  # 2. Fallback: pure user mode. apt/install still work via -o flags.
  #    whoami stays as the real user.
  echo user
}

STRATEGY=$(detect_strategy)

init_fake() {
  mkdir -p "$FAKE/var/lib/apt/lists/partial" \
           "$FAKE/var/lib/apt/state" \
           "$FAKE/var/cache/apt/archives/partial" \
           "$FAKE/var/log/apt"
}

# SCREENDIR for GNU screen: must be mode 0700 (security feature) and writable.
mkdir -p "$SCREEN_DIR" 2>/dev/null || true
chmod 700 "$SCREEN_DIR" 2>/dev/null || true

# ---------------------------------------------------------------------------
# fake_run: run a command under the chosen strategy (uid=0 fake if unshare)
# ---------------------------------------------------------------------------
fake_run() {
  case "$STRATEGY" in
    unshare)
      PATH="${PATH:-/usr/bin:/bin}:$SYSROOT_BINS" \
      LD_LIBRARY_PATH="$HOST_LIBS:$SYSROOT_LIBS${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      SCREENDIR="$SCREEN_DIR" \
        unshare -U -r "$@"
      ;;
    user)
      PATH="${PATH:-/usr/bin:/bin}:$SYSROOT_BINS" \
      LD_LIBRARY_PATH="$HOST_LIBS:$SYSROOT_LIBS${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      SCREENDIR="$SCREEN_DIR" \
        "$@"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# apt_get_user_mode: apt-get with -o Dir:: redirects (always user-mode).
# Used by both `apt` and `install` subcommands. Bypasses fake-uid layer.
# ---------------------------------------------------------------------------
apt_get_user_mode() {
  apt-get \
    -o Dir::Cache="$FAKE/var/cache/apt" \
    -o Dir::State="$FAKE/var/lib/apt" \
    -o Dir::State::status=/var/lib/dpkg/status \
    -o Dir::Cache::Archives="$FAKE/var/cache/apt/archives" \
    -o Dir::Log="$FAKE/var/log/apt" \
    -o Debug::NoLocking=1 \
    "$@"
}

# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------
case "${1:-shell}" in
  shell|"")
    init_fake
    if [ "$STRATEGY" = "unshare" ]; then
      fake_run bash --rcfile <(printf 'PS1="root[userns]\\w# "\n')
    else
      PS1="root[user]\w$ " bash
    fi
    ;;
  cmd)
    shift
    [ $# -eq 0 ] && { echo "Usage: root cmd <shell-command>"; exit 2; }
    init_fake
    fake_run bash -c "$*"
    ;;
  apt)
    shift
    [ $# -eq 0 ] && { echo "Usage: root apt <apt-get-args...>"; exit 2; }
    init_fake
    apt_get_user_mode "$@" 2>&1
    ;;
  install)
    shift
    [ $# -eq 0 ] && { echo "Usage: root install <package> [package...]"; exit 2; }
    init_fake
    DEB_DIR=$(mktemp -d)
    # Clear stale .debs + wipe sysroot before each install (apt2home-style)
    rm -f "$FAKE/var/cache/apt/archives/"*.deb \
          "$FAKE/var/cache/apt/archives/partial/"*.deb 2>/dev/null || true
    rm -rf "$SYSROOT"/* 2>/dev/null || true
    echo "==> Resolving deps + downloading (user-mode apt-get, paths redirected)..."
    apt_get_user_mode install -y --download-only "$@"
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
    cat <<EOF
root — no-proot fake-root helper

Active strategy: $STRATEGY
  unshare  → unshare -U -r (Linux user namespace; no install)
  user     → no fake-uid (apt/install still work via -o flags)

Subcommands:
  root                       interactive fake-root shell
  root cmd <shell>           run shell command via bash -c (pipes, redirects OK)
  root apt <args>            apt-get wrapper (user-mode; paths redirected)
  root install <pkg...>      download pkg+deps, dpkg-deb -x into ~/sysroot

Limitations:
  - Raw-socket tools (nmap -sS, zmap, tcpdump) still fail even inside userns
    — host's network namespace isn't ours. Use nmap -sT or \`nc -vz\`.
  - If unshare is disabled on host, whoami stays as your real user; apt/install
    subcommands are unaffected.
  - 'root install' is destructive — wipes ~/sysroot/ on each call.
EOF
    ;;
  *)
    echo "Unknown subcommand: $1"
    echo "Run 'root --help' for usage."
    exit 2
    ;;
esac
WRAPPER_EOF

chmod +x "$INSTALL_DIR/root.tmp"
# Early syntax-check on the embedded wrapper — catches heredoc/escape mistakes
# before any later phase has a chance to fail confusingly.
bash -n "$INSTALL_DIR/root.tmp" || { rm -f "$INSTALL_DIR/root.tmp"; die "embedded wrapper has bash syntax errors (please report as a bug)"; }
mv "$INSTALL_DIR/root.tmp" "$INSTALL_DIR/root"

# ===========================================================================
# Phase 3 — Probe unshare availability + final report
# ===========================================================================
if unshare -U -r true 2>/dev/null; then
  STRATEGY_MSG="unshare (user-namespace works)"
else
  STRATEGY_MSG="user-mode (unshare user-namespace unavailable on this host)"
fi

# Self-test the wrapper
"$INSTALL_DIR/root" --help >/dev/null 2>&1 || die "'root' wrapper failed self-test"

say ""
say "Done! Installed:"
say "  $INSTALL_DIR/root                   (wrapper, strategy: $STRATEGY_MSG)"
say ""
say "No proot needed. No downloads. No apt installs."
say ""
say "Try:"
say "  $INSTALL_DIR/root --help"
say "  $INSTALL_DIR/root cmd whoami                  # → root if userns works"
say "  $INSTALL_DIR/root cmd 'apt-get update | tail -3'"
say "  $INSTALL_DIR/root install htop                # → ~/sysroot"
say "  $INSTALL_DIR/root cmd htop --version          # runs from sysroot"
say ""
say "Add to PATH if needed:"
say "  export PATH=\"\$INSTALL_DIR:\$PATH\""
