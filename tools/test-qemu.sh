#!/usr/bin/env bash
# End-to-end QEMU test for vela: boot, wait for sshd, run exec + interactive
# pty sessions over SSH using OpenSSH's client (password auth via SSH_ASKPASS).
#
# Usage:
#   tools/test-qemu.sh                       # qemu (M-mode, virtio-blk)
#   PLATFORM=qemu-sbi tools/test-qemu.sh     # OpenSBI S-mode + virtio-blk
#   PLATFORM=qemu-ramdisk tools/test-qemu.sh # OpenSBI S-mode + embedded ramdisk
#
# Environment:
#   QEMU       QEMU binary (default: qemu-system-riscv64)
#   OPENSBI    path to OpenSBI fw_dynamic.bin (S-mode platforms)
#   SSH_PORT   host TCP port to use (default: 2222)
#   FWD_PORT   host port forwarded to guest 2224 for -R tests (default: SSH_PORT+2)
#   FWD_LOCAL  host port used by the ssh -L test (default: SSH_PORT+3)
#   OPTIMIZE   Zig optimize mode (e.g. ReleaseSafe); default: Zig's default (Debug)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PLATFORM="${PLATFORM:-qemu}"
QEMU="${QEMU:-qemu-system-riscv64}"
OPENSBI="${OPENSBI:-/usr/lib/riscv64-linux-gnu/opensbi/generic/fw_dynamic.bin}"
SSH_PORT="${SSH_PORT:-2222}"
FWD_PORT="${FWD_PORT:-$((SSH_PORT + 2))}"
FWD_LOCAL="${FWD_LOCAL:-$((SSH_PORT + 3))}"

if [[ "$PLATFORM" == duo* ]]; then
  echo "$PLATFORM boots on real hardware; use PLATFORM=qemu-ramdisk for the closest QEMU test" >&2
  exit 2
fi

echo "== building platform=$PLATFORM =="
rm -f fs.img
ZIG_FLAGS=(-Dplatform="$PLATFORM")
if [[ -n "${OPTIMIZE:-}" ]]; then
  ZIG_FLAGS+=(-Doptimize="$OPTIMIZE")
fi
zig build mkfs user image initcode kernel "${ZIG_FLAGS[@]}"

ARGS=(-machine virt -kernel zig-out/kernel/kernel -m 128M -cpu rv64 -nographic -serial mon:stdio
      -global virtio-mmio.force-legacy=false
      -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22,hostfwd=tcp:127.0.0.1:${FWD_PORT}-:2224"
      -device virtio-net-device,netdev=n0,bus=virtio-mmio-bus.1)

if [[ "$PLATFORM" == "qemu" ]]; then
  ARGS+=(-bios none -smp 3
         -drive file=fs.img,if=none,format=raw,id=x0
         -device virtio-blk-device,drive=x0,bus=virtio-mmio-bus.0)
else
  ARGS+=(-bios "$OPENSBI" -smp 1)
  if [[ "$PLATFORM" == "qemu-sbi" ]]; then
    ARGS+=(-drive file=fs.img,if=none,format=raw,id=x0
           -device virtio-blk-device,drive=x0,bus=virtio-mmio-bus.0)
  fi
fi

TMPDIR_TEST="$(mktemp -d /tmp/vela-qemu.XXXXXX)"
LOG="$TMPDIR_TEST/qemu.log"
ASKPASS="$TMPDIR_TEST/askpass.sh"
ASKPASS_WRONG="$TMPDIR_TEST/askpass-wrong.sh"
cleanup() {
  local rc=$?
  if [[ $rc -ne 0 && -n "${LOG:-}" && -f "$LOG" ]]; then cp "$LOG" /tmp/vela-test-fail.log 2>/dev/null || true; fi
  for p in "${LFWD_PID:-}" "${RFWD_PID:-}" "${ECHO_PID:-}" "${CONC_PID:-}"; do
    if [[ -n "$p" ]]; then kill "$p" 2>/dev/null || true; fi
  done
  if [[ -n "${QPID:-}" ]]; then kill "$QPID" 2>/dev/null || true; wait "$QPID" 2>/dev/null || true; fi
  rm -rf "$TMPDIR_TEST"
}
trap cleanup EXIT
printf '#!/bin/sh\necho milkv\n' > "$ASKPASS"
printf '#!/bin/sh\necho wrongpass\n' > "$ASKPASS_WRONG"
chmod +x "$ASKPASS" "$ASKPASS_WRONG"

"$QEMU" "${ARGS[@]}" < /dev/null > "$LOG" 2>&1 &
QPID=$!

echo "== waiting for sshd =="
ok=0
for _ in $(seq 1 150); do
  if grep -aq 'sshd: listening on port 22' "$LOG"; then ok=1; break; fi
  if ! kill -0 "$QPID" 2>/dev/null; then break; fi
  sleep 0.1
done
if [[ "$ok" != 1 ]]; then
  echo "sshd did not start; QEMU log:" >&2
  tail -40 "$LOG" >&2
  exit 1
fi

COMMON_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null
  -o PreferredAuthentications=password -o PubkeyAuthentication=no -o LogLevel=ERROR
  -o ConnectTimeout=5)
SSH_OPTS=(-p "$SSH_PORT" "${COMMON_OPTS[@]}")
SCP_OPTS=(-P "$SSH_PORT" "${COMMON_OPTS[@]}")

run_ssh() {
  DISPLAY=:0 SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force \
    setsid -w timeout 30 ssh "${SSH_OPTS[@]}" "$@"
}

run_askpass() {
  DISPLAY=:0 SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force "$@"
}

echo "== test 1: exec request =="
out="$(run_ssh root@127.0.0.1 'echo SSH_EXEC_OK; ls | grep sshd')"
echo "$out" | grep -q 'SSH_EXEC_OK'
echo "$out" | grep -q 'sshd'
echo "   exec OK"

# QEMU's slirp hostfwd needs a moment to recycle its guest-side TCP port after
# a forwarded connection closes; real USB-NIC clients do not go through slirp.
sleep 1.0
echo "== test 2: interactive pty request + exit builtin =="
out="$(printf 'echo PTY_LINE_OK\nls | grep sshd\nexit\n' | run_ssh -tt root@127.0.0.1)"
echo "$out" | grep -q 'PTY_LINE_OK'
echo "$out" | grep -q 'sshd'
# Shell output lines must end in CRLF in pty mode so terminals return to the
# left margin instead of staircasing.  The echoed input line is "ls | grep
# sshd", so the padded `ls` row with inode/size ending in CR proves command
# output (not just input echo) was translated.
printf '%s' "$out" | grep -q $'sshd  *2 [0-9][0-9]* [0-9][0-9]*\r$'
echo "   pty OK"

sleep 1.0
echo "== test 3: sequential second connection =="
out="$(run_ssh root@127.0.0.1 'echo SECOND_CONN_OK')"
echo "$out" | grep -q 'SECOND_CONN_OK'
echo "   second connection OK"

sleep 1.0
sleep 1.0
echo "== test 3b: concurrent sessions (prefork sshd workers) =="
DISPLAY=:0 SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force \
  setsid -w timeout 20 ssh "${SSH_OPTS[@]}" root@127.0.0.1 'echo CONC1_STARTED; sleep 3' >"$TMPDIR_TEST/conc1.out" 2>&1 &
CONC_PID=$!
for _ in $(seq 1 50); do grep -q 'CONC1_STARTED' "$TMPDIR_TEST/conc1.out" 2>/dev/null && break; sleep 0.1; done
grep -q 'CONC1_STARTED' "$TMPDIR_TEST/conc1.out"
out="$(run_ssh root@127.0.0.1 'echo CONCURRENT_SECOND_OK')"
echo "$out" | grep -q 'CONCURRENT_SECOND_OK'
out="$(run_ssh root@127.0.0.1 'echo CONCURRENT_THIRD_OK')"
echo "$out" | grep -q 'CONCURRENT_THIRD_OK'
wait "$CONC_PID" || true
CONC_PID=""
echo "   concurrent sessions OK"

sleep 1.0
echo "== test 4: common commands =="
out="$(run_ssh root@127.0.0.1 'echo INFO_START; ps; free; df; uname -a; uptime; top -n 1; echo INFO_DONE')"
echo "$out" | grep -q 'INFO_START'
echo "$out" | grep -q 'INFO_DONE'
echo "$out" | grep -q 'PID  PPID STATE'
echo "$out" | grep -q 'Mem:'
echo "$out" | grep -q '1K-blocks'
echo "$out" | grep -q 'riscv64'
echo "$out" | grep -q 'vela top'
echo "   ps/free/df/uname/uptime/top OK"

sleep 1.0
echo "== test 5: shell builtins and cwd tracking =="
out="$(printf 'pwd\nmkdir d\ncd d\npwd\ncd -\npwd\nhistory\nexit\n' | run_ssh -tt root@127.0.0.1)"
echo "$out" | grep -q 'root@vela:/d#'
echo "$out" | grep -q '/d'
echo "$out" | grep -q 'history'
echo "   pwd/cd/history/prompt OK"

sleep 1.0
echo "== test 6: wrong password rejected =="
if out="$(DISPLAY=:0 SSH_ASKPASS="$ASKPASS_WRONG" SSH_ASKPASS_REQUIRE=force \
    setsid -w timeout 20 ssh "${SSH_OPTS[@]}" -o NumberOfPasswordPrompts=10 \
    root@127.0.0.1 'echo SHOULD_NOT_RUN' 2>&1)"; then
  echo "ERROR: wrong password was accepted" >&2
  exit 1
fi
if echo "$out" | grep -q 'SHOULD_NOT_RUN'; then
  echo "ERROR: command ran despite wrong password" >&2
  exit 1
fi
echo "   wrong password rejected OK"

sleep 1.0
echo "== test 7: server still accepts valid login =="
out="$(run_ssh root@127.0.0.1 'echo AFTER_WRONG_OK')"
echo "$out" | grep -q 'AFTER_WRONG_OK'
echo "   reconnect after failed auth OK"

# QEMU's slirp hostfwd needs a moment to recycle its guest-side TCP port after
# a forwarded connection closes; real USB-NIC clients do not go through slirp.
sleep 1.0
echo "== test 8: shell syntax, variables, redirections, /dev/null =="
remote='export FOO="a b"; echo "Q=$FOO"; echo $FOO; false; echo S=$?; A=7; echo A=$A; echo one > /testf; echo two >> /testf; cat /testf; echo NS > /dev/null; cat < /dev/null; rm /testf; false || echo OR_OK; true && echo AND_OK; (exit 4); echo SUB=$?'
out="$(run_ssh root@127.0.0.1 "$remote")"
echo "$out" | grep -q '^Q=a b$'
echo "$out" | grep -q '^S=1$'
echo "$out" | grep -q '^A=7$'
echo "$out" | grep -q '^one$'
echo "$out" | grep -q '^two$'
echo "$out" | grep -q '^OR_OK$'
echo "$out" | grep -q '^AND_OK$'
echo "$out" | grep -q '^SUB=4$'
echo "   shell syntax/builtins OK"

sleep 1.0
echo "== test 9: interactive line editing, completion, alias, exit status =="
out="$(printf 'alias greet="echo ALIAS_OK"\ngreet\necho LFT ac\033[Db\necho abX\177c\nech\tTAB_OK\nexit 6\n' | run_ssh -tt root@127.0.0.1 || true)"
printf '%s' "$out" | grep -q 'ALIAS_OK'
printf '%s' "$out" | grep -q 'LFT abc'
printf '%s' "$out" | grep -q 'abc'
printf '%s' "$out" | grep -q 'TAB_OK'
sleep 1.0
set +e
run_ssh root@127.0.0.1 'exit 7' >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" == 7 ]]
echo "   line editing/alias/exit code OK"

sleep 1.0
echo "== test 10: SFTP subsystem (scp default + sftp batch) =="
python3 -c 'import sys; sys.stdout.buffer.write(bytes((i*37+11)&255 for i in range(100000)))' > "$TMPDIR_TEST/upload.bin"
rm -f "$TMPDIR_TEST/download.bin" "$TMPDIR_TEST/sftp-down.bin"
# Modern OpenSSH scp defaults to the SFTP subsystem.
run_askpass setsid -w timeout 30 scp "${SCP_OPTS[@]}" "$TMPDIR_TEST/upload.bin" root@127.0.0.1:/scp-sftp.bin >/dev/null
sleep 1.0
(cd "$TMPDIR_TEST" && run_askpass setsid -w timeout 30 scp "${SCP_OPTS[@]}" root@127.0.0.1:/scp-sftp.bin download.bin >/dev/null)
cmp "$TMPDIR_TEST/upload.bin" "$TMPDIR_TEST/download.bin"

cat > "$TMPDIR_TEST/sftp.script" <<'EOF'
pwd
mkdir sftpd
cd sftpd
put upload.bin sftp-up.bin
ls -l
get sftp-up.bin sftp-down.bin
rename sftp-up.bin sftp-renamed.bin
ls
rm sftp-renamed.bin
cd ..
rmdir sftpd
quit
EOF
sleep 1.0
(cd "$TMPDIR_TEST" && run_askpass setsid -w timeout 30 sftp -P "$SSH_PORT" "${COMMON_OPTS[@]}" root@127.0.0.1 < sftp.script > sftp.out)
grep -q 'sftp-up.bin' "$TMPDIR_TEST/sftp.out"
grep -q 'sftp-renamed.bin' "$TMPDIR_TEST/sftp.out"
cmp "$TMPDIR_TEST/upload.bin" "$TMPDIR_TEST/sftp-down.bin"
echo "   SFTP scp + sftp batch OK"

sleep 1.0
echo "== test 11: legacy SCP (-O), file and recursive directory =="
rm -f "$TMPDIR_TEST/legacy-down.bin"
run_askpass setsid -w timeout 30 scp -O "${SCP_OPTS[@]}" "$TMPDIR_TEST/upload.bin" root@127.0.0.1:/scp-legacy.bin >/dev/null
sleep 1.0
(cd "$TMPDIR_TEST" && run_askpass setsid -w timeout 30 scp -O "${SCP_OPTS[@]}" root@127.0.0.1:/scp-legacy.bin legacy-down.bin >/dev/null)
cmp "$TMPDIR_TEST/upload.bin" "$TMPDIR_TEST/legacy-down.bin"
rm -rf "$TMPDIR_TEST/scp-src" "$TMPDIR_TEST/scp-dst"
mkdir -p "$TMPDIR_TEST/scp-src/sub"
printf 'alpha\n' > "$TMPDIR_TEST/scp-src/a.txt"
printf 'beta\n' > "$TMPDIR_TEST/scp-src/sub/b.txt"
run_askpass setsid -w timeout 30 scp -O -r "${SCP_OPTS[@]}" "$TMPDIR_TEST/scp-src" root@127.0.0.1:/scp-tree >/dev/null
sleep 1.0
(cd "$TMPDIR_TEST" && run_askpass setsid -w timeout 30 scp -O -r "${SCP_OPTS[@]}" root@127.0.0.1:/scp-tree scp-dst >/dev/null)
cmp "$TMPDIR_TEST/scp-src/a.txt" "$TMPDIR_TEST/scp-dst/a.txt"
cmp "$TMPDIR_TEST/scp-src/sub/b.txt" "$TMPDIR_TEST/scp-dst/sub/b.txt"
echo "   legacy SCP file + recursion OK"

sleep 1.0
echo "== test 12: SSH rekey (client RekeyLimit and >1 MiB server rekey) =="
run_ssh -o RekeyLimit=16K root@127.0.0.1 'cat usertests' > "$TMPDIR_TEST/usertests.remote"
cmp "$TMPDIR_TEST/usertests.remote" zig-out/user/_usertests
sleep 1.0
run_ssh root@127.0.0.1 'cat sshd sshd sshd sshd sshd sshd sshd sshd' > "$TMPDIR_TEST/sshd8.remote"
cat zig-out/user/_sshd zig-out/user/_sshd zig-out/user/_sshd zig-out/user/_sshd \
    zig-out/user/_sshd zig-out/user/_sshd zig-out/user/_sshd zig-out/user/_sshd > "$TMPDIR_TEST/sshd8.expected"
cmp "$TMPDIR_TEST/sshd8.remote" "$TMPDIR_TEST/sshd8.expected"
grep -aq 'rekey complete' "$LOG"
echo "   rekey OK"

sleep 1.0
echo "== test 13: port forwarding (ssh -L and ssh -R) =="
cat > "$TMPDIR_TEST/echo_server.py" <<'EOF'
import socket, threading, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', 0))
s.listen(16)
open(sys.argv[1], 'w').write(str(s.getsockname()[1]))
def handle(c):
    try:
        while True:
            d = c.recv(4096)
            if not d:
                break
            c.sendall(b'ECHO:' + d)
    finally:
        c.close()
while True:
    c, _ = s.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
EOF
python3 "$TMPDIR_TEST/echo_server.py" "$TMPDIR_TEST/echo.port" >/dev/null 2>&1 &
ECHO_PID=$!
for _ in $(seq 1 50); do [[ -s "$TMPDIR_TEST/echo.port" ]] && break; sleep 0.1; done
ECHO_PORT="$(cat "$TMPDIR_TEST/echo.port")"
[[ -n "$ECHO_PORT" ]]
# Local forwarding: ssh -L host:FWD_LOCAL -> guest -> 10.0.2.2:ECHO_PORT.
# Invoke setsid directly (not through a shell function) so $! is the new
# session/timeout process and `kill $PID` actually terminates the ssh client;
# killing only a wrapper subshell would leave ssh -L holding sshd's single
# session during the following -R test.
DISPLAY=:0 SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force \
  setsid -w timeout 25 ssh "${SSH_OPTS[@]}" -N -L "127.0.0.1:${FWD_LOCAL}:10.0.2.2:${ECHO_PORT}" root@127.0.0.1 >"$TMPDIR_TEST/fwdL.log" 2>&1 &
LFWD_PID=$!
python3 - "$FWD_LOCAL" <<'EOF'
import socket, sys, time
port = int(sys.argv[1])
end = time.time() + 8
last = None
while time.time() < end:
    try:
        s = socket.create_connection(('127.0.0.1', port), timeout=1)
        s.sendall(b'local-ping')
        data = b''
        while len(data) < len(b'ECHO:local-ping'):
            d = s.recv(100)
            if not d:
                break
            data += d
        s.close()
        if data == b'ECHO:local-ping':
            raise SystemExit(0)
        last = data
    except OSError as e:
        last = e
    time.sleep(0.15)
raise SystemExit(f'local forward failed: {last}')
EOF
kill "$LFWD_PID" 2>/dev/null || true
wait "$LFWD_PID" 2>/dev/null || true
LFWD_PID=""
sleep 1.0
# Remote forwarding: guest listener 2224 -> ssh client -> host 127.0.0.1:ECHO_PORT,
# reached from the host through the extra QEMU hostfwd to guest port 2224.
DISPLAY=:0 SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force \
  setsid -w timeout 25 ssh "${SSH_OPTS[@]}" -N -R "127.0.0.1:2224:127.0.0.1:${ECHO_PORT}" root@127.0.0.1 >"$TMPDIR_TEST/fwdR.log" 2>&1 &
RFWD_PID=$!
python3 - "$FWD_PORT" <<'EOF'
import socket, sys, time
port = int(sys.argv[1])
end = time.time() + 10
last = None
while time.time() < end:
    try:
        s = socket.create_connection(('127.0.0.1', port), timeout=1)
        s.sendall(b'remote-ping')
        data = b''
        while len(data) < len(b'ECHO:remote-ping'):
            d = s.recv(100)
            if not d:
                break
            data += d
        s.close()
        if data == b'ECHO:remote-ping':
            raise SystemExit(0)
        last = data
    except OSError as e:
        last = e
    time.sleep(0.15)
raise SystemExit(f'remote forward failed: {last}')
EOF
kill "$RFWD_PID" 2>/dev/null || true
wait "$RFWD_PID" 2>/dev/null || true
RFWD_PID=""
kill "$ECHO_PID" 2>/dev/null || true
wait "$ECHO_PID" 2>/dev/null || true
ECHO_PID=""
echo "   ssh -L and ssh -R OK"

sleep 1.0
echo "== test 14: bundled vela-top / vela-ed =="
out="$(run_ssh root@127.0.0.1 'ls | grep vela-top; ls | grep vela-ed; vela-top --version; vela-top --once --no-color')"
echo "$out" | grep -q 'vela-top'
echo "$out" | grep -q 'vela-ed'
echo "$out" | grep -q 'vela-top 0.1.0'
echo "$out" | grep -q '◈ vela-top'
echo "$out" | grep -q 'memory'
echo "$out" | grep -q 'processes'
sleep 1.0
out="$(run_ssh root@127.0.0.1 'rm -f edtest.txt; vela-ed --version; vela-ed --help')"
echo "$out" | grep -q 'vela-ed 0.1.0'
echo "$out" | grep -q 'Usage: vela-ed'
sleep 1.0
( sleep 1; printf 'iVELA_ED_OK\033:wq\r' ) | run_ssh -tt root@127.0.0.1 'vela-ed edtest.txt' > "$TMPDIR_TEST/ved.out" 2>&1 || true
sleep 1.0
out="$(run_ssh root@127.0.0.1 'cat edtest.txt')"
echo "$out" | grep -q 'VELA_ED_OK'
sleep 1.0
( sleep 1; printf 'q' ) | run_ssh -tt root@127.0.0.1 'vela-top --delay 200' > "$TMPDIR_TEST/vtop.out" 2>&1 || true
grep -aq 'vela-top' "$TMPDIR_TEST/vtop.out"
echo "   vela-top and vela-ed OK"

sleep 1.0
echo "== test 15: bundled VelaLang compiler velac =="
out="$(run_ssh root@127.0.0.1 'velac --version; velac hello.vl -o hello; ./hello; velac fib.vl -o fib; ./fib 10; velac langtest.vl -o langtest; ./langtest')"
echo "$out" | grep -q 'velac 0.1.0'
echo "$out" | grep -q 'Hello from VelaLang on Vela OS!'
echo "$out" | grep -q 'fib(10) = 55'
echo "$out" | grep -q 'LANGTEST PASS'
sleep 1.0
out="$(run_ssh root@127.0.0.1 'velac copy.vl -o copy; ./copy README VCOPY; wc VCOPY; rm VCOPY')"
echo "$out" | grep -q 'copied 2292 bytes'
echo "   velac compile/run OK"

echo "ALL QEMU/SSH TESTS PASSED (platform=$PLATFORM)"
