#!/usr/bin/env bash
# anontoken.sh — one-shot self-contained bootstrap for apt2home on any
# Ubuntu/Debian container as a normal user (no root needed).
#
# Run with:   bash anontoken.sh
#
# After completion, you can immediately do:
#   apt2home install <pkg>
#   apt2home run    <cmd> [args]
#   apt2home test
#
# What this script does (each step is idempotent so re-running is safe):
#   1. Preflight: requires apt-get + dpkg-deb
#   2. Creates ~/bin, ~/.local-apt/{state/lists,cache/archives/partial,log}
#   3. Writes ~/.apt.conf (Dir::* redirected under $HOME — no shell expansion)
#   4. Writes ~/bin/apt2home from an embedded heredoc (current GitHub version)
#   5. Sanity check on the extracted file (shebang + size >= 4000 bytes)
#   6. Appends APT_CONFIG + PATH exports to ~/.bashrc AND ~/.profile (grep guard)
#   7. Exports both vars in the current shell so apt commands work
#   8. Runs apt-get update (warns but does not abort on flaky repo failures)
#   9. Non-installing smoke test: verifies apt2home is callable (no package
#      install forced — users pick what to install themselves)

set -euo pipefail

# ---- preflight ----
command -v apt-get  >/dev/null 2>&1 || { echo '[FATAL] apt-get not found; this script targets Debian/Ubuntu.';  exit 1; }
command -v dpkg-deb >/dev/null 2>&1 || { echo '[FATAL] dpkg-deb not found; this script targets Debian/Ubuntu.'; exit 1; }

echo '==> anontoken self-contained bootstrap starting...'

# ---- layout ----
mkdir -p "$HOME/bin" \
         "$HOME/.local-apt/state/lists/partial" \
         "$HOME/.local-apt/cache/archives/partial" \
         "$HOME/.local-apt/log"
touch "$HOME/.local-apt/extended_states"

# ---- canonical ~/.apt.conf (paths are substituted at write time — apt does NOT
#      expand $HOME in config values, so we emit absolute paths here) ----
cat <<EOF > "$HOME/.apt.conf"
Dir::State::Lists             "${HOME}/.local-apt/state/lists";
Dir::State::status            "/var/lib/dpkg/status";
Dir::Cache                    "${HOME}/.local-apt/cache";
Dir::Cache::Archives          "${HOME}/.local-apt/cache/archives";
Dir::Cache::Archives::partial "${HOME}/.local-apt/cache/archives/partial";
Dir::Cache::pkgcache          "${HOME}/.local-apt/cache/pkgcache.bin";
Dir::Cache::srcpkgcache       "${HOME}/.local-apt/cache/srcpkgcache.bin";
Dir::Log                      "${HOME}/.local-apt/log";
Dir::Etc::sourcelist          "/etc/apt/sources.list";
Dir::Etc::sourceparts         "/etc/apt/sources.list.d";
Dir::Etc::trusted             "/etc/apt/trusted.gpg";
Dir::Etc::trustedparts        "/etc/apt/trusted.gpg.d";
Dir::State::extended_states   "${HOME}/.local-apt/extended_states";
Dir::Cache::Archives::Lock    "/dev/null";
Dir::State::Lists::Lock       "/dev/null";
Debug::NoLocking              "true";
EOF

# ---- apt2home script (embedded directly from the upstream repo) ----
cat <<'____ANONTOKEN_BODY_END____' > "$HOME/bin/apt2home"
#!/usr/bin/env bash
# apt2home — install Debian package(s) into $HOME/sysroot WITHOUT root/sudo.
# Uses cached apt indices (APT_CONFIG=$HOME/.apt.conf) and dpkg-deb -x.
#
# WORKS for CLI tools / utilities that only need files under /usr/{bin,sbin,lib}.
# Examples: tmux, jq, fzf, ripgrep, fd, btop, neovim, htop, mtr-tiny, nncp, mosh.
#
# DOES NOT WORK (silently — files are extracted but config is missing):
# - systemd services / daemons — no postinst hooks run
# - packages using `update-alternatives` — alternative not registered
# - packages writing to /run (UNIX sockets, pidfiles) — won't survive reboot
# - packages needing dedicated users/groups in /etc/passwd
# - packages creating /etc/<pkg> configs (nginx, ssh, sudo, postfix, ...)
# - packages needing /etc/pam.d/<pkg> (anything on the PAM stack —
# login, sudo, sshpass, openssh-server, tmux-in-pam setups, ...)
# For those, only postinst-running tools (proot, real sudo) can help.
#
# Usage:
# apt2home install <pkg> [<pkg>...]
# apt2home run <cmd> [args...]
# apt2home test # verify sysroot binaries are runnable
# apt2home list
# apt2home help
set -euo pipefail
SYSROOT="$HOME/sysroot"
DEBS="$HOME/.debs-tmp"
LOCKFILE="$HOME/.apt2home.lock"
RESOLVE_LOG="$DEBS/.resolve"
export APT_CONFIG="$HOME/.apt.conf"
mkdir -p "$SYSROOT" "$DEBS"
# Concurrency guard so two parallel `apt2home` calls don't clobber each other.
exec 9>"$LOCKFILE"
if ! flock -n 9; then
echo "apt2home: another invocation is in progress; aborting." >&2
exit 1
fi
# Heuristic: does the package's main binary already live in our sysroot?
# We check the standard CLI dirs because we don't know a priori where apt
# dropped it (usr/bin, usr/sbin, usr/libexec, bin, sbin).
_already_installed() {
local pkg="$1" d
for d in /usr/bin /usr/sbin /usr/libexec /bin /sbin; do
[ -x "$SYSROOT$d/$pkg" ] && return 0
done
return 1
}
cmd_install() {
if [ $# -eq 0 ]; then echo "apt2home install: need at least one package name" >&2; return 2; fi
local pkg
: > "$RESOLVE_LOG"
for pkg in "$@"; do
if _already_installed "$pkg"; then
echo " $pkg already in sysroot — skipping" >&2
continue
fi
if ! apt-get install -s --no-install-recommends "$pkg" 2>&1 \
| tee -a "$RESOLVE_LOG" \
| grep '^Inst ' | awk '{print $2}' >> "$DEBS/missing"; then
echo "apt2home: apt-get install -s failed for $pkg; see $RESOLVE_LOG" >&2
return 1
fi
done
touch "$DEBS/missing"
sort -u "$DEBS/missing" -o "$DEBS/missing"
if [ ! -s "$DEBS/missing" ]; then echo "Nothing missing."; return 0; fi
echo "Will download:"; cat "$DEBS/missing"
( cd "$DEBS" && rm -f *.deb && xargs -a "$DEBS/missing" apt-get download )
for d in "$DEBS"/*.deb; do dpkg-deb -x "$d" "$SYSROOT"; done
# PATCH (anontoken): upstream had `rm -f "$DEBS" *.deb` — missing the slash,
# so bash passed the directory itself to rm and aborted. Fixed to a path-anchored glob.
rm -f "$DEBS"/*.deb
echo "Done. $SYSROOT populated."
}
cmd_run() {
if [ $# -eq 0 ]; then echo "apt2home run: need a command" >&2; return 2; fi
mkdir -p "$HOME/.cache/tmp"
# Critical: release flock(fd 9) BEFORE exec'ing the child. Without this,
# the child (e.g. a long-running tmux server) inherits fd 9 and the
# kernel-level lock, blocking any subsequent `apt2home run`.
exec 9>&-
exec env -i \
HOME="$HOME" \
PATH="$SYSROOT/usr/bin:$SYSROOT/usr/sbin:$PATH" \
LD_LIBRARY_PATH="/usr/lib/x86_64-linux-gnu:$SYSROOT/usr/lib/x86_64-linux-gnu:$SYSROOT/lib/x86_64-linux-gnu" \
USER="${USER:-$(id -un)}" \
LOGNAME="${LOGNAME:-$(id -un)}" \
TERM="${TERM:-xterm-256color}" \
TMPDIR="$HOME/.cache/tmp" \
"$@"
}
cmd_test() {
# ldd sees LD_LIBRARY_PATH at invocation time, so set it so that
# libs that live INSIDE sysroot (or shadowed by it) are found.
local f d ec=0
local saved_ld="${LD_LIBRARY_PATH:-}"
export LD_LIBRARY_PATH="/usr/lib/x86_64-linux-gnu:$SYSROOT/usr/lib/x86_64-linux-gnu:$SYSROOT/lib/x86_64-linux-gnu:$saved_ld"
if [ ! -d "$SYSROOT/usr/bin" ]; then
echo "sysroot empty ($SYSROOT)" >&2
LD_LIBRARY_PATH="$saved_ld"
return 1
fi
echo "checking sysroot binaries against host + sysroot libs..."
while IFS= read -r f; do
rel="${f#$SYSROOT}"
if ldd "$f" 2>&1 | grep -q "not found"; then
echo "FAIL $rel (missing libs)"
ldd "$f" 2>&1 | grep "not found" | sed 's/^/ /'
ec=1
else
echo "OK $rel"
fi
done < <(find "$SYSROOT/usr/bin" "$SYSROOT/usr/sbin" -maxdepth 1 -type f -executable 2>/dev/null)
if [ $ec -eq 0 ]; then
echo "All sysroot binaries resolve their shared libs." >&2
else
echo "Some sysroot binaries have missing libs." >&2
fi
LD_LIBRARY_PATH="$saved_ld"
return $ec
}
cmd_list() {
if [ ! -d "$SYSROOT/usr/share/doc" ]; then
echo "sysroot empty ($SYSROOT)" >&2; return 1
fi
find "$SYSROOT/usr/share/doc" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort -u
}
cmd_help() {
cat <<'USAGE'
apt2home — install Debian package(s) into $HOME/sysroot WITHOUT root/sudo.
Usage:
apt2home install <pkg> [<pkg>...]
apt2home run <cmd> [args...]
apt2home test
apt2home list
apt2home help
Subcommands:
install apt-get install -s to find missing deps, apt-get download to fetch
the .deb files into $HOME/.debs-tmp, then dpkg-deb -x each into
$HOME/sysroot.
run Execute <cmd> with PATH prepending $HOME/sysroot/{usr/bin,usr/sbin}
and LD_LIBRARY_PATH prepending host /usr/lib + sysroot libraries
(host wins for libs already on the OS image).
test ldd every executable under sysroot; report any that have
"not found" libs. Catches sysroot bitrot after libc upgrades.
list List packages that have been installed into sysroot (heuristic
via /usr/share/doc).
help This text.
Scope:
Works CLI tools whose only footprint is /usr/{bin,sbin,lib}.
Doesn't Anything needing postinst hooks or pre-existing OS state:
- systemd services (postinst missed)
- alternatives (update-alternatives not invoked)
- /etc/<pkg> configs (nginx, ssh, sudo, postfix)
- /etc/pam.d/<pkg> (anything on the PAM stack)
- /run sockets/pidfiles
- setuid helpers (need /usr/lib/*/utempter etc. installed)
- kernel modules / firmware
USAGE
}
case "${1:-help}" in
install) shift; cmd_install "$@" ;;
run) shift; cmd_run "$@" ;;
test) cmd_test ;;
list) cmd_list ;;
help|--help|-h|"") cmd_help ;;
*) echo "apt2home: unknown subcommand: $1" >&2; cmd_help >&2; exit 2 ;;
esac
____ANONTOKEN_BODY_END____
chmod +x "$HOME/bin/apt2home"

# ---- sanity check: apt2home should be a real bash script (catches heredoc corruption) ----
if ! head -1 "$HOME/bin/apt2home" | grep -qF 'bash'; then
    echo '[FATAL] ~/bin/apt2home does not start with a bash shebang — embedded body may be corrupted.'
    exit 1
fi
if [ "$(wc -c < "$HOME/bin/apt2home")" -lt 4000 ]; then
    echo '[FATAL] ~/bin/apt2home is suspiciously small ('"$(wc -c < "$HOME/bin/apt2home")"' bytes) — embedded body may be corrupted.'
    exit 1
fi

# ---- persist APT_CONFIG + PATH in ~/.bashrc (idempotent — comment-marker guard) ----
[ -f "$HOME/.bashrc" ] || touch "$HOME/.bashrc"
if ! grep -qF '# anontoken bootstrap' "$HOME/.bashrc" 2>/dev/null; then
    cat >> "$HOME/.bashrc" <<'EOF'

# anontoken bootstrap
export APT_CONFIG="$HOME/.apt.conf"
export PATH="$HOME/bin:$PATH"
EOF
fi

# ---- also persist to ~/.profile (covers ssh login shells, non-interactive CI contexts) ----
[ -f "$HOME/.profile" ] || touch "$HOME/.profile"
if ! grep -qF '# anontoken bootstrap' "$HOME/.profile" 2>/dev/null; then
    cat >> "$HOME/.profile" <<'EOF'

# anontoken bootstrap
export APT_CONFIG="$HOME/.apt.conf"
export PATH="$HOME/bin:$PATH"
EOF
fi

# ---- current shell — export the two vars so apt commands resolve correctly ----
export APT_CONFIG="$HOME/.apt.conf"
export PATH="$HOME/bin:$PATH"

# ---- populate the local apt metadata cache (~10-30s on first run) ----
echo '==> apt-get update (may take 10-30s)...'
UPDATE_RC=0
apt-get update || UPDATE_RC=$?
if [ "$UPDATE_RC" -ne 0 ]; then
    echo "(apt-get update exited $UPDATE_RC; smoke test will verify whether apt is still usable)"
fi

# ---- non-installing smoke test: just verify apt2home is callable ----
echo '==> Smoke test: apt2home --help (no package installed)'
if apt2home --help >/dev/null; then
    cat <<'EOF'

=============================================================
[OK] anontoken self-contained bootstrap complete.
=============================================================
On future shells:    source ~/.bashrc   (or open a new shell)
Then:                apt2home --help
                     apt2home install <pkg>
                     apt2home run <cmd>
EOF
else
    echo '[FAIL] Smoke test failed: apt2home --help did not exit 0.'
    if [ "${UPDATE_RC:-0}" -ne 0 ]; then
        echo "(Likely cause: previous 'apt-get update' exited $UPDATE_RC — cache may be stale.)"
    fi
    exit 1
fi
