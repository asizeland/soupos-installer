#!/usr/bin/env bash
# End-to-end UEFI verification of a SoupOS live USB raw image in QEMU (no root required).
# 1. Boots the live image from a USB-storage device under OVMF.
# 2. SSHes into the live system and runs soupos-install onto a blank scratch virtio disk.
# 3. Shuts down, then boots ONLY the installed scratch disk via UEFI and verifies it.
set -euo pipefail

IMAGE=""
WORK_DIR="${TMPDIR:-/tmp}/soupos-qemu-verify"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519_soupos}"
QEMU_BIN="${QEMU_BIN:-qemu-system-x86_64}"
OVMF_CODE="${OVMF_CODE:-}"
OVMF_VARS="${OVMF_VARS:-}"
PORT_LIVE="${PORT_LIVE:-12022}"
PORT_TARGET="${PORT_TARGET:-12023}"
TARGET_HOSTNAME="soupos-installed"

die() { printf 'qemu-verify: error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: qemu-verify.sh --image soupos-live-x86_64.img [options]
  --image FILE        Uncompressed raw live USB image (GPT, FAT32 ESP + ext4 root).
  --work-dir DIR      Scratch directory (default: /tmp/soupos-qemu-verify).
  --ssh-key FILE      Private key matching root authorized_keys in image.
  --qemu FILE         qemu-system-x86_64 binary (or set QEMU_BIN).
  --ovmf-code FILE    OVMF code fd (or set OVMF_CODE).
  --ovmf-vars FILE    OVMF vars fd (or set OVMF_VARS).
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --image) IMAGE="${2:?}"; shift 2 ;;
        --work-dir) WORK_DIR="${2:?}"; shift 2 ;;
        --ssh-key) SSH_KEY="${2:?}"; shift 2 ;;
        --qemu) QEMU_BIN="${2:?}"; shift 2 ;;
        --ovmf-code) OVMF_CODE="${2:?}"; shift 2 ;;
        --ovmf-vars) OVMF_VARS="${2:?}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ -n "$IMAGE" ] && [ -f "$IMAGE" ] || die "--image must point to an existing raw .img"
[ -f "$SSH_KEY" ] || die "SSH key not found: $SSH_KEY"
command -v "$QEMU_BIN" >/dev/null 2>&1 || [ -x "$QEMU_BIN" ] || die "qemu binary not found: $QEMU_BIN"

QEMU_SHARE="$(cd "$(dirname "$QEMU_BIN")/../share/qemu" 2>/dev/null && pwd || true)"
if [ -z "$OVMF_CODE" ]; then
    OVMF_CODE="${QEMU_SHARE:+$QEMU_SHARE/edk2-x86_64-code.fd}"
fi
if [ -z "$OVMF_VARS" ]; then
    OVMF_VARS="${QEMU_SHARE:+$QEMU_SHARE/edk2-i386-vars.fd}"
fi
[ -f "$OVMF_CODE" ] || die "OVMF_CODE not found: $OVMF_CODE"
[ -f "$OVMF_VARS" ] || die "OVMF_VARS not found: $OVMF_VARS"

mkdir -p "$WORK_DIR"
QPID=""
cleanup() {
    if [ -n "$QPID" ] && kill -0 "$QPID" 2>/dev/null; then
        kill -TERM "$QPID" 2>/dev/null || true
        sleep 2
        kill -KILL "$QPID" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

ssh_run() {
    local port="$1"; shift
    ssh -p "$port" -i "$SSH_KEY" -o BatchMode=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=3 root@127.0.0.1 "$@"
}

wait_ssh() {
    local port="$1" label="$2"
    for _ in $(seq 1 60); do
        if ssh_run "$port" 'true' 2>/dev/null; then
            printf '[%s] SSH is up on port %s\n' "$label" "$port"
            return 0
        fi
        if [ -n "$QPID" ] && ! kill -0 "$QPID" 2>/dev/null; then
            die "[$label] QEMU exited before SSH came up; check $WORK_DIR logs"
        fi
        sleep 2
    done
    die "[$label] SSH did not come up on port $port within timeout"
}

poweroff_vm() {
    local port="$1" label="$2"
    ssh_run "$port" 'sync; (poweroff -f || halt -f -p)' >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
        if ! kill -0 "$QPID" 2>/dev/null; then
            wait "$QPID" 2>/dev/null || true
            QPID=""
            printf '[%s] VM powered off cleanly\n' "$label"
            return 0
        fi
        sleep 1
    done
    kill -KILL "$QPID" 2>/dev/null || true
    wait "$QPID" 2>/dev/null || true
    QPID=""
    printf '[%s] VM force-killed after poweroff timeout\n' "$label"
}

ACCEL=(-enable-kvm -cpu host)
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    ACCEL=(-cpu max)
    printf 'Warning: /dev/kvm unavailable, falling back to TCG (slower)\n'
fi

install -m 0644 "$OVMF_VARS" "$WORK_DIR/vars-live.fd"
rm -f "$WORK_DIR/target.raw" && truncate -s 32G "$WORK_DIR/target.raw"

printf '=== Booting live USB image under OVMF (USB-storage) ===\n'
"$QEMU_BIN" \
    "${ACCEL[@]}" -m 4096 -smp 4 -machine q35 \
    -L "$QEMU_SHARE" \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file="$WORK_DIR/vars-live.fd" \
    -device qemu-xhci,id=xhci \
    -drive file="$IMAGE",if=none,id=live,format=raw,cache=writeback \
    -device usb-storage,drive=live,bootindex=1 \
    -drive file="$WORK_DIR/target.raw",if=virtio,format=raw,cache=writeback \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:${PORT_LIVE}-:22 \
    -device e1000e,netdev=net0 \
    -display none -vga std -serial "file:$WORK_DIR/live-serial.log" \
    -monitor "unix:$WORK_DIR/live-mon.sock,server,nowait" \
    -pidfile "$WORK_DIR/live.pid" &
QPID=$!
sleep 2
[ -n "$QPID" ] && kill -0 "$QPID" 2>/dev/null || die "QEMU failed to start for live VM"

wait_ssh "$PORT_LIVE" "live"

ssh_run "$PORT_LIVE" '
set -e
echo "hostname: $(cat /etc/hostname)"
echo "root mount: $(findmnt -no SOURCE /)"
test "$(cat /etc/hostname)" = "soupos-live"
test -e /usr/lib/dri/crocus_dri.so
pkg db check
pkg check
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS
'

printf '=== Running soupos-install inside live VM onto /dev/vda ===\n'
ssh_run "$PORT_LIVE" 'printf "YES\n" | /usr/sbin/soupos-install --disk /dev/vda --hostname soupos-installed' \
    2>&1 | tee "$WORK_DIR/install.log"

grep -q "SOUPOS_INSTALL_COMPLETE" "$WORK_DIR/install.log" || die "installer completion marker missing"
poweroff_vm "$PORT_LIVE" "live"

install -m 0644 "$OVMF_VARS" "$WORK_DIR/vars-target.fd"
printf '=== Booting installed target disk alone under OVMF ===\n'
"$QEMU_BIN" \
    "${ACCEL[@]}" -m 4096 -smp 4 -machine q35 \
    -L "$QEMU_SHARE" \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file="$WORK_DIR/vars-target.fd" \
    -drive file="$WORK_DIR/target.raw",if=none,id=target,format=raw \
    -device virtio-blk-pci,drive=target,bootindex=1 \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:${PORT_TARGET}-:22 \
    -device e1000e,netdev=net0 \
    -display none -vga std -serial "file:$WORK_DIR/target-serial.log" \
    -monitor "unix:$WORK_DIR/target-mon.sock,server,nowait" \
    -pidfile "$WORK_DIR/target.pid" &
QPID=$!
sleep 2
kill -0 "$QPID" 2>/dev/null || die "QEMU failed to start for target VM"

wait_ssh "$PORT_TARGET" "target"
ssh_run "$PORT_TARGET" "
set -e
echo \"target hostname: \$(cat /etc/hostname)\"
test \"\$(cat /etc/hostname)\" = \"$TARGET_HOSTNAME\"
echo \"target root mount: \$(findmnt -no SOURCE /)\"
findmnt -no SOURCE / | grep -q '^/dev/vd'
ROOT_UUID=\$(findmnt -no UUID /)
grep \"UUID=\$ROOT_UUID\" /etc/fstab
test ! -L /boot/vmlinuz-*
command -v firefox >/dev/null
command -v startxfce4 >/dev/null
pkg db check
pkg check
echo TARGET_CHECKS_OK
" 2>&1 | tee "$WORK_DIR/target-checks.log"

grep -q "TARGET_CHECKS_OK" "$WORK_DIR/target-checks.log" || die "target checks failed"
poweroff_vm "$PORT_TARGET" "target"
trap - EXIT INT TERM

printf '\nQEMU_VERIFY_OK: live USB booted, installer succeeded, installed target booted cleanly.\n'
