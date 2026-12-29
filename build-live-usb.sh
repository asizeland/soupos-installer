#!/usr/bin/env bash
# Runs on a Linux host as root (developed to run on the SoupOS laptop over SSH).
# Builds a golden rootfs archive and a dd-able GPT USB live image.
set -euo pipefail

SRC_ROOT="/"
WORK_DIR="${SOUPOS_LIVE_WORK:-/root/soupos-live-build}"
OUT_IMG_NAME="${SOUPOS_LIVE_IMG_NAME:-soupos-live-x86_64.img}"
ASSETS_DIR=""
INSTALLER_SCRIPT=""
KEEP_WIFI=0

die() { printf 'build-live-usb: error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: build-live-usb.sh --assets-dir DIR --installer-script FILE [options]
  --assets-dir DIR         Directory containing BOOTX64.EFI and static mkfs.fat.
  --installer-script FILE  Path to soupos-live-install.sh to embed as /usr/sbin/soupos-install.
  --src-root DIR           Source root filesystem (default: /).
  --work-dir DIR           Build workspace (default: /root/soupos-live-build).
  --img-name NAME          Output image filename (default: soupos-live-x86_64.img).
  --keep-wifi-credentials  Keep host Wi-Fi connection profiles (default: scrub them).
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --assets-dir) ASSETS_DIR="${2:?}"; shift 2 ;;
        --installer-script) INSTALLER_SCRIPT="${2:?}"; shift 2 ;;
        --src-root) SRC_ROOT="${2:?}"; shift 2 ;;
        --work-dir) WORK_DIR="${2:?}"; shift 2 ;;
        --img-name) OUT_IMG_NAME="${2:?}"; shift 2 ;;
        --keep-wifi-credentials) KEEP_WIFI=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[ "$(id -u)" = "0" ] || die "run as root"
[ -n "$ASSETS_DIR" ] && [ -f "$ASSETS_DIR/BOOTX64.EFI" ] && [ -f "$ASSETS_DIR/mkfs.fat" ] || die "--assets-dir must contain BOOTX64.EFI and mkfs.fat"
[ -n "$INSTALLER_SCRIPT" ] && [ -f "$INSTALLER_SCRIPT" ] || die "--installer-script missing"

for cmd in tar xz mkfs.ext4 losetup parted partprobe blkid lsblk mount umount findmnt du truncate sha256sum chroot ssh-keygen; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing host command: $cmd"
done

if [ "$SRC_ROOT" = "/" ]; then
    ! pgrep -f "pkg (install|upgrade|rebuild)" >/dev/null 2>&1 || die "a pkg transaction appears to be running; wait for it to finish"
    printf 'Verifying source root package DB before snapshot...\n'
    pkg db check || die "source pkg db check failed; clean it before building golden image"
fi

OUT_DIR="$WORK_DIR/out"
STAGE="$WORK_DIR/stage"
MNT_ROOT="$WORK_DIR/mnt-root"
OUT_IMG="$OUT_DIR/$OUT_IMG_NAME"

mkdir -p "$OUT_DIR"
# Keep staging fresh on each build to avoid stale symlinks/files.
if [ -d "$STAGE" ] || [ -e "$STAGE" ]; then
    find "$STAGE" -mindepth 1 -delete
else
    mkdir -p "$STAGE"
fi
mkdir -p "$MNT_ROOT" "$WORK_DIR/payload"

LOOP=""
cleanup_build() {
    local rc=$?
    trap - EXIT INT TERM
    if findmnt -rn -M "$MNT_ROOT/boot/efi" >/dev/null 2>&1; then
        umount --recursive "$MNT_ROOT/boot/efi" || true
    fi
    if findmnt -rn -M "$MNT_ROOT" >/dev/null 2>&1; then
        umount "$MNT_ROOT" || true
    fi
    if [ -n "$LOOP" ]; then
        losetup -d "$LOOP" 2>/dev/null || true
    fi
    exit "$rc"
}
trap cleanup_build EXIT INT TERM

printf 'Copying root filesystem into staging tree (excluding build dirs, cache, runtime mounts)...\n'
tar --numeric-owner --one-file-system -C "$SRC_ROOT" \
    --exclude=./proc/* \
    --exclude=./sys/* \
    --exclude=./dev/* \
    --exclude=./run/* \
    --exclude=./tmp/* \
    --exclude=./var/tmp/* \
    --exclude=./var/lib/pkg/build/* \
    --exclude=./var/lib/pkg/cache/* \
    --exclude=./var/cache/pkg/* \
    --exclude=./swapfile \
    --exclude=./boot/efi/* \
    --exclude=./mnt/* \
    --exclude=./media/* \
    --exclude="./${WORK_DIR#/}" \
    --exclude=./root/soupos-live-build \
    -cf - . | tar --numeric-owner -C "$STAGE" -xf - || die "staging copy failed"
mkdir -p "$STAGE/var/cache/pkg/sources" "$STAGE/var/lib/pkg/cache"

rm -f "$STAGE"/etc/ssh/ssh_host_* "$STAGE/etc/machine-id" "$STAGE/var/lib/dbus/machine-id" \
      "$STAGE"/root/.bash_history "$STAGE"/tmp/* "$STAGE"/var/tmp/* 2>/dev/null || true

mkdir -p "$STAGE/etc/NetworkManager/system-connections"
chmod 0700 "$STAGE/etc/NetworkManager/system-connections"
if [ "$KEEP_WIFI" -eq 0 ]; then
    find "$STAGE/etc/NetworkManager/system-connections" -mindepth 1 -type f -delete
fi

# Materialize /boot kernel files as real regular files for unambiguous GRUB and host reads.
for k in "$STAGE"/boot/vmlinuz-* "$STAGE"/boot/config-*; do
    if [ -L "$k" ]; then
        target=$(readlink -f "$k")
        [ -f "$target" ] || die "broken kernel symlink: $k -> $target"
        cp --remove-destination "$target" "$k"
    fi
done

if ! grep -q '^l0:0:wait:' "$STAGE/etc/inittab" 2>/dev/null; then
    cat >> "$STAGE/etc/inittab" <<'EOF'
l0:0:wait:/sbin/openrc shutdown
lp:0:wait:/sbin/poweroff -f
l6:6:wait:/sbin/openrc shutdown
lr:6:wait:/sbin/reboot -f
EOF
fi

printf 'soupos\n' > "$STAGE/etc/hostname"
cat > "$STAGE/etc/hosts" <<'EOF'
127.0.0.1 localhost soupos
::1 localhost soupos
EOF
mkdir -p "$STAGE/root" "$STAGE/usr/sbin" "$STAGE/usr/lib/soupos-install" "$STAGE/root/Desktop"
printf '#!/bin/sh\nexec startxfce4\n' > "$STAGE/root/.xinitrc"
chmod 0755 "$STAGE/root/.xinitrc"

install -m 0755 "$INSTALLER_SCRIPT" "$STAGE/usr/sbin/soupos-install"
WIFI_HELPER="$(dirname "$INSTALLER_SCRIPT")/soupos-wifi-connect.sh"
if [ -f "$WIFI_HELPER" ]; then
    install -m 0755 "$WIFI_HELPER" "$STAGE/usr/sbin/soupos-wifi"
fi
install -m 0755 "$ASSETS_DIR/mkfs.fat" "$STAGE/usr/lib/soupos-install/mkfs.fat"
install -m 0644 "$ASSETS_DIR/BOOTX64.EFI" "$STAGE/usr/lib/soupos-install/BOOTX64.EFI"

cat > "$STAGE/root/Desktop/SoupOS-Installer.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Install SoupOS
Exec=xfce4-terminal --command="/usr/sbin/soupos-install"
Icon=system-installer
Terminal=false
Categories=System;
EOF
chmod 0755 "$STAGE/root/Desktop/SoupOS-Installer.desktop"

printf 'Creating compressed golden rootfs archive...\n'
rm -f "$WORK_DIR/payload/rootfs.tar.xz" "$WORK_DIR/payload/rootfs.tar.xz.sha256"
XZ_OPT='-T4 -2' tar --numeric-owner -C "$STAGE" -cJf "$WORK_DIR/payload/rootfs.tar.xz" .
(cd "$WORK_DIR/payload" && sha256sum rootfs.tar.xz > rootfs.tar.xz.sha256)

ROOT_SIZE=$(du -sb "$STAGE" | cut -f1)
PAYLOAD_SIZE=$(stat -c '%s' "$WORK_DIR/payload/rootfs.tar.xz")
ESP_MIB=257
SLACK_BYTES=$((4 * 1024 * 1024 * 1024))
ROOT_PART_BYTES=$((ROOT_SIZE + PAYLOAD_SIZE + SLACK_BYTES))
GIB=$((1024 * 1024 * 1024))
ROOT_PART_MIB=$(( (ROOT_PART_BYTES + GIB - 1) / GIB * 1024 ))
IMG_MIB=$(( ESP_MIB + ROOT_PART_MIB ))
printf 'Building raw GPT USB image of %d MiB...\n' "$IMG_MIB"

rm -f "$OUT_IMG"
truncate -s "${IMG_MIB}M" "$OUT_IMG"
LOOP=$(losetup --find --show --partscan "$OUT_IMG")
parted -s -- "$LOOP" mklabel gpt
parted -s -- "$LOOP" unit MiB mkpart primary fat32 1 257
parted -s -- "$LOOP" set 1 esp on
parted -s -- "$LOOP" unit MiB mkpart primary ext4 257 "$((IMG_MIB - 1))"
partprobe "$LOOP" || true
command -v udevadm >/dev/null 2>&1 && udevadm settle || true

EFI_PART="${LOOP}p1"
ROOT_PART="${LOOP}p2"
for _ in $(seq 1 30); do
    [ -b "$ROOT_PART" ] && [ -b "$EFI_PART" ] && break
    sleep 0.5
done
[ -b "$ROOT_PART" ] && [ -b "$EFI_PART" ] || die "loop partitions did not appear: $LOOP"

"$ASSETS_DIR/mkfs.fat" -F 32 -n SOUPOS-EFI "$EFI_PART" >/dev/null
mkfs.ext4 -F -q -L soupos-live "$ROOT_PART"

LIVE_ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
LIVE_EFI_UUID=$(blkid -s UUID -o value "$EFI_PART")
LIVE_ROOT_PARTUUID=$(blkid -s PARTUUID -o value "$ROOT_PART")

mount "$ROOT_PART" "$MNT_ROOT"
printf 'Copying staged rootfs into live USB root partition...\n'
cp -a "$STAGE"/. "$MNT_ROOT/"
mkdir -p "$MNT_ROOT/boot/efi"
mount "$EFI_PART" "$MNT_ROOT/boot/efi"

cat > "$MNT_ROOT/etc/fstab" <<EOF
UUID=$LIVE_ROOT_UUID  /  ext4  rw,relatime  0  1
UUID=$LIVE_EFI_UUID  /boot/efi  vfat  rw,relatime,umask=0077  0  2
EOF
printf 'soupos-live\n' > "$MNT_ROOT/etc/hostname"
cat > "$MNT_ROOT/etc/hosts" <<'EOF'
127.0.0.1 localhost soupos-live
::1 localhost soupos-live
EOF
NEW_ID=$(tr -d '-' < /proc/sys/kernel/random/uuid)
printf '%s\n' "$NEW_ID" > "$MNT_ROOT/etc/machine-id"
rm -f "$MNT_ROOT/var/lib/dbus/machine-id"

# Fresh SSH host keys for the live system so live sessions can accept SSH connections immediately.
mkdir -p "$MNT_ROOT/etc/ssh"
ssh-keygen -q -t ed25519 -N "" -f "$MNT_ROOT/etc/ssh/ssh_host_ed25519_key"
ssh-keygen -q -t rsa -b 3072 -N "" -f "$MNT_ROOT/etc/ssh/ssh_host_rsa_key"
ssh-keygen -q -t ecdsa -b 256 -N "" -f "$MNT_ROOT/etc/ssh/ssh_host_ecdsa_key"

# Live installer payload (rootfs archive itself is NOT inside the golden archive to avoid nesting).
install -m 0644 "$WORK_DIR/payload/rootfs.tar.xz" "$MNT_ROOT/usr/lib/soupos-install/rootfs.tar.xz"
install -m 0644 "$WORK_DIR/payload/rootfs.tar.xz.sha256" "$MNT_ROOT/usr/lib/soupos-install/rootfs.tar.xz.sha256"

cat > "$MNT_ROOT/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=5

menuentry 'SoupOS Live' {
    search --no-floppy --fs-uuid --set=root $LIVE_ROOT_UUID
    linux /boot/vmlinuz-$(ls "$MNT_ROOT"/boot/vmlinuz-* | sed -n '1p' | xargs basename | sed 's/^vmlinuz-//') root=PARTUUID=$LIVE_ROOT_PARTUUID rootfstype=ext4 rw rootwait console=tty0
}
EOF

ESP_DIR="$MNT_ROOT/boot/efi"
mkdir -p "$ESP_DIR/EFI/BOOT" "$ESP_DIR/EFI/SoupOS" "$ESP_DIR/EFI/ubuntu"
for d in BOOT SoupOS ubuntu; do
    cp "$ASSETS_DIR/BOOTX64.EFI" "$ESP_DIR/EFI/$d/BOOTX64.EFI"
    cp "$ASSETS_DIR/BOOTX64.EFI" "$ESP_DIR/EFI/$d/grubx64.efi"
    cat > "$ESP_DIR/EFI/$d/grub.cfg" <<EOF
search.fs_uuid $LIVE_ROOT_UUID root
set prefix=(\$root)'/boot/grub'
configfile \$prefix/grub.cfg
EOF
done

sync
umount "$MNT_ROOT/boot/efi"
umount "$MNT_ROOT"
losetup -d "$LOOP"
LOOP=""
trap - EXIT INT TERM

printf 'Compressing image with xz for transport...\n'
XZ_OPT='-T4 -1' xz -c "$OUT_IMG" > "$OUT_IMG.xz"
(cd "$OUT_DIR" && sha256sum "$OUT_IMG_NAME" > "$OUT_IMG_NAME.sha256" && sha256sum "$OUT_IMG_NAME.xz" > "$OUT_IMG_NAME.xz.sha256")

printf '\nLIVE_USB_IMAGE_READY\n%s\n' "$OUT_IMG"
ls -lh "$OUT_IMG" "$OUT_IMG.xz"
