# EndeavourOS for the Lenovo Yoga Tab Plus (lapis)

Image builder for the Lenovo Yoga Tab Plus (TB520FU, codename lapis). Device packages come from the sibling `lapis-pkgs` repository.

Boot is Mu-Silicium UEFI, a FAT EFI system partition, an ext4 boot filesystem, and an ext4 root. Same arrangement as the Xiaomi Pad 6 (pipa) port, with this tablet's partition names.

| Image | Partition | Size on the tablet |
| --- | --- | --- |
| `silicium.img` | `boot_a` | 96 MB |
| `endeavouros_esp.raw` | `pstoredump` | 128 MB, FAT16, 4096-byte sectors |
| `endeavouros_esp_multiboot.raw` | `pstoredump` | Same ESP, pointed at the `linuxboot` filesystem. Multiboot only |
| `endeavouros_boot.raw` | `lenovocust` | 256 MiB, label `boot`. The stock volume is 300 MiB |
| `endeavouros_linuxboot.raw` | `linuxboot` | 1 GiB, label `linuxboot`, distinct UUID. Multiboot only |
| `endeavouros_rootfs.raw` | `userdata`, or `LINUX_NAME` for multiboot | image is the installed tree plus spare room, label `eos-lapis` |
| `vbmeta_stock.img` | `vbmeta_a` | signed stock vbmeta, the same bytes as `vbmeta_b`, written with verity and verification off |

`flash.sh` is the single-boot path. It writes `boot_a`, `pstoredump`, `lenovocust`, and `userdata`, erases `dtbo_a`, and writes `vbmeta_stock.img` to `vbmeta_a` with verity and verification disabled. `flash-multiboot.sh` writes `endeavouros_esp_multiboot.raw` to `pstoredump`, `endeavouros_linuxboot.raw` to `linuxboot`, asks for `LINUX_NAME`, and writes the root image there instead of `userdata`. Neither script writes `dtbo_b`, `vbmeta_b`, or slot B, and neither calls `set_active`.

Both scripts require one fastboot device, `product: lapis`, and a readable `current-slot`. Single boot stops unless that slot is A, because it writes `userdata` and does not switch slots. When `SHA256SUMS` is in the same directory, the hashes are checked before anything is written. `flash-multiboot.sh` also verifies that `boot_a`, `pstoredump`, `linuxboot`, and `LINUX_NAME` exist and are large enough for the images before writing anything, and refuses bootloader partitions (`vendor_boot`, `init_boot`, `recovery`, `misc`, `tz`, `hyp`, `aop`, `uefi`, `keymaster`, `devcfg`, `modem`, `dsp`, `frp`, `ddr`, `devinfo`, `logfs`, `splash`, and the names it already refused).

`lenovocust` is labeled `boot`. `linuxboot` is labeled `linuxboot`, with its own filesystem UUID. GRUB on each image searches for its own label, and the `lapis-boot-mount` systemd generator mounts whichever label `boot=LABEL=...` names on the kernel command line.

GRUB loads `/Image` and `/dtbs/qcom/sm8650-lenovo-tb520fu.dtb` from the boot filesystem. The menu is `\EFI\BOOT\grub.cfg` on the EFI partition: `search --set=root --label boot` (or `linuxboot` for multiboot), then `linux /Image` and `devicetree`. The kernel is `linux-lapis`. It mounts the root named on its command line. The root line in `/etc/fstab` is `defaults,x-systemd.growfs`. On first boot systemd grows that filesystem to the partition, the same way the Pipa image fills its root partition.

```
root=LABEL=eos-lapis rw rootwait boot=LABEL=boot console=tty0 quiet splash plymouth.force-scale=2 mem_sleep_default=s2idle qcom_scm.drop_uefi_rpmb_listener=1
```

The image installs the EndeavourOS desktop for the selected session, the base group, the EndeavourOS apps, and Firefox. It also stages the ath12k `tb520fu/` firmware layout with the generic board file, the SSC sensor root, `qrtr-ns`, and the hexagonrpcd build that serves that root. `sshd` is not enabled, and the maintainer SSH key is not installed. Set `LAPIS_INSTALL_SSH_KEY=1` for a local build that should accept that key as root. A oneshot runs `lapis-slot mark-successful` after boot.

The Silicium image in `lapis-endeavouros-builder/silicium.img` is the RELEASE build that boots this tablet. The GRUB binary in `efi-template/EFI/BOOT/BOOTAA64.EFI` is the one on the tablet's EFI system partition.

## Build

`lapis-pkgs` has to be built and reachable first. The default repo URL is `https://lenovo-yoga-tab-plus.github.io/lapis-pkgs/repo/`.

The build reads a TB520FU checkout when one sits next to this repo. A clone on its own uses `port/`, which already has the sensor dump, `qrtr-ns`, `hexagonrpcd`, and the generic ath12k board file. Set `LAPIS_PORT_TREE` to use a different checkout. The kernel comes from the `linux-lapis` package. A local build that should accept root SSH sets `LAPIS_INSTALL_SSH_KEY=1` and `SSH_PUBKEY` to a public key path visible inside the builder. No key is stored in this repository.

```bash
make builder
make gnome
make plasma
make all
```

Use a local repo while the Pages site is not published yet:

```bash
LAPIS_REPO_URL=file:///build/images/repo make gnome
```

Mount that repo into the container with another `-v` in the Makefile, or publish the repo and use the default URL.

Each archive contains:

- `silicium.img`
- `vbmeta_stock.img`
- `endeavouros_esp.raw`
- `endeavouros_esp_multiboot.raw`
- `endeavouros_boot.raw`
- `endeavouros_linuxboot.raw`
- `endeavouros_rootfs.raw`
- `flash.sh`
- `flash-multiboot.sh`
- `BUILDINFO.txt`
- `SHA256SUMS`

## First boot

GNOME runs `gnome-initial-setup`. Plasma signs in once as root and asks for a user account, then reboots to SDDM. Until that account exists, the greeter accepts `root` / `root`. Cancelling the Plasma dialog closes that session (or restarts SDDM) without locking root so first-boot can still complete. After a finished setup, root is locked again. Root SSH is off unless the image was built with `LAPIS_INSTALL_SSH_KEY=1`. Hostname starts as `lapis`. USB networking comes from `lapis-usb-gadget` and `10-usb0.network` (`172.16.42.1/24` via systemd-networkd).

## Status

| Device | State |
| --- | --- |
| Panel | Working |
| Touch | Working |
| Pen | Working |
| Folio | Working |
| Keyboard | Working |
| Clickpad | Working |
| Wi-Fi | Working |
| Bluetooth | Working |
| USB network | Working |
| Rear camera | Working |
| Front camera | Working |
| Speakers | Working |
| Internal microphones | Working |
| Headset microphone | Working |
| Light sensor | Working |
| Orientation | Working |
| Proximity | Working |
| Compass | Working |
| Suspend | Working |
| Fingerprint | Working |
