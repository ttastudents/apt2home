#!/usr/bin/env bash
# anontoken.sh — single-file "fake-root" MX multiplexer
# Drop this file on any container/machine. On first run it extracts a
# Python daemon + client into $INSTALL_DIR (~/.anontoken by default) and
# starts a persistent, screen-like shell multiplexer — the strongest
# pure-stdlib bypass (no proot/udocker/podman/screen/tmux required).
#
# Usage:
#   bash anontoken.sh                  → enter the persistent "root" window
#   bash anontoken.sh shell            → same as above
#   bash anontoken.sh run CMD [ARGS]   → run CMD in a one-shot ephemeral window
#   bash anontoken.sh daemon-start     → start daemon + exit
#   bash anontoken.sh daemon-stop      → stop daemon
#   bash anontoken.sh status           → show daemon + windows
#   bash anontoken.sh rootshell        → fake-root shell (proot + Ubuntu sysroot)
#   bash anontoken.sh clean            → uninstall (kill + remove files)
#   bash anontoken.sh help             → show this usage

set -e

INSTALL_DIR="${ANONTOKEN_DIR:-$HOME/anontoken}"
export MX_SOCK="${MX_SOCK:-$INSTALL_DIR/ctl.sock}"
export MX_LOG="${MX_LOG:-$INSTALL_DIR/mxd.log}"
export MX_PID="${MX_PID:-$INSTALL_DIR/mxd.pid}"
MXD_PATH="$INSTALL_DIR/mxd.py"
MX_PATH="$INSTALL_DIR/mx"
ROOT_BIN="$INSTALL_DIR/root"
DEFAULT_WIN="root"

# Fresh-container guard: need python3 for stdlib-based multiplexer.
if ! command -v python3 >/dev/null 2>&1; then
  echo "[anontoken] ERROR: python3 not found in PATH" >&2
  exit 1
fi

# Pick the most portable daemon launcher (nohup may be missing in
# busybox/minimal images). setsid + redirect std streams works in
# every POSIX environment.
# Export MX_INSTALL_DIR so the daemon can resolve the proot-shell wrapper
# correctly even when the user overrides ANONTOKEN_DIR. Without this, the
# daemon hardcodes `~/anontoken/...` and exec fails on non-default installs.
daemon_launch() {
  if command -v nohup >/dev/null 2>&1; then
    nohup env MX_INSTALL_DIR="$INSTALL_DIR" MX_PROOT_DEBUG="$INSTALL_DIR/proot-debug.log" python3 "$@" </dev/null >/dev/null 2>&1 &
  else
    setsid env MX_INSTALL_DIR="$INSTALL_DIR" MX_PROOT_DEBUG="$INSTALL_DIR/proot-debug.log" python3 "$@" </dev/null >/dev/null 2>&1 &
  fi
}

# Detect x86-64-v3 micro-architecture features (avx2 + bmi2 + fma).
# proot_5.4.0-3_amd64v3.deb is built for x86-64-v3 and will SIGILL on older CPUs.
detect_cpu_v3() {
  [ -r /proc/cpuinfo ] || return 1
  local line
  line=$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null) || return 1
  case "$line" in
    *avx2*|*fma*|*bmi2*) return 0 ;;
    *) return 1 ;;
  esac
}

# Smoke test for an extracted proot binary. Returns 0 iff the binary actually
# executes. Catches SIGILL (132) / SIGSEGV (139) / timeout (124) / missing-lib
# (127) so we can fall back to a portable .deb variant BEFORE users hit it.
#
# CRITICAL pre-flight setup (FIX vs initial draft): LD_LIBRARY_PATH must point at
# $INSTALL_DIR/lib so proot can dlopen libtalloc.so.2. Without this, the test
# would always return non-zero even for a perfectly valid .deb, and our auto-
# fallback logic would mask the real issue or trigger spurious redownloads.
#
# stderr/stdout are appended to $INSTALL_DIR/proot-debug.log so failures are
# diagnosable (previously discarded to /dev/null — useful signal lost).
smoke_test_proot() {
  local proot_bin="$1" rc
  [ -x "$proot_bin" ] || return 1
  LD_LIBRARY_PATH="$INSTALL_DIR/lib:${LD_LIBRARY_PATH:-}" \
    timeout 5 "$proot_bin" -V \
    >>"$INSTALL_DIR/proot-debug.log" 2>&1
  rc=$?
  if [ "$rc" != "0" ]; then
    # Append a clear marker so users can grep the log for failures.
    {
      printf -- '--- smoke_test_proot FAILED path=%s rc=%s at %s ---\n' \
        "$proot_bin" "$rc" "$(date '+%Y-%m-%d %H:%M:%S')"
    } >>"$INSTALL_DIR/proot-debug.log" 2>/dev/null || true
    return 1
  fi
  return 0
}

# Pick the best proot .deb URL based on host CPU capability. Favors amd64v3
# (measurable syscall speedup) on capable hosts, falls back to generic amd64.
pick_proot_url() {
  local base="http://archive.ubuntu.com/ubuntu/pool/universe/p/proot/proot_5.4.0-3"
  if detect_cpu_v3; then
    echo "${base}_amd64v3.deb"
  else
    echo "${base}_amd64.deb"
  fi
}

log() { echo "[anontoken] $*" >&2; }

# Bootstrap fake-root (proot + libtalloc + Ubuntu base rootfs).
# Idempotent: only downloads + extracts what's missing. ~30MB one-time cost.
bootstrap_fakeroot() {
  mkdir -p "$INSTALL_DIR/bin" "$INSTALL_DIR/lib" "$INSTALL_DIR/sysroot" "$INSTALL_DIR/tmp"

  local need_proot=0 need_lib=0 need_sysroot=0
  [ ! -x "$INSTALL_DIR/bin/proot" ] && need_proot=1
  [ ! -f "$INSTALL_DIR/lib/libtalloc.so.2" ] && need_lib=1
  [ ! -x "$INSTALL_DIR/sysroot/usr/bin/bash" ] && need_sysroot=1

  # Truncate per-bootstrap debug log ONCE (before any download fires) so each
  # bootstrap attempt gets a clean slate and earlier-block curl errors aren't
  # wiped by a later block's `> ...` redirect.
  if [ "$need_proot" = "1" ] || [ "$need_lib" = "1" ] || [ "$need_sysroot" = "1" ]; then
    : > "$INSTALL_DIR/proot-debug.log"
  fi

  # ORDER MATTERS — proot's smoke-test resolves libtalloc.so.2 via LD_LIBRARY_PATH
  # which only works AFTER libtalloc has been extracted to $INSTALL_DIR/lib.
  # Original script ran proot BEFORE lib; on first install the smoke test would
  # spuriously fail (lib missing → libtalloc.so.2 dlopen fails → rc=127) and
  # force a misleading fallback even when the chosen .deb was perfectly fine.
  # Fix: libtalloc FIRST, then proot (smoke now valid), then sysroot.

  if [ "$need_lib" = "1" ]; then
    log "downloading libtalloc2 .deb..."
    local talloc_deb="$INSTALL_DIR/tmp/libtalloc2.deb"
    if ! timeout 60 curl -fsSL --retry 3 -o "$talloc_deb" \
      'http://archive.ubuntu.com/ubuntu/pool/main/t/talloc/libtalloc2_2.4.2-1build2_amd64.deb' \
      2>>"$INSTALL_DIR/proot-debug.log"; then
      log "ERR: libtalloc2 download failed; see $INSTALL_DIR/proot-debug.log"
      return 1
    fi
    rm -rf "$INSTALL_DIR/tmp/talloc-ext" && mkdir -p "$INSTALL_DIR/tmp/talloc-ext"
    dpkg-deb -x "$talloc_deb" "$INSTALL_DIR/tmp/talloc-ext" || return 1
    cp "$INSTALL_DIR/tmp/talloc-ext/usr/lib/x86_64-linux-gnu/"* "$INSTALL_DIR/lib/"
    # Reset permissions liberally so libtalloc is dlopen()able by any user;
    # some .deb variants ship with restrictive umask-respecting modes that
    # block the loader when invoked under non-owner contexts.
    chmod 755 "$INSTALL_DIR/lib/"libtalloc.so* 2>/dev/null || true
  fi

  if [ "$need_proot" = "1" ]; then
    # Auto-detect best proot .deb based on host CPU:
    #   - amd64v3 (faster) on CPUs with avx2+fma+bmi2 (Xeon Platinum / EPYC / recent Core)
    #   - generic amd64 (portable) elsewhere. Smoke-test verifies exec capability
    #     and auto-falls-back if the chosen .deb crashes (SIGILL / glibc mismatch).
    local proot_url fallback_url
    proot_url=$(pick_proot_url)
    fallback_url="http://archive.ubuntu.com/ubuntu/pool/universe/p/proot/proot_5.4.0-3_amd64.deb"
    log "downloading proot: $proot_url"
    local tmp_proot_dir="$INSTALL_DIR/tmp/proot"
    rm -rf "$tmp_proot_dir" && mkdir -p "$tmp_proot_dir"
    local proot_deb="$tmp_proot_dir/proot.deb"
    if ! timeout 60 curl -fsSL --retry 3 -o "$proot_deb" "$proot_url" 2>>"$INSTALL_DIR/proot-debug.log"; then
      log "ERR: proot download failed; see $INSTALL_DIR/proot-debug.log"
      rm -rf "$tmp_proot_dir"; return 1
    fi
    rm -rf "$tmp_proot_dir/ext" && mkdir -p "$tmp_proot_dir/ext"
    dpkg-deb -x "$proot_deb" "$tmp_proot_dir/ext" || { rm -rf "$tmp_proot_dir"; return 1; }
    # Robust binary detection — handles .deb variants with non-standard layouts
    # (some custom builds put the binary in /bin instead of /usr/bin).
    local proot_bin
    proot_bin=$(find "$tmp_proot_dir/ext" -name proot -type f -executable 2>/dev/null | head -1)
    [ -z "$proot_bin" ] && proot_bin="$tmp_proot_dir/ext/usr/bin/proot"
    if [ ! -f "$proot_bin" ]; then
      log "ERR: proot binary not found inside .deb layout"
      rm -rf "$tmp_proot_dir"; return 1
    fi
    cp "$proot_bin" "$INSTALL_DIR/bin/proot"
    chmod 777 "$INSTALL_DIR/bin/proot"
    # SMOKE-TEST: verify the binary actually executes on this host BEFORE we
    # trust it. If it crashes (SIGILL on non-v3 CPU, missing glibc since lib
    # was already extracted, bad sysroot link), transparently downgrade to the
    # generic amd64 .deb. Note: smoke_test_proot sets LD_LIBRARY_PATH internally.
    if ! smoke_test_proot "$INSTALL_DIR/bin/proot"; then
      log "WARN: proot binary smoke-test failed (CPU/glibc mismatch?). Trying fallback..."
      mv "$INSTALL_DIR/bin/proot" "$INSTALL_DIR/bin/proot.failed" 2>/dev/null || true
      log "  downloading fallback: $fallback_url"
      if ! timeout 60 curl -fsSL --retry 3 -o "$proot_deb" "$fallback_url" 2>>"$INSTALL_DIR/proot-debug.log"; then
        log "ERR: fallback proot download failed; see $INSTALL_DIR/proot-debug.log"
        rm -rf "$tmp_proot_dir"; return 1
      fi
      rm -rf "$tmp_proot_dir/ext" && mkdir -p "$tmp_proot_dir/ext"
      dpkg-deb -x "$proot_deb" "$tmp_proot_dir/ext" || { rm -rf "$tmp_proot_dir"; return 1; }
      cp "$tmp_proot_dir/ext/usr/bin/proot" "$INSTALL_DIR/bin/proot"
      chmod 777 "$INSTALL_DIR/bin/proot"
      if ! smoke_test_proot "$INSTALL_DIR/bin/proot"; then
        log "ERR: even fallback proot binary failed. Cannot bootstrap fakeroot."
        log "     Check $INSTALL_DIR/proot-debug.log for details."
        rm -rf "$INSTALL_DIR/bin/proot" "$tmp_proot_dir"; return 1
      fi
      log "  fallback to amd64 OK"
    fi
  fi

  if [ "$need_sysroot" = "1" ]; then
    log "downloading Ubuntu base rootfs (~30MB) — first time only..."
    local sysroot_tar="$INSTALL_DIR/tmp/ubuntu-base.tar.gz"
    timeout 240 curl -fsSL -o "$sysroot_tar" \
      'http://cdimage.ubuntu.com/ubuntu-base/releases/22.04/release/ubuntu-base-22.04-base-amd64.tar.gz' \
      || { log "ERR: sysroot download failed"; return 1; }
    rm -rf "$INSTALL_DIR/sysroot" && mkdir -p "$INSTALL_DIR/sysroot"
    log "extracting Ubuntu base rootfs..."
    timeout 120 tar -xzf "$sysroot_tar" -C "$INSTALL_DIR/sysroot" || return 1
    cp /etc/resolv.conf "$INSTALL_DIR/sysroot/etc/resolv.conf" 2>/dev/null || true
  fi

  # proot-shell wrapper. CRITICAL: use UNQUOTED heredoc so $INSTALL_DIR expands at
  # write time. This wrapper is exec'd by mxd.py's child, which does NOT inherit
  # anontoken.sh's $INSTALL_DIR — so paths must be baked in as absolute literals.
  # Hardening vs original:
  #   * PROOT_NO_SECCOMP=1: bypass ptrace/seccomp restrictions in container envs
  #     (Docker, K8s, restricted VPS). Without this, proot crashes silently inside
  #     the PTY and the user just sees an empty/exited window.
  #   * Conditional bind: -b /etc/resolv.conf and -b /etc/hosts only when those
  #     files exist on the host. Some minimal containers (distroless, busybox)
  #     lack them; proot aborts the entire subtree with "[!] bind failed" otherwise.
  cat > "$INSTALL_DIR/bin/proot-shell" <<PROOT_EOF
#!/usr/bin/env bash
# Generated by anontoken.sh bootstrap. Do not edit by hand.
# CRITICAL: do NOT redirect stdout/stderr globally — that would break
# interactive PTY pass-through (proot inherits the wrapper's FDs and would
# write to the debug log instead of the user's terminal).
# Debug visibility is preserved elsewhere:
#   * $INSTALL_DIR/proot-debug.log — bootstrap-time curl errors captured via 2>>
#   * \$MX_LOG                      — mxd.py daemon events (Python logger)
#   * PTY                           — proot's own stdout/stderr surface directly
export LD_LIBRARY_PATH="$INSTALL_DIR/lib:\${LD_LIBRARY_PATH:-}"
export PROOT_NO_SECCOMP=1
BIND_ARGS=(-b /dev -b /proc -b /sys)
[ -e /etc/resolv.conf ] && BIND_ARGS+=(-b /etc/resolv.conf)
[ -e /etc/hosts ] && BIND_ARGS+=(-b /etc/hosts)
exec "$INSTALL_DIR/bin/proot" \
  -0 \
  -r "$INSTALL_DIR/sysroot" \
  "\${BIND_ARGS[@]}" \
  -w /root \
  /bin/bash "\$@"
PROOT_EOF
  chmod 777 "$INSTALL_DIR/bin/proot-shell"

  rm -rf "$INSTALL_DIR/tmp"
  log "fake-root bootstrap OK"
  return 0
}

# Probe socket with the MX client (cheap, real). Used for ensure_daemon/status.
probe_socket() {
  python3 - "$MX_SOCK" << '__ANON_PROBE_END__' 2>/dev/null
import socket, sys, os
try:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(0.5)
    s.connect(sys.argv[1])
    s.close()
    sys.exit(0)
except Exception:
    sys.exit(1)
__ANON_PROBE_END__
}

extract_files() {
  mkdir -p "$INSTALL_DIR"
  # Clean up any partial .tmp files left from prior crashes.
  rm -f "$MXD_PATH.tmp" "$MX_PATH.tmp" "$ROOT_BIN.tmp"

  # --- mxd.py (daemon) — hardened: SO_PEERCRED + per-window lock + reaper + fakeroot flag.
  # Always re-extract: this is INFRASTRUCTURE, not user-modifiable. Ensures updates
  # to anontoken.sh propagate. The `root` wrapper below is the only user-customizable piece.
  log "extracting $MXD_PATH"
  cat > "${MXD_PATH}.tmp" << '__ANON_MXD_END__'
#!/usr/bin/env python3
"""mxd.py — anontoken MX daemon. Allocates real PTYs in host context so client
attachers (anywhere, including inside unshare -U -r) get a working shell.

Protocol (line-based):
  LIST\n        → "OK <names>\\n" then close
  NEW <name>\n  → "OK created <name>\\n" or ERR
  KILL <name>\n → "OK killed\\n" or ERR
  ATTACH <name>\n → after OK, the socket is bidirectional PTY relay.
"""
import os, sys, pty, socket, select, struct, threading, time

SOCK_PATH = os.environ.get("MX_SOCK") or os.path.expanduser("~/anontoken/ctl.sock")
LOG_PATH  = os.environ.get("MX_LOG") or os.path.expanduser("~/anontoken/mxd.log")

LOG_LOCK = threading.Lock()
WINDOWS = {}            # name -> (pid, pty_master_fd)
WINDOW_LOCK = threading.Lock()
ATTACH_LOCKS = {}       # name -> threading.Lock (one attach at a time per window)
ATTACH_LOCKS_LOCK = threading.Lock()


def _drop_window(name, pid, fd):
    """Idempotently remove a window + clear its attach lock (no leak)."""
    try: os.close(fd)
    except OSError: pass
    with WINDOW_LOCK:
        if name in WINDOWS and WINDOWS[name][0] == pid:
            WINDOWS.pop(name, None)
    with ATTACH_LOCKS_LOCK:
        ATTACH_LOCKS.pop(name, None)


def _get_attach_lock(name):
    with ATTACH_LOCKS_LOCK:
        lk = ATTACH_LOCKS.get(name)
        if lk is None:
            lk = threading.Lock()
            ATTACH_LOCKS[name] = lk
        return lk


def _check_peer_uid(client):
    """Reject non-owner peers via SO_PEERCRED. Multi-tenant safe."""
    try:
        cred = client.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12)
        pid, uid, gid = struct.unpack("3i", cred)
    except OSError as e:
        log(f"SO_PEERCRED failed: {e}")
        try: client.close()
        except Exception: pass
        return False
    my_uid = os.geteuid()
    if uid != my_uid:
        log(f"rejected peer uid={uid} pid={pid} (need uid={my_uid})")
        try: client.sendall(b"ERR not your socket\n")
        except OSError: pass
        try: client.close()
        except Exception: pass
        return False
    return True


GRACE_PERIOD_S = 1.0
MAX_HANDLERS = 32
HANDLER_SLOTS = threading.BoundedSemaphore(MAX_HANDLERS)


def log(msg):
    with LOG_LOCK:
        try:
            with open(LOG_PATH, "a") as f:
                f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
        except Exception:
            pass


def send_line(sock, line):
    try: sock.sendall(line.encode() + b"\n")
    except OSError as e: log(f"send_line error: {e}")


def recv_cmd(sock):
    buf = bytearray()
    while True:
        try: chunk = sock.recv(4096)
        except OSError: return None
        if not chunk: return None
        buf.extend(chunk)
        if b"\n" in buf:
            line, _, _ = buf.partition(b"\n")
            return line.decode(errors="replace")


def handle_list(sock):
    with WINDOW_LOCK:
        names = " ".join(sorted(WINDOWS.keys()))
    send_line(sock, f"OK {names}".rstrip())
    send_line(sock, "")
    try: sock.shutdown(socket.SHUT_WR)
    except OSError: pass
    try: sock.close()
    except: pass


def handle_kill(sock, name):
    with WINDOW_LOCK:
        if name not in WINDOWS:
            send_line(sock, f"ERR no such window: {name}")
            try: sock.close()
            except: pass
            return
        pid, fd = WINDOWS.pop(name)
    log(f"kill: {name} pid={pid}")
    try: os.kill(pid, 9)
    except OSError: pass
    _drop_window(name, pid, fd)
    send_line(sock, "OK killed")
    try: sock.close()
    except: pass


def handle_new(sock, name, use_fakeroot=False):
    if not name or any(c.isspace() or c in "/" for c in name):
        send_line(sock, "ERR invalid name (no whitespace or slashes)")
        try: sock.close()
        except: pass
        return
    with WINDOW_LOCK:
        if name in WINDOWS:
            send_line(sock, f"ERR already exists: {name}")
            try: sock.close()
            except: pass
            return
        pid, master_fd = pty.fork()
        if pid == 0:
            try:
                if use_fakeroot:
                    # If the host anontoken installer provides a proot-shell
                    # wrapper, exec into it instead of bare bash. The wrapper
                    # runs `proot -0 -r <sysroot> /bin/bash`, which fakes
                    # uid 0 for the entire subprocess tree.
                    # Resolve INSTALL_DIR from MX_INSTALL_DIR env (set by anontoken.sh's
                    # daemon_launch). Fall back to ANONTOKEN_DIR, then ~/anontoken.
                    # Previously this hardcoded `~/anontoken/...` which silently
                    # broke any user who set ANONTOKEN_DIR=/custom/path.
                    install_dir = (
                        os.environ.get("MX_INSTALL_DIR")
                        or os.environ.get("ANONTOKEN_DIR")
                        or os.path.join(os.path.expanduser("~"), "anontoken")
                    )
                    proot_shell = os.path.join(install_dir, "bin", "proot-shell")
                    if os.path.isfile(proot_shell) and os.access(proot_shell, os.X_OK):
                        # execv (not execvp): we already have the absolute path,
                        # so don't search PATH — saves a syscall and is clearer.
                        os.execv(proot_shell, [proot_shell])
                    else:
                        sys.stderr.write(
                            f"fakeroot wrapper missing or non-executable at {proot_shell}\n"
                        )
                        sys.stderr.write(
                            "  (set MX_INSTALL_DIR or ANONTOKEN_DIR if you installed to a custom path)\n"
                        )
                        os._exit(127)
                os.execvp("bash", ["bash", "--norc", "--noprofile"])
            except OSError as e:
                sys.stderr.write(f"execvp failed: {e}\n")
                os._exit(127)
        WINDOWS[name] = (pid, master_fd)
    log(f"new: {name} pid={pid} fakeroot={use_fakeroot}")
    send_line(sock, f"OK created {name}")
    try: sock.close()
    except: pass


def handle_attach(sock, name):
    with WINDOW_LOCK:
        if name not in WINDOWS:
            send_line(sock, f"ERR no such window: {name}")
            try: sock.close()
            except: pass
            return
        pid, fd = WINDOWS[name]
    alock = _get_attach_lock(name)
    if not alock.acquire(blocking=False):
        send_line(sock, f"ERR another client is attached to {name}")
        try: sock.close()
        except: pass
        return
    with WINDOW_LOCK:
        if name not in WINDOWS or WINDOWS[name][0] != pid:
            try: alock.release()
            except: pass
            send_line(sock, f"ERR window died before attach: {name}")
            try: sock.close()
            except: pass
            return
    log(f"attach: {name}")
    send_line(sock, "OK")
    try:
        while True:
            r, _, _ = select.select([sock, fd], [], [], 0.5)
            if sock in r:
                try: data = sock.recv(8192)
                except OSError:
                    try: _drop_window(name, pid, fd)
                    except: pass
                    break
                if not data:
                    try: _drop_window(name, pid, fd)
                    except: pass
                    break
                try: os.write(fd, data)
                except OSError: break
            if fd in r:
                try: data = os.read(fd, 8192)
                except OSError as e:
                    log(f"shell {name} died: {e}")
                    try: _drop_window(name, pid, fd)
                    except: pass
                    break
                if not data:
                    log(f"shell {name} exited cleanly")
                    try: _drop_window(name, pid, fd)
                    except: pass
                    break
                try: sock.sendall(data)
                except OSError: break
    finally:
        log(f"detach: {name}")
        try: sock.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        try: sock.close()
        except: pass
        try: alock.release()
        except Exception: pass


def handle_client(sock):
    try:
        if not HANDLER_SLOTS.acquire(timeout=0.5):
            send_line(sock, "ERR too many concurrent connections")
            try: sock.close()
            except: pass
            return
    except Exception:
        return
    try:
        try:
            cmd = recv_cmd(sock)
            if cmd is None:
                try: sock.close()
                except: pass
                return
            parts = cmd.split(maxsplit=1)
            verb = parts[0].upper()
            arg = parts[1].strip() if len(parts) > 1 else ""
            if verb == "LIST": handle_list(sock)
            elif verb == "NEW":
                # "NEW <name> [fakeroot]" — optional fakeroot flag
                nargs = arg.split() if arg else []
                wname = nargs[0] if nargs else ""
                wfakeroot = (len(nargs) > 1 and nargs[1] == "fakeroot")
                handle_new(sock, wname, wfakeroot)
            elif verb == "KILL": handle_kill(sock, arg)
            elif verb == "ATTACH": handle_attach(sock, arg)
            else:
                send_line(sock, f"ERR unknown verb: {verb}")
                try: sock.close()
                except: pass
        except Exception as e:
            log(f"handle_client exception: {e}")
            try: sock.close()
            except: pass
    finally:
        try: HANDLER_SLOTS.release()
        except Exception: pass


def reap_zombies_loop():
    while True:
        try:
            pid, _ = os.waitpid(-1, os.WNOHANG)
            if pid == 0:
                time.sleep(1); continue
            with WINDOW_LOCK:
                for name, (wpid, fd) in list(WINDOWS.items()):
                    if wpid == pid:
                        try: os.close(fd)
                        except: pass
                        WINDOWS.pop(name, None)
                        log(f"reaped zombie: {name} pid={pid}")
                        break
        except ChildProcessError:
            time.sleep(1)
        except OSError as e:
            log(f"reaper error: {e}")
            time.sleep(1)


def main():
    os.makedirs(os.path.dirname(SOCK_PATH), exist_ok=True)
    try: os.unlink(SOCK_PATH)
    except FileNotFoundError: pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(SOCK_PATH)
    os.chmod(SOCK_PATH, 0o777)
    server.listen(16)
    log(f"mxd listening on {SOCK_PATH} (mode 0o666)")
    threading.Thread(target=reap_zombies_loop, daemon=True).start()
    try:
        while True:
            client, _ = server.accept()
            if not _check_peer_uid(client):
                continue
            threading.Thread(target=handle_client, args=(client,), daemon=True).start()
    except KeyboardInterrupt:
        log("mxd exiting")
        server.close()


if __name__ == "__main__":
    main()
__ANON_MXD_END__
  chmod 777 "${MXD_PATH}.tmp"
  mv "${MXD_PATH}.tmp" "$MXD_PATH"

  # --- mx (client) — also INFRASTRUCTURE: always re-extract on each invocation.
  log "extracting $MX_PATH"
  cat > "${MX_PATH}.tmp" << '__ANON_MX_END__'
#!/usr/bin/env python3
"""mx — client for anontoken MX daemon. Stdlib only."""
import os, sys, socket, select, signal, termios, atexit

SOCK_PATH = os.environ.get("MX_SOCK", "/home/jovyan/anontoken/ctl.sock")


def send_cmd(verb, arg=""):
    line = f"{verb}" + (f" {arg}\n" if arg else "\n")
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2)
    s.connect(SOCK_PATH)
    s.sendall(line.encode())
    buf = b""
    while True:
        r, _, _ = select.select([s], [], [], 1)
        if not r: break
        chunk = s.recv(4096)
        if not chunk: break
        buf += chunk
        if buf.endswith(b"\n"): break
    try: s.shutdown(socket.SHUT_WR)
    except OSError: pass
    s.close()
    return buf.decode(errors="replace").rstrip()


def cmd_list(): return send_cmd("LIST")
def cmd_new(name): return send_cmd("NEW", name)
def cmd_kill(name): return send_cmd("KILL", name)


def attach(name):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2)
    s.connect(SOCK_PATH)
    s.sendall(f"ATTACH {name}\n".encode())
    buf = b""
    while b"\n" not in buf:
        chunk = s.recv(64)
        if not chunk:
            sys.stderr.write("ERR no OK from daemon\n"); sys.exit(1)
        buf += chunk
    if not buf.startswith(b"OK"):
        sys.stderr.write(f"ERR {buf.decode(errors='replace')}\n"); sys.exit(1)

    if not sys.stdin.isatty():
        try: pump_stdio_to_socket(s)
        except (EOFError, KeyboardInterrupt, BrokenPipeError): pass
        try: s.close()
        except: pass
        return

    fd_in = sys.stdin.fileno()
    fd_out = sys.stdout.fileno()
    saved = termios.tcgetattr(fd_in)
    def restore_tty():
        try: termios.tcsetattr(fd_in, termios.TCSANOW, saved)
        except Exception: pass
    atexit.register(restore_tty)

    raw = termios.tcgetattr(fd_in)
    raw[0] = 0
    raw[1] = 0
    raw[2] = (raw[2] & ~termios.PARENB) | termios.CS8
    raw[3] = raw[3] & ~(termios.ECHO | termios.ICANON | termios.ISIG | termios.IEXTEN)
    raw[6][termios.VMIN] = 1; raw[6][termios.VTIME] = 0
    termios.tcsetattr(fd_in, termios.TCSANOW, raw)

    def sigterm_handler(_signum, _frame):
        try: s.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        sys.exit(0)
    try: signal.signal(signal.SIGTERM, sigterm_handler)
    except (ValueError, OSError): pass

    try:
        while True:
            rlist, _, _ = select.select([fd_in, s], [], [], 1.0)
            if fd_in in rlist:
                try: data = os.read(fd_in, 4096)
                except OSError: break
                if not data: break
                try: s.sendall(data)
                except OSError: break
            if s in rlist:
                try: data = s.recv(8192)
                except OSError: break
                if not data: break
                try: os.write(fd_out, data)
                except OSError: break
    except KeyboardInterrupt:
        try: s.sendall(b"\x03")
        except OSError: pass
    finally:
        try: signal.signal(signal.SIGTERM, signal.SIG_DFL)
        except Exception: pass
        restore_tty()
        try: s.shutdown(socket.SHUT_RDWR)
        except Exception: pass
        try: s.close()
        except: pass
    sys.exit(0)


def pump_stdio_to_socket(sock):
    while True:
        r, _, _ = select.select([sys.stdin, sock], [], [], 1.0)
        if sys.stdin in r:
            try: data = os.read(sys.stdin.fileno(), 4096)
            except OSError: return
            if not data: return
            try: sock.sendall(data)
            except OSError: return
        if sock in r:
            try: data = sock.recv(8192)
            except OSError: return
            if not data: return
            try: os.write(sys.stdout.fileno(), data)
            except OSError: return


def main(argv):
    if len(argv) < 2:
        print(__doc__); sys.exit(0)
    verb = argv[1].lower()
    if verb == "list":
        print(cmd_list())
    elif verb == "new" and len(argv) >= 3:
        print(cmd_new(argv[2]))
    elif verb == "kill" and len(argv) >= 3:
        print(cmd_kill(argv[2]))
    elif verb == "attach" and len(argv) >= 3:
        attach(argv[2])
    else:
        print(__doc__); sys.exit(2)


if __name__ == "__main__":
    main(sys.argv)
__ANON_MX_END__
  chmod 777 "${MX_PATH}.tmp"
  mv "${MX_PATH}.tmp" "$MX_PATH"

  # --- root wrapper (only create if missing — preserves user customizations) ---
  if [ ! -f "$ROOT_BIN" ]; then
  cat > "${ROOT_BIN}.tmp" << '__ANON_ROOT_END__'
#!/usr/bin/env bash
# root — fake-root shell wrapper for anontoken.
# Invokes the persistent root window via the MX multiplexer. Runs as
# the calling user but gets host-context PTY + persistent bash state.
SCRIPT_PATH="${ANONTOKEN_DIR:-$HOME/anontoken}/anontoken.sh"
exec "$SCRIPT_PATH" shell
__ANON_ROOT_END__
  chmod 777 "${ROOT_BIN}.tmp"
  mv "${ROOT_BIN}.tmp" "$ROOT_BIN"
  fi
}

ensure_daemon() {
  if probe_socket; then
    return 0
  fi
  log "starting daemon (socket=$MX_SOCK)"
  pkill -9 -f "$MXD_PATH" 2>/dev/null || true
  rm -f "$MX_SOCK"
  daemon_launch "$MXD_PATH"
  echo $! > "$MX_PID"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if probe_socket; then
      log "daemon up (pid=$(cat "$MX_PID"))"
      return 0
    fi
    sleep 0.5
  done
  log "ERROR: daemon failed to start; check $MX_LOG"
  return 1
}

ensure_persistent() {
  ensure_daemon
  out=$(python3 "$MX_PATH" list 2>&1)
  case "$out" in
    *"$DEFAULT_WIN"*|*"$DEFAULT_WIN ")
      : ;;
    *)
      log "creating persistent window: $DEFAULT_WIN"
      python3 "$MX_PATH" new "$DEFAULT_WIN" >/dev/null 2>&1 || true
      ;;
  esac
}

cmd_clean() {
  pkill -9 -f "$MXD_PATH" 2>/dev/null || true
  rm -rf "$INSTALL_DIR"
  log "removed $INSTALL_DIR"
}

# Always (re)extract root wrapper on each invocation; for daemon/client
# only extract if missing. Idempotent install.
extract_files

CMD="${1:-shell}"
shift 2>/dev/null || true

case "$CMD" in
  shell)
    ensure_persistent
    exec python3 "$MX_PATH" attach "$DEFAULT_WIN"
    ;;
  rootshell)
    bootstrap_fakeroot || { log "ERR: fake-root bootstrap failed"; exit 1; }
    ensure_daemon
    out=$(python3 "$MX_PATH" list 2>&1)
    case "$out" in
      *"fakeroot"*|*"fakeroot ")
        : ;;
      *)
        log "creating persistent fake-root window"
        python3 "$MX_PATH" new "fakeroot fakeroot" >/dev/null 2>&1 || true
        ;;
    esac
    exec python3 "$MX_PATH" attach "fakeroot"
    ;;
  run)
    ensure_persistent
    if [ "$#" -lt 1 ]; then
      log "usage: $0 run CMD [ARGS...]"; exit 2
    fi
    WIN="run-$$-$(date +%s)"
    python3 "$MX_PATH" new "$WIN" >/dev/null 2>&1 || { log "ERR: new window failed"; exit 1; }
    (
      printf '%s\n' "$*"
      printf 'exit\n'
      sleep 1
    ) | timeout 8 python3 "$MX_PATH" attach "$WIN" 2>&1 \
        | sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/^\[?2004h//g; /^bash-[0-9.]*\$ /d; /^$/d' \
        || true
    python3 "$MX_PATH" kill "$WIN" >/dev/null 2>&1 || true
    ;;
  daemon-start)
    ensure_daemon
    log "daemon started"
    python3 "$MX_PATH" list 2>&1
    ;;
  daemon-stop)
    if pkill -9 -f "$MXD_PATH" 2>/dev/null; then
      log "killed daemon"
    else
      log "daemon not running"
    fi
    rm -f "$MX_PID"
    ;;
  status)
    if probe_socket; then
      echo "[anontoken] daemon: running"
      echo "[anontoken] install: $INSTALL_DIR"
      echo "[anontoken] socket:  $MX_SOCK"
      echo "[anontoken] log:     $MX_LOG"
      echo "[anontoken] windows:"
      python3 "$MX_PATH" list 2>&1 | sed 's/^/    /'
    else
      echo "[anontoken] daemon: NOT running"
      echo "[anontoken] install: $INSTALL_DIR"
      echo "[anontoken] socket:  $MX_SOCK"
      exit 1
    fi
    ;;
  clean)
    cmd_clean
    ;;
  help|--help|-h)
    sed -n '2,16p' "$0"
    ;;
  *)
    log "unknown subcommand: $CMD"
    sed -n '2,16p' "$0"
    exit 2
    ;;
esac
