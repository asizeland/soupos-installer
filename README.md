# SoupOS installer workspace

Installer scripts and live/installer image packaging for SoupOS live here,
separate from the `Yaki-Imo` package-manager repository. New installer and live
system image work belongs in this directory.

Related sibling directories under `Projects/`:

- `Yaki-Imo/` — `pkg` package manager Rust workspace. Its `live/` directory now
  only contains the NixOS **package-manager smoke-test appliance** ISO
  (`build.sh`/`run.sh`/`verify.sh`, command `yakimo-live`); that ISO is not a
  SoupOS installer.
- `ports/` — recipe tree (`pkg-meta.toml` recipes).
- `yakimo-stage3/` — stage3 rootfs build scripts.

## What is currently in this directory (moved baseline)

These five files were moved out of `Yaki-Imo/live/` (formerly tracked in git):

| File | Purpose |
|---|---|
| `yakimo-install.sh` | Target installer run inside the live environment: explicit `--root`/`--efi` device checks, optional `mkfs.ext4` on root only (never formats EFI automatically), stage3 tar extraction with sha256 verification, chroot `pkg db check`/Bubblewrap user-namespace test, kernel install, UUID `fstab` and `/etc/hostname`, `grub-install` + `grub.cfg`, mount cleanup. |
| `installer.nix` | NixOS `installation-cd-minimal` config producing the installer ISO with embedded stage3 archive and `yakimo-install`. |
| `build-installer.sh` | Builds the baseline installer ISO into `./out/yakimo-installer-0.1.0-x86_64.iso` (+ `.sha256`). |
| `run-installer.sh` | Boots the installer ISO (or `--installed` test disk) in UEFI QEMU. |
| `verify-installer.sh` | Automated `expect` QEMU install + installed-boot + `pkg` smoke test. |

**Limitations of this baseline**: its live environment is a pinned NixOS
appliance, not SoupOS, and its embedded stage3 archive is pinned to the old
`v0.1.0` release (`installer.nix` `stage3Name`/`stage3Sha256` and
`yakimo-install.sh` `STAGE3_NAME`). It also installs a kernel via network
`pkg install` inside chroot and leaves passwordless test consoles. `../soup-project/content/installation-media.md` now documents the current live USB
installer procedure, while `../soup-project/content/bootstrap-handoff.md` covers
the earlier bootstrap.

## Commands (run from this directory)

```sh
sh build-installer.sh      # builds baseline ISO into ./out/
sh run-installer.sh        # QEMU boot of live installer ISO
sh run-installer.sh --installed
sh verify-installer.sh     # automated QEMU end-to-end (legacy stage3 flow)
```

Overrides: `YAKIMO_STAGE3`, `YAKIMO_IMAGE_OUT`, `YAKIMO_INSTALLER_ISO`,
`YAKIMO_REPO` (defaults to sibling `../Yaki-Imo`, used for the flake `nixpkgs`
pin). Generated files stay under `./out/`, `./result-installer`, and `./.build/`.

## Live SoupOS USB image + offline installer (current path)

Files:

| File | Purpose |
|---|---|
| `soupos-live-install.sh` | Offline target installer embedded in the live image at `/usr/sbin/soupos-install`. Extracts a verified golden `rootfs.tar.xz` offline (no network, no package compilation during install), writes UUID-based `/etc/fstab`, hostname/hosts, fresh `/etc/machine-id`, regenerates SSH host keys, installs GRUB EFI (`BOOTX64.EFI` + `grub.cfg` loader chain, matching the Dell's proven no-initramfs UEFI boot), and runs `pkg db check` and `pkg check` inside chroot (both must pass). |
| `soupos-wifi-connect.sh` | Interactive Wi-Fi helper installed as `/usr/sbin/soupos-wifi` inside images (lists networks, prompts SSID and hidden passphrase via `nmcli`). |
| `build-live-usb.sh` | Runs as root on a clean SoupOS host (e.g. the reference laptop via SSH). Verifies `pkg db check` first, snapshots rootfs into staging (excludes `/proc`, `/sys`, `/dev`, `/run`, `/tmp`, `/var/lib/pkg/build`, `/var/lib/pkg/cache`, `/var/cache/pkg`, `/swapfile`), materializes `/boot/vmlinuz-*` as regular files, creates `rootfs.tar.xz` + sha256, and builds a `dd`-writable raw GPT image (FAT32 ESP + ext4 live root) plus `.xz` compressed form. |
| `qemu-verify.sh` | Rootless QEMU + OVMF UEFI end-to-end test: boots the live image from a USB-storage device, SSHes in and runs `soupos-install` onto a blank scratch disk, then reboots the installed disk alone and verifies hostname, `fstab`, kernel file, and `pkg db check` / `pkg check`. |
| `assets/` | `BOOTX64.EFI` (GRUB EFI binary from the reference laptop ESP, sha256 `a831af01...`) and static musl `mkfs.fat` from `dosfstools` 4.2 (used when formatting a new ESP). |

### Building the image (on the SoupOS reference machine as root)

Requires `pkg db check` and `pkg check` to be clean on the host before starting
(and close any running Firefox first — running Firefox as root writes
`.parentlock`/`lock` files into its store directory).

```sh
build-live-usb.sh \
    --assets-dir /path/to/assets \
    --installer-script /path/to/soupos-live-install.sh \
    --work-dir /root/soupos-live-build
```

Outputs in `<work-dir>/out/`:
- `soupos-live-x86_64.img` (raw GPT disk image; size printed by script)
- `soupos-live-x86_64.img.xz` (xz-compressed image for fast transfer)
- `.sha256` checksum files for both

### Verification status

Current verified image (built 2026-12-29 from SoupOS installed on reference Dell
with Mesa `24.3.4-r3` (`crocus,iris,softpipe` with source-built LLVM/clang 19.1.7
and `libclc` 19.1.7), full `intel-graphics-firmware` `i915/` set from kernel.org,
`xorg-server` `21.1.26-r1` DRI path fix, `pm-utils`, `adwaita-icon-theme`, and
`openssh` `10.0.1-r1` declarative `sshd` user/group hooks):

- Raw `.img` size: **12545 MiB** (13154385920 bytes), raw sha256 `2b89e6e86866f7f5c795bc31bfa392de502c13ce1ccabe24f989d443cc30ad9c`.
- `.img.xz` sha256: `921a6baa2e7fb65764a78ca29fafa6166c06008cef2e313e0efbe613d3c6a3dc` (matches `out/soupos-live-x86_64.img.xz.sha256`).
- Wi-Fi credentials: scrubbed by default (`0` NetworkManager profiles on live and
  verified `0` on installed target in QEMU). Includes `soupos-wifi` interactive
  helper and default live-to-target profile copy in `soupos-install`.

Verified on this exact image with `qemu-verify.sh` (`QEMU_VERIFY_OK`, exit 0)
under OVMF UEFI + KVM: booted `.img` from a QEMU `usb-storage` device via GRUB's
`EFI/BOOT/BOOTX64.EFI` into OpenRC (`/dev/sda2` root), `pkg db check` and
`pkg check` clean in live, ran `soupos-install` onto a blank virtio disk
(`SOUPOS_INSTALL_COMPLETE`, target chroot checks clean), then booted the
installed disk alone via OVMF (`soupos-installed` on `/dev/vda2`, UUID `fstab`
match, `pkg db check` and `pkg check` clean). Extra boot of installed target
confirmed `iris_dri.so` and `i915/tgl_dmc_ver2_12.bin` present, `sshd -t` OK, and
clean ACPI poweroff in 8s via real `shutdown -h now` through OpenRC.

On the reference Dell (installed system before snapshot), Mesa `iris` hardware
OpenGL was verified via EGL+GBM probe and Xorg/GLX (`GL_RENDERER=Mesa Intel(R)
Iris(R) Xe Graphics (TGL GT2)`, OpenGL 4.6), and a 20s headless `Xvfb`
`xfce4-session` run showed none of the `pm-is-supported` or icon-theme/pixbuf
warnings.

(Initial 2026-12-28 build also passed `qemu-verify.sh`.)

Running `qemu-verify.sh` (example with Nix-provided qemu + OVMF):

```sh
QEMU_BIN=/path/to/qemu-system-x86_64 \
OVMF_CODE=/path/to/edk2-x86_64-code.fd \
OVMF_VARS=/path/to/edk2-i386-vars.fd \
./qemu-verify.sh --image /path/to/soupos-live-x86_64.img \
    --ssh-key ~/.ssh/id_ed25519_soupos
```

Note: booting the raw `.img` directly in QEMU mutates its ext4 live partition
(it is a read-write root filesystem); flash from the pristine `.img.xz` if you
want the untouched golden snapshot. Also, cheap QLC USB sticks can collapse to
<1 MB/s sustained write after their SLC cache fills — avoid raw `dd` onto those
when possible, and never unplug a stick while `dd`/`fsync` is still running.

### Flashing to a USB stick (from any Linux machine)

Verify the target device path with `lsblk -o NAME,PATH,SIZE,TYPE,FSTYPE,LABEL,MODEL,TRAN`
first. Unmount any auto-mounted USB partitions. Write to the **whole device**,
never a partition. Do this from a root console (no desktop udisks auto-mounter):
verify with `findmnt` that no partition of the stick is mounted before `dd`, and
run `sync` afterwards — otherwise dirty page cache from a mounted old ext4
filesystem can flush over the new image (torn superblock/group-descriptor mix,
observed as ext4 group-0 checksum failure and `-117` on boot):

```sh
(cd out && sha256sum -c soupos-live-x86_64.img.xz.sha256)
xz -dc out/soupos-live-x86_64.img.xz | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync
sync
```

Requirements:
- USB stick capacity **at least equal to the uncompressed `.img` size** (check
  `ls -l` of `soupos-live-x86_64.img` on the build host or the `MiB` size in
  `build-live-usb` output). Usually 16 GB or larger.
- Firmware **Secure Boot must be disabled** (GRUB/kernel are not Microsoft-signed).
- The Dell's UEFI boots removable media via the fallback `\EFI\BOOT\BOOTX64.EFI`
  path without NVRAM changes. If the internal disk boots instead, use the Dell
  F12 boot menu and select the USB stick.

### Booting and installing from the live USB

1. Boot the live USB. It boots the prebuilt kernel straight from its ext4 root
   partition (no initramfs; kernel has built-in xHCI USB, USB storage, NVMe/VMD,
   and ext4 support) and starts OpenRC with `dbus`, `NetworkManager`, and
   `sshd-pkg`. tty1 automatically opens a root shell. GRUB passes
   `root=PARTUUID=... rootwait` (GPT partition UUID, not `/dev/sdXN` or
   `root=UUID=`) because with no initramfs `UUID=` lookup disables `rootwait`
   before USB storage finishes enumerating (~1.5s after root mount attempt).
2. Optional desktop: run `startxfce4` (`startx` also works via `/root/.xinitrc`).
   A desktop icon "Install SoupOS" opens an `xfce4-terminal` running the installer.
3. Run the installer (check `lsblk` for disk names — live USB is typically `/dev/sdX`
   and internal NVMe `/dev/nvme0n1`):

   Full-disk wipe and install (destroys everything on the target disk):

   ```sh
   soupos-install --disk /dev/nvme0n1
   ```

   Existing partition layout (e.g. reusing p1 as ESP and formatting p2 as root):

   ```sh
   soupos-install --root-dev /dev/nvme0n1p2 --efi-dev /dev/nvme0n1p1 --format-root
   ```

   Useful flags: `--hostname NAME` (default `soupos`), `--format-efi` (reformat ESP
   FAT32 too), `--yes` (skip typing `YES`), `--no-check` (skip chroot checks), and
   `--copy-wifi` / `--no-copy-wifi` (copy live NetworkManager profiles to target;
   `--copy-wifi` is default).
   The installer refuses to touch devices backing any currently mounted
   filesystem, so it cannot overwrite the running live USB.

4. On `SOUPOS_INSTALL_COMPLETE`, power off / reboot and remove the USB stick (or
   choose internal NVMe in the F12 menu). The installed system boots straight to
   a root shell on tty1.

### Security / test-system defaults inherited from reference host

- Root password is locked (`*` in `/etc/shadow`); tty1 has a passwordless root
  shell via `/etc/inittab` (`c1:3:respawn:...`). Run `passwd` to set a password and
  edit `/etc/inittab` if you want normal login prompts.
- `/root/.ssh/authorized_keys` from the reference host is included so SSH key
  login works on live and installed systems (useful for remote debugging). SSH
  host keys are freshly generated per install. Remove
  `/root/.ssh/authorized_keys` on untrusted machines.
- `/usr/src/ports-git` (local git checkout of recipes) is included in the golden
  rootfs; it is refreshed via `git pull` on the machine itself.
- Installed targets keep `soupos-install` and `/usr/lib/soupos-install/` (without
  the nested `rootfs.tar.xz`, which is only stored on the live USB).

## Wi-Fi on the live USB and FreeBSD-style installer requirements

By default `build-live-usb.sh` **strips all NetworkManager Wi-Fi connection
profiles** from the golden base rootfs and the live rootfs, so saved home Wi-Fi
passphrases from the reference machine never ship in the base image. Pass
`--keep-wifi-credentials` only when deliberately making a personal image.

To connect Wi-Fi inside the live environment:

```sh
soupos-wifi          # interactive SSID list + hidden passphrase prompt (nmcli wrapper)
# or directly: nmcli device wifi connect "SSID" password "PASS"
```

This writes a `0600` root-owned connection profile under
`/etc/NetworkManager/system-connections/` in the live session. On install,
`soupos-install` copies live NetworkManager connection profiles into the target
root with mode `0600` (and `0700` directory mode), so the installed system
auto-connects on boot without the base image ever containing credentials.
Pass `--no-copy-wifi` to opt out.

## FreeBSD-style installer design checklist (remember for v0.5.0)

- **Wi-Fi `netconfig`-style step during install** (like FreeBSD `bsdinstall`):
  choose interface (Ethernet DHCP / Wi-Fi interface / skip for now), trigger
  rescan (`nmcli device wifi rescan`), present a numbered SSID/signal/security
  menu, prompt passphrase with hidden input (`read -s`) for WPA/WPA2/WPA3 or
  blank for open networks, run `nmcli device wifi connect`, and verify
  connectivity before continuing (used both for optional network package
  downloads during install and to save the chosen connection on the target).
  Handle connect failure with retry/choose-another-network rather than aborting
  installation. Also allow reusing the connection already configured on live
  (`--copy-wifi` default).
- **Base image must be clean of personal state**: keep Wi-Fi profile scrubbing
  default (never rely on users deleting files themselves), and review other
  personal state copied from reference hosts (`/root/.ssh/authorized_keys`,
  root password/hash, host identity files — `machine-id`, SSH host keys already
  regenerated/cleared).
- **Real credentials on installed target**: replace test-machine passwordless
  root tty1 autologin (`c1` in `/etc/inittab`) and locked root password (`*`)
  with interactive root password prompt and a `getty`/`login` console line,
  plus optional non-root user creation with chosen privileges.
- **Enable services declaratively**: use recipe-shipped OpenRC scripts and
  `[[hooks.openrc_services]]` (e.g. `NetworkManager` / `wpa_supplicant` / `sshd`)
  instead of hand-made symlinks outside `pkg` management.

## Future hardware coverage (offline USB out-of-the-box)

For future image versions (not required for current test-machine validation):

- Multi-vendor Wi-Fi offline: bundle non-Intel Wi-Fi firmware packages alongside
  `intel-wifi-firmware` (Realtek/Mediatek/Atheros/Broadcom firmware recipes from
  `ports`) and ensure kernel configs/modules cover those chipsets, with module
  auto-loading and firmware paths working from the offline store rootfs. Include
  an easy offline network-join path (`nmcli` is available; consider enabling
  NetworkManager TUI for `nmtui` or a small GUI frontend).
- Multi-vendor graphics offline: extend Mesa beyond Intel `crocus` (e.g. AMD
  `radeonsi`/`amdgpu` DRI + kernel driver, and open NVIDIA support where viable;
  check whether LLVM packaging is needed for those Gallium drivers first).
  `modesetting` works generally for display with software GL when no DRI driver
  matches. Consider keeping proprietary `nvidia-drivers` in a separate image
  variant rather than the base image.
- Verify every newly added offline driver by booting the USB with no network
  cable and confirming Wi-Fi scan/connect on non-Intel hardware and accelerated
  GL renderer (`crocus` or target DRI driver) on non-Intel GPU.
