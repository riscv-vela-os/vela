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
#   OPTIMIZE   Zig optimize mode (e.g. ReleaseSafe); default: Zig's default (Debug)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PLATFORM="${PLATFORM:-qemu}"
QEMU="${QEMU:-qemu-system-riscv64}"
OPENSBI="${OPENSBI:-/usr/lib/riscv64-linux-gnu/opensbi/generic/fw_dynamic.bin}"
SSH_PORT="${SSH_PORT:-2222}"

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
      -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22"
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

LOG="$(mktemp /tmp/vela-qemu.XXXXXX.log)"
ASKPASS="$(mktemp /tmp/vela-askpass.XXXXXX.sh)"
ASKPASS_WRONG="$(mktemp /tmp/vela-askpass-wrong.XXXXXX.sh)"
cleanup() {
  [[ -n "${QPID:-}" ]] && kill "$QPID" 2>/dev/null || true
  [[ -n "${QPID:-}" ]] && wait "$QPID" 2>/dev/null || true
  rm -f "$ASKPASS" "$ASKPASS_WRONG"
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

SSH_OPTS=(-p "$SSH_PORT"
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null
  -o PreferredAuthentications=password -o PubkeyAuthentication=no -o LogLevel=ERROR
  -o ConnectTimeout=5)

run_ssh() {
  DISPLAY=:0 SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force \
    setsid -w timeout 25 ssh "${SSH_OPTS[@]}" "$@"
}

echo "== test 1: exec request =="
out="$(run_ssh root@127.0.0.1 'echo SSH_EXEC_OK; ls | grep sshd')"
echo "$out" | grep -q 'SSH_EXEC_OK'
echo "$out" | grep -q 'sshd'
echo "   exec OK"

# QEMU's slirp hostfwd needs a moment to recycle its guest-side TCP port after
# a forwarded connection closes; real USB-NIC clients do not go through slirp.
sleep 0.5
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

sleep 0.5
echo "== test 3: sequential second connection =="
out="$(run_ssh root@127.0.0.1 'echo SECOND_CONN_OK')"
echo "$out" | grep -q 'SECOND_CONN_OK'
echo "   second connection OK"

sleep 0.5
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

sleep 0.5
echo "== test 5: shell builtins and cwd tracking =="
out="$(printf 'pwd\nmkdir d\ncd d\npwd\ncd -\npwd\nhistory\nexit\n' | run_ssh -tt root@127.0.0.1)"
echo "$out" | grep -q 'root@vela:/d#'
echo "$out" | grep -q '/d'
echo "$out" | grep -q 'history'
echo "   pwd/cd/history/prompt OK"

sleep 0.5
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

sleep 0.5
echo "== test 7: server still accepts valid login =="
out="$(run_ssh root@127.0.0.1 'echo AFTER_WRONG_OK')"
echo "$out" | grep -q 'AFTER_WRONG_OK'
echo "   reconnect after failed auth OK"

echo "ALL QEMU/SSH TESTS PASSED (platform=$PLATFORM)"
