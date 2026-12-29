#!/usr/bin/env bash
set -euo pipefail

PAYLOAD_DIR="${SOUPOS_PAYLOAD_DIR:-/usr/lib/soupos-install}"
DISK=""
ROOT_DEV=""
EFI_DEV=""
HOSTNAME_NAME="soupos"
FORMAT_ROOT=0
FORMAT_EFI=0
ASSUME_YES=0
RUN_CHECKS=1
COPY_WIFI=1

die() { printf 'soupos-install: error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage:
  soupos-install --disk DEV [options]
  soupos-install --root-dev DEV --efi-dev DEV --format-root [options]

Modes:
  --disk DEV          Wipe the whole disk and create a fresh GPT: 256 MiB FAT32 EFI
                      System Partition + ext4 root using the rest of the disk.
  --root-dev DEV      Use an existing partition for root.
  --efi-dev DEV       Existing EFI System Partition (FAT32) to use.

Options:
  --format-root       Permit mkfs.ext4 on --root-dev (required with --root-dev).
  --format-efi        Reformat an existing --efi-dev as FAT32 (default: keep existing
                      files on the ESP and only update EFI/BOOT + EFI/SoupOS + EFI/ubuntu).
  --hostname NAME     Target hostname (default: soupos).
  --payload-dir DIR   Installer payload directory (default: /usr/lib/soupos-install,
                      override with SOUPOS_PAYLOAD_DIR).
  --yes               Do not prompt for the final YES confirmation.
  --no-check          Skip chroot pkg db check and pkg check (not recommended).
  --copy-wifi         Copy live NetworkManager profiles to target (default).
  --no-copy-wifi      Do not copy live NetworkManager profiles to target.
  -h, --help          Show this help.

Notes:
  - Root password is locked ('*') and tty1 boots directly into a root shell via
    /etc/inittab (test-machine console autologin, inherited from the reference system).
    Run 'passwd' after installing to set a real root password.
  - sshd starts automatically on boot. The reference system's root
    ~/.ssh/authorized_keys is included so key-based root SSH works out of the box.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --disk) DISK="${2:?--disk requires a device}"; shift 2 ;;
        --root-dev) ROOT_DEV="${2:?--root-dev requires a device}"; shift 2 ;;
        --efi-dev) EFI_DEV="${2:?--efi-dev requires a device}"; shift 2 ;;
        --format-root) FORMAT_ROOT=1; shift ;;
        --format-efi) FORMAT_EFI=1; shift ;;
        --hostname) HOSTNAME_NAME="${2:?--hostname requires a name}"; shift 2 ;;
        --payload-dir) PAYLOAD_DIR="${2:?--payload-dir requires a directory}"; shift 2 ;;
        --yes) ASSUME_YES=1; shift ;;
        --no-check) RUN_CHECKS=0; shift ;;
        --copy-wifi) COPY_WIFI=1; shift ;;
        --no-copy-wifi) COPY_WIFI=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1 (use --help)" ;;
    esac
done

[ "$(id -u)" = "0" ] || die "must run as root"

if [ -n "$DISK" ]; then
    [ -z "$ROOT_DEV" ] || die "use either --disk or --root-dev/--efi-dev, not both"
else
    [ -n "$ROOT_DEV" ] && [ -n "$EFI_DEV" ] || die "provide --disk DEV, or both --root-dev and --efi-dev"
    [ "$FORMAT_ROOT" -eq 1 ] || die "existing --root-dev requires --format-root"
fi

for cmd in tar xz mkfs.ext4 parted blkid partprobe lsblk findmnt readlink chroot mount umount sha256sum; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command missing on host: $cmd"
done

PAYLOAD_DIR=$(cd "$PAYLOAD_DIR" 2>/dev/null && pwd) || die "payload directory not found: $PAYLOAD_DIR"
for f in rootfs.tar.xz rootfs.tar.xz.sha256 BOOTX64.EFI mkfs.fat; do
    [ -f "$PAYLOAD_DIR/$f" ] || die "missing payload file: $PAYLOAD_DIR/$f"
done
[ -x "$PAYLOAD_DIR/mkfs.fat" ] || chmod 0755 "$PAYLOAD_DIR/mkfs.fat"

(cd "$PAYLOAD_DIR" && sha256sum -c rootfs.tar.xz.sha256 >/dev/null) || \
    die "rootfs.tar.xz checksum verification failed"

for dev in "$DISK" "$ROOT_DEV" "$EFI_DEV"; do
    [ -z "$dev" ] && continue
    [ -b "$dev" ] || die "not a block device: $dev"
done

if [ -n "$DISK" ]; then
    DISK=$(readlink -f "$DISK")
    [ "$(lsblk -dno TYPE "$DISK")" = "disk" ] || die "--disk must be a whole disk, got: $DISK"
    case "$DISK" in
        *p[0-9]) die "--disk looks like a partition, expected a whole disk: $DISK" ;;
    esac
    DISK_BASE_NAME=$(basename "$DISK")
    case "$DISK_BASE_NAME" in
        nvme*|mmcblk*|loop*) EFI_DEV="${DISK}p1"; ROOT_DEV="${DISK}p2" ;;
        *) EFI_DEV="${DISK}1"; ROOT_DEV="${DISK}2" ;;
    esac
fi

# Never overwrite any partition belonging to a currently mounted filesystem (e.g. live USB root).
MOUNTED_MAJMIN=$(findmnt -rno MAJ:MIN | sort -u)
TARGET_MAJMIN=$(lsblk -rsno MAJ:MIN "$([ -n "$DISK" ] && printf '%s' "$DISK" || printf '%s' "$ROOT_DEV")" 2>/dev/null || true)
if [ -n "$EFI_DEV" ]; then
    TARGET_MAJMIN=$(printf '%s\n%s\n' "$TARGET_MAJMIN" "$(lsblk -rsno MAJ:MIN "$EFI_DEV" 2>/dev/null || true)")
fi
for mm in $TARGET_MAJMIN; do
    [ -n "$mm" ] || continue
    if printf '%s\n' "$MOUNTED_MAJMIN" | grep -qx -- "$mm"; then
        die "refusing to touch $mm because it (or a child of the target disk) is currently mounted"
    fi
done

if [ -z "$DISK" ]; then
    [ "$(lsblk -dno TYPE "$ROOT_DEV")" = "part" ] || die "--root-dev is not a partition: $ROOT_DEV"
    [ "$(lsblk -dno TYPE "$EFI_DEV")" = "part" ] || die "--efi-dev is not a partition: $EFI_DEV"
fi

cat <<EOF

SoupOS live installer plan
-------------------------
Target mode:       $([ -n "$DISK" ] && echo "WIPE WHOLE DISK $DISK (all data destroyed)" || echo "existing partitions")
Root device:       $ROOT_DEV  (will be formatted ext4, label 'soupos')
EFI device:        $EFI_DEV  ($([ -n "$DISK" ] || [ "$FORMAT_EFI" -eq 1 ] && echo "formatted FAT32" || echo "existing FAT32, EFI boot files updated"))
Hostname:          $HOSTNAME_NAME
Payload:           $PAYLOAD_DIR
Console login:     root shell autologin on tty1 (passwordless console), root password locked
SSH:               OpenRC sshd enabled; reference root authorized_keys included

EOF

if [ "$ASSUME_YES" -eq 0 ]; then
    printf 'Type YES in capital letters to proceed: '
    IFS= read -r CONFIRM || die "input closed before confirmation"
    [ "$CONFIRM" = "YES" ] || die "aborted by user"
fi

TARGET_DIR=""
declare -a MOUNTS=()

cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    if [ ${#MOUNTS[@]} -gt 0 ]; then
        local i
        for (( i=${#MOUNTS[@]}-1; i>=0; i-- )); do
            umount --recursive "${MOUNTS[$i]}" 2>/dev/null || true
        done
    fi
    if [ -n "$TARGET_DIR" ] && [ -d "$TARGET_DIR" ]; then
        rmdir "$TARGET_DIR" 2>/dev/null || true
    fi
    exit "$rc"
}
trap cleanup EXIT INT TERM

while read -r SWAPDEV _; do
    [ -n "$SWAPDEV" ] || continue
    if [ -n "$DISK" ] && [ "${SWAPDEV#"$DISK"}" != "$SWAPDEV" ]; then
        swapoff "$SWAPDEV" 2>/dev/null || die "failed to swapoff $SWAPDEV"
    fi
    if [ -n "$ROOT_DEV" ] && [ "${SWAPDEV#"$ROOT_DEV"}" != "$SWAPDEV" ]; then
        swapoff "$SWAPDEV" 2>/dev/null || die "failed to swapoff $SWAPDEV"
    fi
done < <(sed -n '2,$p' /proc/swaps)

if [ -n "$DISK" ]; then
    parted -s -- "$DISK" mklabel gpt || die "failed to create GPT on $DISK"
    parted -s -- "$DISK" unit MiB mkpart primary 1 257 || die "failed to create ESP partition"
    parted -s -- "$DISK" set 1 esp on || die "failed to set ESP flag"
    parted -s -- "$DISK" unit MiB mkpart primary 257 100% || die "failed to create root partition"
    partprobe "$DISK" || true
    command -v udevadm >/dev/null 2>&1 && udevadm settle || true
    for _ in $(seq 1 30); do
        [ -b "$ROOT_DEV" ] && [ -b "$EFI_DEV" ] && break
        sleep 0.5
    done
    [ -b "$ROOT_DEV" ] && [ -b "$EFI_DEV" ] || die "partition nodes $EFI_DEV / $ROOT_DEV did not appear"
    "$PAYLOAD_DIR/mkfs.fat" -F 32 -n SOUPOS-EFI "$EFI_DEV" >/dev/null || die "mkfs.fat failed on $EFI_DEV"
else
    if [ "$FORMAT_EFI" -eq 1 ]; then
        "$PAYLOAD_DIR/mkfs.fat" -F 32 -n SOUPOS-EFI "$EFI_DEV" >/dev/null || die "mkfs.fat failed on $EFI_DEV"
    fi
fi

mkfs.ext4 -F -q -L soupos "$ROOT_DEV" || die "mkfs.ext4 failed on $ROOT_DEV"

[ "$(blkid -s TYPE -o value "$ROOT_DEV")" = "ext4" ] || die "$ROOT_DEV is not ext4 after mkfs"
[ "$(blkid -s TYPE -o value "$EFI_DEV")" = "vfat" ] || die "$EFI_DEV is not vfat"

ROOT_UUID=$(blkid -s UUID -o value "$ROOT_DEV")
EFI_UUID=$(blkid -s UUID -o value "$EFI_DEV")
ROOT_PARTUUID=$(blkid -s PARTUUID -o value "$ROOT_DEV" 2>/dev/null || true)
[ -n "$ROOT_UUID" ] && [ -n "$EFI_UUID" ] || die "could not read filesystem UUIDs"
if [ -n "$ROOT_PARTUUID" ]; then
    ROOT_SPEC="PARTUUID=$ROOT_PARTUUID"
else
    ROOT_SPEC="$ROOT_DEV"
fi

TARGET_DIR=$(mktemp -d /tmp/soupos-target.XXXXXX)
mount "$ROOT_DEV" "$TARGET_DIR" || die "failed to mount $ROOT_DEV"
MOUNTS+=("$TARGET_DIR")

printf 'Extracting SoupOS root filesystem...\n'
tar --numeric-owner -xJf "$PAYLOAD_DIR/rootfs.tar.xz" -C "$TARGET_DIR" || die "rootfs extraction failed"

mkdir -p "$TARGET_DIR/boot/efi" "$TARGET_DIR/proc" "$TARGET_DIR/sys" "$TARGET_DIR/dev"
for m in "$TARGET_DIR/boot/efi" "$TARGET_DIR/proc" "$TARGET_DIR/sys" "$TARGET_DIR/dev"; do
    ! findmnt -rn -M "$m" >/dev/null || die "$m is unexpectedly already a mountpoint"
done
mount "$EFI_DEV" "$TARGET_DIR/boot/efi" || die "failed to mount EFI partition at $TARGET_DIR/boot/efi"
MOUNTS+=("$TARGET_DIR/boot/efi")

cat > "$TARGET_DIR/etc/fstab" <<EOF
UUID=$ROOT_UUID  /  ext4  rw,relatime  0  1
UUID=$EFI_UUID  /boot/efi  vfat  rw,relatime,umask=0077  0  2
EOF
printf '%s\n' "$HOSTNAME_NAME" > "$TARGET_DIR/etc/hostname"
cat > "$TARGET_DIR/etc/hosts" <<EOF
127.0.0.1 localhost $HOSTNAME_NAME
::1 localhost $HOSTNAME_NAME
EOF

mkdir -p "$TARGET_DIR/etc/NetworkManager/system-connections"
chmod 0700 "$TARGET_DIR/etc/NetworkManager/system-connections"
if [ "$COPY_WIFI" -eq 1 ] && [ -d /etc/NetworkManager/system-connections ]; then
    COPIED_NM=0
    for nc in /etc/NetworkManager/system-connections/*; do
        [ -f "$nc" ] || continue
        install -m 0600 -o 0 -g 0 "$nc" "$TARGET_DIR/etc/NetworkManager/system-connections/$(basename "$nc")"
        COPIED_NM=$((COPIED_NM + 1))
    done
    printf "Copied %d NetworkManager profile(s) from live session to target (0600 root:root).\n" "$COPIED_NM"
fi

NEW_MACHINE_ID=$(tr -d '-' < /proc/sys/kernel/random/uuid)
printf '%s\n' "$NEW_MACHINE_ID" > "$TARGET_DIR/etc/machine-id"
rm -f "$TARGET_DIR/var/lib/dbus/machine-id"

if [ -L "$TARGET_DIR/etc/resolv.conf" ]; then
    rm -f "$TARGET_DIR/etc/resolv.conf"
    printf 'nameserver 1.1.1.1\n' > "$TARGET_DIR/etc/resolv.conf"
fi

KERNEL_FILE=$(ls "$TARGET_DIR"/boot/vmlinuz-* 2>/dev/null | sed -n '1p')
[ -n "$KERNEL_FILE" ] || die "no /boot/vmlinuz-* kernel image in extracted rootfs"
KERNEL_REL="${KERNEL_FILE#"$TARGET_DIR"}"
[ -s "$KERNEL_FILE" ] || die "kernel image $KERNEL_FILE is empty or broken symlink"

ESP_DIR="$TARGET_DIR/boot/efi"
mkdir -p "$ESP_DIR/EFI/BOOT" "$ESP_DIR/EFI/SoupOS" "$ESP_DIR/EFI/ubuntu" "$TARGET_DIR/boot/grub"
for d in BOOT SoupOS ubuntu; do
    cp "$PAYLOAD_DIR/BOOTX64.EFI" "$ESP_DIR/EFI/$d/BOOTX64.EFI"
    cp "$PAYLOAD_DIR/BOOTX64.EFI" "$ESP_DIR/EFI/$d/grubx64.efi"
    cat > "$ESP_DIR/EFI/$d/grub.cfg" <<EOF
search.fs_uuid $ROOT_UUID root
set prefix=(\$root)'/boot/grub'
configfile \$prefix/grub.cfg
EOF
done

cat > "$TARGET_DIR/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=5

menuentry 'SoupOS' {
    search --no-floppy --fs-uuid --set=root $ROOT_UUID
    linux $KERNEL_REL root=$ROOT_SPEC rootfstype=ext4 rw rootwait console=tty0
}
EOF

mount --rbind /dev "$TARGET_DIR/dev"
MOUNTS+=("$TARGET_DIR/dev")
mount --make-rslave "$TARGET_DIR/dev"
mount -t proc proc "$TARGET_DIR/proc"
MOUNTS+=("$TARGET_DIR/proc")
mount --rbind /sys "$TARGET_DIR/sys"
MOUNTS+=("$TARGET_DIR/sys")
mount --make-rslave "$TARGET_DIR/sys"

CHROOT_ENV=(env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME=/root TERM="${TERM:-xterm}")

rm -f "$TARGET_DIR"/etc/ssh/ssh_host_*
if [ -x "$TARGET_DIR/usr/bin/ssh-keygen" ]; then
    "${CHROOT_ENV[@]}" chroot "$TARGET_DIR" /usr/bin/ssh-keygen -A || die "ssh-keygen -A failed in target"
fi

if [ "$RUN_CHECKS" -eq 1 ]; then
    printf 'Running target package database checks...\n'
    "${CHROOT_ENV[@]}" chroot "$TARGET_DIR" /usr/bin/pkg db check || die "target pkg db check failed"
    "${CHROOT_ENV[@]}" chroot "$TARGET_DIR" /usr/bin/pkg check || die "target pkg check failed"
fi

sync
for (( i=${#MOUNTS[@]}-1; i>=0; i-- )); do
    umount --recursive "${MOUNTS[$i]}" || die "failed to unmount ${MOUNTS[$i]}"
done
MOUNTS=()
rmdir "$TARGET_DIR"
TARGET_DIR=""
trap - EXIT INT TERM

cat <<EOF

SOUPOS_INSTALL_COMPLETE

Installed SoupOS to $ROOT_DEV (EFI on $EFI_DEV).
1. Power off or reboot (sudo reboot / reboot -f).
2. Remove the USB stick (or pick the internal NVMe disk in the firmware boot menu).
3. The installed system boots straight to a root shell on tty1.
   Run 'startxfce4' for the desktop and 'passwd' to set a root password.
EOF
