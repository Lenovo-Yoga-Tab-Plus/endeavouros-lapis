#!/bin/bash
# Build an EndeavourOS image for the Lenovo Yoga Tab Plus (codename lapis).
#
# The boot path matches the running tablet:
#   boot_a       Mu-Silicium UEFI (Linux). Slot B stays the Android boot.
#   pstoredump   FAT16 EFI system partition (4096-byte sectors)
#   lenovocust   256 MiB ext4, label "boot" (single boot)
#   linuxboot    1 GiB ext4, label "linuxboot", distinct UUID (multiboot)
#   arch         ext4 root filesystem labeled "eos-lapis"
# GRUB loads the linux-lapis Image, the Dracut initramfs, and the board DTB.
# The kernel package does not build that initramfs. Dracut does, inside this
# rootfs, and that is what mounts root=LABEL=eos-lapis.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: build-image.sh [plasma|gnome]

Environment variables:
  LAPIS_REPO_URL    Pacman repo URL (default: the lapis-pkgs Pages site)
  LAPIS_REPO_NAME   Pacman repo section name (default: lapis-pkgs)
  BUILD_GIT_REV     Git revision stamped into build metadata
  LAPIS_INSTALL_SSH_KEY
                    Set to 1 to install the maintainer SSH key for root and
                    enable sshd. Public and CI images leave this unset.
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "You must be root to run this script."
    exit 1
fi

DE_NAME="${1:-gnome}"
case "$DE_NAME" in
    plasma|gnome) ;;
    *) usage; exit 1 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT="${LAPIS_PORT_TREE:-/port}"

DATE=$(date -u +%Y%m%d)
BUILD_DIR=/build
IMAGES_DIR="$BUILD_DIR/images"
WORK_DIR="$BUILD_DIR/work-$DE_NAME"
ROOTFS_DIR="$WORK_DIR/rootfs"
IMAGE_MNT="$WORK_DIR/mnt_image"
ESP_MNT="$WORK_DIR/mnt_esp"
BOOT_MNT="$WORK_DIR/mnt_boot"
PACMAN_CONF="$WORK_DIR/pacman.conf"
IMAGE_NAME="endeavouros-lapis-${DE_NAME}-${DATE}"
OUT="$IMAGES_DIR/$IMAGE_NAME"
ROOTFS_LABEL="eos-lapis"
BOOT_LABEL="boot"
LINUXBOOT_LABEL="linuxboot"
ESP_LABEL="EOSLAPIS"
DTB_NAME="sm8650-lenovo-tb520fu.dtb"
# Firmware leaves the panel and USB clocks running. They have to stay that way
# or the panel goes blank as soon as the kernel boots past GRUB.
CMDLINE="root=LABEL=$ROOTFS_LABEL rw rootwait boot=LABEL=$BOOT_LABEL console=tty0 quiet splash plymouth.force-scale=2 mem_sleep_default=s2idle qcom_scm.drop_uefi_rpmb_listener=1"
MULTIBOOT_CMDLINE="root=LABEL=$ROOTFS_LABEL rw rootwait boot=LABEL=$LINUXBOOT_LABEL console=tty0 quiet splash plymouth.force-scale=2 mem_sleep_default=s2idle qcom_scm.drop_uefi_rpmb_listener=1"
if [ -z "${LAPIS_REPO_NAME:-}" ]; then
    LAPIS_REPO_NAME="lapis-pkgs"
fi
if [ -z "${LAPIS_REPO_URL:-}" ]; then
    LAPIS_REPO_URL="https://lenovo-yoga-tab-plus.github.io/lapis-pkgs/repo/"
fi
BUILD_GIT_REV="${BUILD_GIT_REV:-unknown}"
case "${LAPIS_INSTALL_SSH_KEY:-}" in
    1|yes|YES|true|TRUE|Yes)
        INSTALL_SSH_KEY=1
        SSH_KEY_STAMP=yes
        export LAPIS_INSTALL_SSH_KEY=1
        ;;
    *)
        INSTALL_SSH_KEY=0
        SSH_KEY_STAMP=no
        unset LAPIS_INSTALL_SSH_KEY
        ;;
esac
SILICIUM_IMG="$(pwd)/silicium.img"
SILICIUM_SHA256="665927da2bcc072b96968992549e6a16d4f6903d5d1213068f8322bf9c5f57ab"
VBMETA_IMG="$(pwd)/vbmeta_stock.img"
VBMETA_SHA256="96240b003af4ad2fac963d6bff5727e5d9eca271f422cc28659010dcfa1cc594"
EFI_TEMPLATE="$(pwd)/efi-template"
ESP_SIZE_MB=128
# lenovocust is 300 MiB. The files are about 105 MiB, so the single-boot
# image is 256 MiB. Multiboot keeps a 1 GiB copy for linuxboot.
BOOT_SIZE_MB=256
LINUXBOOT_SIZE_MB=1024

cleanup() {
    if mountpoint -q "$ROOTFS_DIR/boot" 2>/dev/null; then
        umount "$ROOTFS_DIR/boot" || true
    fi
    if mountpoint -q "$IMAGE_MNT" 2>/dev/null; then
        umount "$IMAGE_MNT" || true
    fi
    if mountpoint -q "$ESP_MNT" 2>/dev/null; then
        umount "$ESP_MNT" || true
    fi
    if mountpoint -q "$BOOT_MNT" 2>/dev/null; then
        umount "$BOOT_MNT" || true
    fi
}
trap cleanup EXIT

if [ ! -f "$SILICIUM_IMG" ]; then
    echo "Missing Mu-Silicium image: $SILICIUM_IMG" >&2
    exit 1
fi
echo "$SILICIUM_SHA256  $SILICIUM_IMG" | sha256sum -c -
if [ ! -f "$VBMETA_IMG" ]; then
    echo "Missing stock vbmeta: $VBMETA_IMG" >&2
    exit 1
fi
echo "$VBMETA_SHA256  $VBMETA_IMG" | sha256sum -c -
if [ ! -f "$EFI_TEMPLATE/EFI/BOOT/BOOTAA64.EFI" ]; then
    echo "Missing GRUB binary: $EFI_TEMPLATE/EFI/BOOT/BOOTAA64.EFI" >&2
    exit 1
fi

rm -rf "$WORK_DIR"
mkdir -p "$ROOTFS_DIR" "$IMAGE_MNT" "$ESP_MNT" "$BOOT_MNT" "$OUT"

echo "### Preparing pacman configuration..."
cp /etc/pacman.conf "$PACMAN_CONF"
sed -i '/^DisableSandbox$/d' "$PACMAN_CONF"
sed -i '/^\[options\]$/a DisableSandbox' "$PACMAN_CONF"
# Pacman resolves duplicate package names from the first repository listed.
# Place [$LAPIS_REPO_NAME] after [core] and before [extra] so [core] system
# packages can never be shadowed, while patched [extra] packages such as
# libcamera still come from [$LAPIS_REPO_NAME].
LAPIS_REPO_SIGLEVEL="Required TrustedOnly"
LAPIS_SIGNER=E8C73999696CF46270F0D0FFCB5F57315C476DE6
pacman-key --add "$SCRIPT_DIR/lapis.asc"
pacman-key --lsign-key "$LAPIS_SIGNER"
awk -v repo="$LAPIS_REPO_NAME" -v url="$LAPIS_REPO_URL" -v sig="$LAPIS_REPO_SIGLEVEL" '
    /^\[extra\]$/ && !inserted {
        print "[" repo "]"
        print "SigLevel = " sig
        print "Server = " url
        print ""
        inserted = 1
    }
    { print }
    END {
        if (!inserted) {
            exit 1
        }
    }
' "$PACMAN_CONF" > "${PACMAN_CONF}.tmp"
mv "${PACMAN_CONF}.tmp" "$PACMAN_CONF"
# An external downloader runs as pacman's DownloadUser and cannot write
# /var/lib/pacman/sync. Keep pacman's own client. GitHub Pages still returns
# 503 often enough that the sync and the install are retried below.
cat <<'EOF' >> "$PACMAN_CONF"

[endeavouros]
SigLevel = Required DatabaseOptional
Server = https://mirror.moson.org/endeavouros/repo/$repo/$arch
EOF

assert_lapis_repo_priority() {
    local conf="$1" core_line lapis_line extra_line
    core_line="$(grep -n -m1 -F "[core]" "$conf" | cut -d: -f1 || true)"
    lapis_line="$(grep -n -m1 -F "[${LAPIS_REPO_NAME}]" "$conf" | cut -d: -f1 || true)"
    extra_line="$(grep -n -m1 -F "[extra]" "$conf" | cut -d: -f1 || true)"
    if [ -z "$core_line" ] || [ -z "$lapis_line" ] || [ -z "$extra_line" ] ||
        [ "$lapis_line" -le "$core_line" ] || [ "$lapis_line" -ge "$extra_line" ]; then
        echo "[$LAPIS_REPO_NAME] must appear after [core] and above [extra] in $conf" >&2
        exit 1
    fi
}
assert_lapis_repo_priority "$PACMAN_CONF"

BASE_PACKAGES=(
    base sudo nano vim
    linux-firmware-qcom linux-firmware-atheros
    archlinuxarm-keyring
    endeavouros-keyring endeavouros-mirrorlist
    eos-hooks
    alsa-ucm-conf
    pipewire-libcamera
    mesa
    libva-mesa-driver
    libva-utils
    iptables
    python
    dracut
    plymouth
    lapis-metapkg
    lapis-fingerprint
    fprintd
    lapis-dracut
    lapis-grub-config
    waydroid
)

read_pkg_list() {
    local file="$1"
    if [ ! -f "$file" ]; then
        echo "Missing package list: $file" >&2
        exit 1
    fi
    grep -vE '^[[:space:]]*(#|$)' "$file"
}

# pacstrap verifies packages with this container's keyring. The image only
# populates Arch Linux ARM, so EndeavourOS signatures stop at "unknown trust"
# (manuel's signing key A367FB01AE54040E and the archive key 003DB8B0CB23504F).
# These three files are endeavouros-keyring 20231222-1. The URL is commit
# fb072574 (the 2023-12-20 key update that matches these hashes), not main.
KEYRING_COMMIT="fb072574416a6a43be77b0fc6c99102c71f50f44"
trust_endeavouros_keys() {
    local dir
    dir="$(mktemp -d)"
    if ! (
        set -euo pipefail
        cat > "$dir/sums" <<'EOF'
0e4682e11d84af11f4c3b5d9fb67479eb8d2cb48453cdcd7aafe5509ff19e566b1e6795630c5391a2c61d6c005bf83fd7073f389a76bf5adb3c34506721470e3  endeavouros.gpg
57b1603729122bbfad15e591da1d1bbadc9cbe5f6bcd1525c5045ef341c71993a5c6fef277bac60e841401b42d8c98b8e82e43a090d8b3917c155ac9f590b968  endeavouros-trusted
cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e  endeavouros-revoked
EOF
        while read -r _ file; do
            wget -q -O "$dir/$file" --user-agent=lapis \
                "https://raw.githubusercontent.com/endeavouros-team/keyring/${KEYRING_COMMIT}/$file"
        done < "$dir/sums"
        (
            cd "$dir"
            sha512sum -c sums
        )
        install -dm755 /usr/share/pacman/keyrings
        install -m0644 "$dir/endeavouros.gpg" "$dir/endeavouros-trusted" \
            "$dir/endeavouros-revoked" /usr/share/pacman/keyrings/
        pacman-key --populate endeavouros
    ); then
        rm -rf "$dir"
        echo "Failed to trust EndeavourOS packager keys" >&2
        return 1
    fi
    rm -rf "$dir"
}

# The Plasma session is selected as "plasma"; its package list is packages/kde.
case "$DE_NAME" in
    plasma) DE_PKG_LIST="$SCRIPT_DIR/packages/kde" ;;
    *) DE_PKG_LIST="$SCRIPT_DIR/packages/$DE_NAME" ;;
esac
for pkg_list in \
    "$SCRIPT_DIR/packages/eos-base-group" \
    "$SCRIPT_DIR/packages/eos-apps" \
    "$SCRIPT_DIR/packages/recom-apps" \
    "$DE_PKG_LIST"
do
    if [ ! -f "$pkg_list" ]; then
        echo "Missing package list: $pkg_list" >&2
        exit 1
    fi
done
mapfile -t WANTED < <(
    printf '%s\n' "${BASE_PACKAGES[@]}"
    read_pkg_list "$SCRIPT_DIR/packages/eos-base-group"
    read_pkg_list "$SCRIPT_DIR/packages/eos-apps"
    read_pkg_list "$SCRIPT_DIR/packages/recom-apps"
    read_pkg_list "$DE_PKG_LIST"
)
mapfile -t WANTED < <(printf '%s\n' "${WANTED[@]}" | awk 'NF && !seen[$0]++')

echo "### Syncing package databases..."
attempt=1
while ! pacman --config "$PACMAN_CONF" -Sy; do
    if [ "$attempt" -ge 5 ]; then
        echo "Failed to sync package databases" >&2
        exit 1
    fi
    echo "Database sync failed (attempt ${attempt}/5); retrying in 15s" >&2
    attempt=$((attempt + 1))
    sleep 15
done

AVAILABLE=()
SKIPPED=()
for pkg in "${WANTED[@]}"; do
    if pacman --config "$PACMAN_CONF" -Si "$pkg" >/dev/null 2>&1; then
        AVAILABLE+=("$pkg")
    else
        SKIPPED+=("$pkg")
        echo "skip (not in the repos): $pkg"
    fi
done

case "$DE_NAME" in
    gnome) REQUIRED=(lapis-metapkg lapis-fingerprint fprintd lapis-dracut lapis-grub-config dracut waydroid linux-firmware-qcom linux-firmware-atheros networkmanager bluez bluez-utils openssh firefox python gnome-shell gdm plymouth pipewire pipewire-libcamera) ;;
    plasma) REQUIRED=(lapis-metapkg lapis-fingerprint fprintd lapis-dracut lapis-grub-config dracut waydroid linux-firmware-qcom linux-firmware-atheros networkmanager bluez bluez-utils openssh firefox python plasma-desktop sddm kdialog plymouth pipewire pipewire-libcamera) ;;
esac
for pkg in archlinuxarm-keyring endeavouros-keyring "${REQUIRED[@]}"; do
    if ! printf '%s\n' "${AVAILABLE[@]}" | grep -qx "$pkg"; then
        echo "Required package is not available: $pkg" >&2
        exit 1
    fi
done

LIBCAM_REPO="$(pacman --config "$PACMAN_CONF" -Si libcamera | awk -F': *' '/^Repository/{print $2; exit}')"
if [ "$LIBCAM_REPO" != "$LAPIS_REPO_NAME" ]; then
    echo "libcamera resolves to repository '${LIBCAM_REPO:-unknown}', expected '$LAPIS_REPO_NAME'" >&2
    exit 1
fi
LAPIS_LIBCAM_VER="$(pacman --config "$PACMAN_CONF" -Si "${LAPIS_REPO_NAME}/libcamera" | awk -F': *' '/^Version/{print $2; exit}')"
if [ -z "$LAPIS_LIBCAM_VER" ]; then
    echo "Unable to determine ${LAPIS_REPO_NAME}/libcamera version" >&2
    exit 1
fi

echo "### Trusting EndeavourOS packager keys..."
trust_endeavouros_keys

echo "### Seeding kernel cmdline for the install hook..."
install -d "$ROOTFS_DIR/etc" "$ROOTFS_DIR/boot"
printf '%s\n' "$CMDLINE" > "$ROOTFS_DIR/etc/cmdline"
printf '%s\n' "$CMDLINE" > "$ROOTFS_DIR/boot/cmdline.txt"
printf 'lapis placeholder initramfs\n' | gzip -c > "$ROOTFS_DIR/boot/initramfs.img"

echo "### Bootstrapping rootfs with pacstrap (${#AVAILABLE[@]} packages)..."
attempt=1
while ! pacstrap -C "$PACMAN_CONF" -KGM "$ROOTFS_DIR" "${AVAILABLE[@]}"; do
    if [ "$attempt" -ge 5 ]; then
        echo "Failed to install packages to new root" >&2
        exit 1
    fi
    echo "pacstrap failed (attempt ${attempt}/5); retrying in 20s" >&2
    attempt=$((attempt + 1))
    sleep 20
done
echo "### Validating installed patched libcamera..."
INSTALLED_LIBCAM_VER="$(arch-chroot "$ROOTFS_DIR" pacman -Qi libcamera | awk -F': *' '/^Version/{print $2; exit}')"
INSTALLED_LIBCAM_DESC="$(arch-chroot "$ROOTFS_DIR" pacman -Qi libcamera | awk -F': *' '/^Description/{print $2; exit}')"
if [ "$INSTALLED_LIBCAM_VER" != "$LAPIS_LIBCAM_VER" ] ||
    ! printf '%s\n' "$INSTALLED_LIBCAM_DESC" | grep -qiE 'TB520FU|Patched libcamera'; then
    echo "Installed libcamera does not match patched ${LAPIS_REPO_NAME}/libcamera" >&2
    echo "  expected version: ${LAPIS_LIBCAM_VER}" >&2
    echo "  installed version: ${INSTALLED_LIBCAM_VER:-missing}" >&2
    echo "  installed description: ${INSTALLED_LIBCAM_DESC:-missing}" >&2
    exit 1
fi

echo "### Installing packager keys into the rootfs..."
arch-chroot "$ROOTFS_DIR" pacman-key --populate archlinuxarm endeavouros
install -Dm644 "$SCRIPT_DIR/lapis.asc" "$ROOTFS_DIR/usr/share/pacman/keyrings/lapis.asc"
arch-chroot "$ROOTFS_DIR" pacman-key --add /usr/share/pacman/keyrings/lapis.asc
arch-chroot "$ROOTFS_DIR" pacman-key --lsign-key "$LAPIS_SIGNER"

# The container conf turns sandboxing off and pins one EndeavourOS mirror so
# this build can run. The image uses the mirrorlist package instead.
awk '
    /^DisableSandbox$/ { next }
    /^#CheckSpace$/ { print "CheckSpace"; next }
    /^Server = https:\/\/mirror\.moson\.org\/endeavouros\/repo\// {
        print "Include = /etc/pacman.d/endeavouros-mirrorlist"
        next
    }
    { print }
' "$PACMAN_CONF" > "$ROOTFS_DIR/etc/pacman.conf"
assert_lapis_repo_priority "$ROOTFS_DIR/etc/pacman.conf"
printf '%s\n' lapis > "$ROOTFS_DIR/etc/hostname"
cat > "$ROOTFS_DIR/etc/hosts" <<'EOF'
127.0.0.1 localhost
::1       localhost
127.0.1.1 lapis.localdomain lapis
EOF
printf '%s\n' 'LANG=C.UTF-8' > "$ROOTFS_DIR/etc/locale.conf"
printf '%s\n' 'KEYMAP=us' > "$ROOTFS_DIR/etc/vconsole.conf"
printf '%s\n' "$CMDLINE" > "$ROOTFS_DIR/etc/cmdline"
# 2944x1840 at ~270 dpi. Scale 1 draws the spinner at native pixels and it
# looks tiny. Scale 2 matches the panel.
mkdir -p "$ROOTFS_DIR/etc/plymouth"
cat > "$ROOTFS_DIR/etc/plymouth/plymouthd.conf" <<'EOF'
[Daemon]
Theme=spinner
ShowDelay=0
DeviceTimeout=8
DeviceScale=2
EOF
mkdir -p "$ROOTFS_DIR/etc/systemd/system-generators"
cat > "$ROOTFS_DIR/etc/fstab" <<EOF
LABEL=$ROOTFS_LABEL /         ext4 defaults,x-systemd.growfs 0 1
LABEL=$ESP_LABEL     /boot/efi vfat defaults,umask=0077,nofail,x-systemd.device-timeout=10 0 2
EOF
# /boot is not in fstab. lenovocust is LABEL=boot and linuxboot is
# LABEL=linuxboot. The generator mounts the label GRUB put on the command
# line (falling back to boot on legacy cmdlines), so a mode switch cannot
# attach the other boot partition.
cat > "$ROOTFS_DIR/etc/systemd/system-generators/lapis-boot-mount" <<EOF
#!/bin/sh
set -eu
dest=\${1:?}
label=
for arg in \$(cat /proc/cmdline); do
    case \$arg in
        boot=LABEL=*) label=\${arg#boot=LABEL=} ;;
    esac
done
if [ -z "\$label" ]; then
    label=${BOOT_LABEL}
fi
case \$label in
    ${BOOT_LABEL}|${LINUXBOOT_LABEL}) ;;
    *) exit 0 ;;
esac
cat > "\$dest/boot.mount" <<UNIT
[Unit]
Description=Lapis boot partition
Before=local-fs.target

[Mount]
What=/dev/disk/by-label/\${label}
Where=/boot
Type=ext4
Options=defaults,nofail,x-systemd.device-timeout=10s
UNIT
mkdir -p "\$dest/local-fs.target.wants"
ln -sfn ../boot.mount "\$dest/local-fs.target.wants/boot.mount"
EOF
chmod 755 "$ROOTFS_DIR/etc/systemd/system-generators/lapis-boot-mount"
echo "%wheel ALL=(ALL:ALL) ALL" > "$ROOTFS_DIR/etc/sudoers.d/wheel"
chmod 0440 "$ROOTFS_DIR/etc/sudoers.d/wheel"
arch-chroot "$ROOTFS_DIR" passwd -l root

echo "### Staging kernel, Wi-Fi firmware, sensors, and boot services..."
export LAPIS_PORT_TREE="$PORT"
"$SCRIPT_DIR/stage-lapis-hardware.sh" "$ROOTFS_DIR"

# Plasma has no gnome-initial-setup. SDDM would otherwise sit on a greeter
# with every account locked. Autologin root once, ask for a user, then lock
# root again. Until that finishes, the greeter accepts root/root.
install_plasma_firstboot() {
    local session_file session_name=""
    for session_file in \
        "$ROOTFS_DIR/usr/share/wayland-sessions/plasma.desktop" \
        "$ROOTFS_DIR/usr/share/wayland-sessions/plasmawayland.desktop" \
        "$ROOTFS_DIR/usr/share/xsessions/plasma.desktop"
    do
        if [ -f "$session_file" ]; then
            session_name="$(basename "$session_file" .desktop)"
            break
        fi
    done
    if [ -z "$session_name" ]; then
        echo "Plasma session desktop file was not installed" >&2
        exit 1
    fi
    if [ ! -x "$ROOTFS_DIR/usr/bin/kdialog" ]; then
        echo "kdialog is not installed" >&2
        exit 1
    fi
    install -Dm755 "$SCRIPT_DIR/plasma-firstboot.sh" \
        "$ROOTFS_DIR/usr/local/bin/lapis-firstboot-setup"
    install -d "$ROOTFS_DIR/usr/local/libexec"
    cat > "$ROOTFS_DIR/usr/local/libexec/lapis-firstboot-apply" <<'APPLY_EOF'
#!/bin/sh
set -eu

STATE_DIR=/var/lib/lapis-firstboot
SENTINEL="$STATE_DIR/needs-setup"
SETUP_USER=lapis-setup
SDDM_FIRSTBOOT=/etc/sddm.conf.d/99-firstboot-autologin.conf
DEFAULT_SHELL="/bin/bash"

[ "$(id -u)" -eq 0 ] || exit 1
[ -f "$SENTINEL" ] || exit 0

if [ "${1:-}" = "--abort" ]; then
    if command -v systemctl >/dev/null 2>&1; then
        systemctl restart --no-block sddm.service || systemctl reboot || true
    fi
    exit 0
fi

IFS= read -r username || exit 1
IFS= read -r fullname || exit 1
IFS= read -r hostname || exit 1
IFS= read -r password || exit 1

printf '%s' "$username" | grep -Eq '^[a-z_][a-z0-9_-]*$' || exit 1
[ "$username" != "root" ] && [ "$username" != "$SETUP_USER" ] || exit 1
! id "$username" >/dev/null 2>&1 || exit 1
if [ -n "$fullname" ] && printf '%s' "$fullname" | LC_ALL=C grep -q '[[:cntrl:]:]'; then
    exit 1
fi
printf '%s' "$hostname" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' || exit 1
[ -n "$password" ] || exit 1

if [ -n "$fullname" ]; then
    useradd -m -G wheel -s "$DEFAULT_SHELL" -c "$fullname" "$username"
else
    useradd -m -G wheel -s "$DEFAULT_SHELL" "$username"
fi

printf '%s:%s\n' "$username" "$password" | chpasswd
passwd -l root
printf '%s\n' "$hostname" > /etc/hostname
cat > /etc/hosts <<HOSTS
127.0.0.1 localhost
::1 localhost
127.0.1.1 $hostname.localdomain $hostname
HOSTS

rm -f "$SDDM_FIRSTBOOT" /etc/sudoers.d/99-lapis-firstboot "$SENTINEL"
rm -f "/home/$SETUP_USER/.config/autostart/lapis-firstboot-setup.desktop"
usermod -L -e 1 -s /usr/bin/nologin "$SETUP_USER" 2>/dev/null || true

cat > /etc/systemd/system/lapis-firstboot-cleanup.service <<'CLEANUP_EOF'
[Unit]
Description=Remove temporary Lapis first-boot setup account
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'userdel -r lapis-setup 2>/dev/null || true; rm -rf /var/lib/lapis-firstboot /usr/local/bin/lapis-firstboot-setup /usr/local/libexec/lapis-firstboot-apply /etc/systemd/system/multi-user.target.wants/lapis-firstboot-cleanup.service /etc/systemd/system/lapis-firstboot-cleanup.service'

[Install]
WantedBy=multi-user.target
CLEANUP_EOF
mkdir -p /etc/systemd/system/multi-user.target.wants
ln -sf ../lapis-firstboot-cleanup.service /etc/systemd/system/multi-user.target.wants/lapis-firstboot-cleanup.service

systemctl reboot
APPLY_EOF
    chmod 755 "$ROOTFS_DIR/usr/local/libexec/lapis-firstboot-apply"

    arch-chroot "$ROOTFS_DIR" sh -eu -c '
        if ! id lapis-setup >/dev/null 2>&1; then
            useradd -m -s /bin/bash -c "Lapis First Boot Setup" lapis-setup
        fi
        passwd -l lapis-setup
        passwd -l root
    '

    install -d "$ROOTFS_DIR/etc/sddm.conf.d" \
        "$ROOTFS_DIR/var/lib/lapis-firstboot" \
        "$ROOTFS_DIR/etc/sudoers.d" \
        "$ROOTFS_DIR/home/lapis-setup/.config/autostart"
    arch-chroot "$ROOTFS_DIR" chown lapis-setup:lapis-setup \
        /home/lapis-setup/.config /home/lapis-setup/.config/autostart
    cat > "$ROOTFS_DIR/etc/sddm.conf.d/99-firstboot-autologin.conf" <<EOF
[Autologin]
User=lapis-setup
Session=$session_name
Relogin=false
EOF
    cat > "$ROOTFS_DIR/home/lapis-setup/.config/autostart/lapis-firstboot-setup.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=EndeavourOS Lapis First Boot Setup
Exec=sh -lc 'sleep 1; exec /usr/local/bin/lapis-firstboot-setup'
NoDisplay=true
EOF
    chmod 644 "$ROOTFS_DIR/home/lapis-setup/.config/autostart/lapis-firstboot-setup.desktop"
    cat > "$ROOTFS_DIR/etc/sudoers.d/99-lapis-firstboot" <<'EOF'
lapis-setup ALL=(root) NOPASSWD: /usr/local/libexec/lapis-firstboot-apply, /usr/local/libexec/lapis-firstboot-apply --abort
EOF
    chmod 440 "$ROOTFS_DIR/etc/sudoers.d/99-lapis-firstboot"
    : > "$ROOTFS_DIR/var/lib/lapis-firstboot/needs-setup"
}

configure_plasma_fingerprint_pam() {
    local svc pam_file lib_pam_file
    if [ ! -f "$ROOTFS_DIR/usr/lib/security/pam_fprintd.so" ]; then
        echo "pam_fprintd.so is missing from rootfs" >&2
        exit 1
    fi
    mkdir -p "$ROOTFS_DIR/etc/pam.d"
    for svc in sddm kde; do
        pam_file="$ROOTFS_DIR/etc/pam.d/$svc"
        lib_pam_file="$ROOTFS_DIR/usr/lib/pam.d/$svc"
        if [ ! -f "$pam_file" ] && [ -f "$lib_pam_file" ]; then
            cp -a "$lib_pam_file" "$pam_file"
        fi
        if [ ! -f "$pam_file" ]; then
            cat > "$pam_file" <<'EOF'
#%PAM-1.0

auth        include     system-login
account     include     system-login
password    include     system-login
session     include     system-login
EOF
        fi
        if ! grep -q 'pam_fprintd\.so' "$pam_file"; then
            # Enforce pam_nologin and pam_faillock preauth first, then try a
            # typed password or fingerprint, jumping only past system-login
            # (never bypassing pam_nologin, pam_faillock, or downstream
            # optional keyring/kwallet modules).
            awk '
                !inserted && /^[[:space:]]*-?auth[[:space:]]/ {
                    print "auth        requisite                                      pam_nologin.so"
                    print "auth        required                                       pam_faillock.so preauth"
                    print "auth        [success=2 new_authtok_reqd=2 default=ignore]  pam_unix.so try_first_pass likeauth"
                    print "-auth       [success=1 default=ignore]                     pam_fprintd.so"
                    inserted = 1
                }
                { print }
                END {
                    if (!inserted) {
                        exit 1
                    }
                }
            ' "$pam_file" > "${pam_file}.tmp"
            mv "${pam_file}.tmp" "$pam_file"
            chmod 0644 "$pam_file"
        fi
        if ! grep -q 'pam_fprintd\.so' "$pam_file"; then
            echo "Failed to configure pam_fprintd.so in /etc/pam.d/$svc" >&2
            exit 1
        fi
    done
}

enable_unit() {
    arch-chroot "$ROOTFS_DIR" systemctl enable "$1"
}
mask_unit() {
    arch-chroot "$ROOTFS_DIR" systemctl mask "$1"
}
unit_installed() {
    local unit="$1"
    [ -e "$ROOTFS_DIR/usr/lib/systemd/system/$unit" ] ||
        [ -e "$ROOTFS_DIR/etc/systemd/system/$unit" ]
}
enable_if_installed() {
    local unit="$1"
    if unit_installed "$unit"; then
        enable_unit "$unit"
        return 0
    fi
    echo "gap: $unit is not installed, so it was not enabled" >&2
}
enable_unit NetworkManager.service
mask_unit NetworkManager-wait-online.service
enable_unit systemd-timesyncd.service
enable_if_installed firewalld.service
mkdir -p "$ROOTFS_DIR/etc/NetworkManager/conf.d"
rm -f "$ROOTFS_DIR/etc/NetworkManager/conf.d/wifi-iwd.conf"
cat > "$ROOTFS_DIR/etc/NetworkManager/conf.d/wifi.conf" <<'EOF'
[connection]
wifi.cloned-mac-address=preserve

[device]
wifi.backend=wpa_supplicant
wifi.scan-rand-mac-address=no
EOF
case "$DE_NAME" in
    gnome) enable_unit gdm.service ;;
    plasma)
        enable_unit sddm.service
        mkdir -p "$ROOTFS_DIR/etc/environment.d"
        cat > "$ROOTFS_DIR/etc/environment.d/90-plasma-keyboard.conf" <<EOF
KWIN_IM_SHOW_ALWAYS=1
PLASMA_KEYBOARD_USE_QT_LAYOUTS=1
EOF
        # The panel is 2944x1840 at about 270 dpi. The greeter runs under
        # weston, which does not pick up that size, so the login UI draws at
        # 1x. Scale 2 matches plymouth and the Plasma default.
        # VirtualKeyboardMode=2 keeps the on-screen keyboard available when
        # the folio keyboard is attached.
        mkdir -p "$ROOTFS_DIR/etc/sddm.conf.d" "$ROOTFS_DIR/etc/xdg"
        cat > "$ROOTFS_DIR/etc/xdg/kwinrc" <<'EOF'
[Wayland]
InputMethod=/usr/share/applications/org.kde.plasma.keyboard.desktop
VirtualKeyboardMode=2
EOF
        cat > "$ROOTFS_DIR/etc/sddm.conf.d/20-lapis-display.conf" <<'EOF'
[General]
InputMethod=qtvirtualkeyboard
GreeterEnvironment=QT_SCALE_FACTOR=2,QT_IM_MODULE=qtvirtualkeyboard,QT_VIRTUALKEYBOARD_DESKTOP_DISABLE=0

[Wayland]
EnableHiDPI=false

[X11]
EnableHiDPI=false
EOF
        touch "$ROOTFS_DIR/etc/environment"
        grep -q '^KWIN_IM_SHOW_ALWAYS=' "$ROOTFS_DIR/etc/environment" ||
            printf '%s\n' 'KWIN_IM_SHOW_ALWAYS=1' >> "$ROOTFS_DIR/etc/environment"
        grep -q '^PLASMA_KEYBOARD_USE_QT_LAYOUTS=' "$ROOTFS_DIR/etc/environment" ||
            printf '%s\n' 'PLASMA_KEYBOARD_USE_QT_LAYOUTS=1' >> "$ROOTFS_DIR/etc/environment"
        configure_plasma_fingerprint_pam
        install_plasma_firstboot
        ;;
esac
enable_unit bluetooth.service
if [ "$INSTALL_SSH_KEY" -eq 1 ]; then
    mkdir -p "$ROOTFS_DIR/etc/ssh/sshd_config.d"
    printf '%s\n' 'PermitRootLogin prohibit-password' \
        > "$ROOTFS_DIR/etc/ssh/sshd_config.d/lapis-root.conf"
    enable_unit sshd.service
fi
enable_unit qrtr-ns.service
enable_unit hexagonrpcd-adsp-sensorspd.service
enable_unit lapis-ssc-resume.service
enable_unit iio-sensor-proxy.service
enable_unit lapis-qtee.service
enable_unit lapis-gk-state.service
enable_unit tuned.service
enable_unit tuned-ppd.service
enable_unit mark-boot-successful.service
enable_unit lapis-hardware-mac.service
# lapis-tablet-mode removed; pogo driver reports SW_TABLET_MODE.
enable_unit mnt-persist.mount
# 10-usb0.network assigns 172.16.42.1/24 only when networkd is running.
# NetworkManager keeps Wi-Fi. The packaged 20-wlan.network would take those
# interfaces once networkd starts, so the image replaces that match.
# Mask systemd-networkd-wait-online because usb0 has no carrier without a USB host.
enable_if_installed lapis-usb-gadget.service
if unit_installed systemd-networkd.service; then
    enable_unit systemd-networkd.service
    mask_unit systemd-networkd-wait-online.service
    if [ -f "$ROOTFS_DIR/usr/lib/systemd/network/10-usb0.network" ]; then
        mkdir -p "$ROOTFS_DIR/etc/NetworkManager/conf.d"
        cat > "$ROOTFS_DIR/etc/NetworkManager/conf.d/99-lapis-usb0.conf" <<'EOF'
[keyfile]
unmanaged-devices+=interface-name:usb0
EOF
    else
        echo "gap: 10-usb0.network is not installed, so usb0 gets no IPv4" >&2
    fi
    if [ -f "$ROOTFS_DIR/usr/lib/systemd/network/20-wlan.network" ]; then
        mkdir -p "$ROOTFS_DIR/etc/systemd/network"
        cat > "$ROOTFS_DIR/etc/systemd/network/20-wlan.network" <<'EOF'
# Replaces the packaged wl* match. NetworkManager owns Wi-Fi.
[Match]
Name=lapis-wlan-held-by-networkmanager

[Network]
DHCP=no
EOF
    fi
else
    echo "gap: systemd-networkd.service is not installed, so it was not enabled" >&2
fi

# New packages stage on root. Keep support for existing package repositories.
if [[ -d $ROOTFS_DIR/usr/share/kernel/lenovo-lapis/boot ]]; then
    cp -a "$ROOTFS_DIR/usr/share/kernel/lenovo-lapis/boot/." "$ROOTFS_DIR/boot/"
fi
KERNEL="$ROOTFS_DIR/boot/Image"
DTB="$ROOTFS_DIR/boot/dtbs/qcom/$DTB_NAME"
# linux-lapis installs the release file under lenovo-lapis, not lapis.
KERNREL="$ROOTFS_DIR/usr/share/kernel/lenovo-lapis/kernel.release"
if [ ! -f "$KERNEL" ] || [ ! -f "$DTB" ] || [ ! -f "$KERNREL" ]; then
    echo "linux-lapis did not install Image, $DTB_NAME, or kernel.release" >&2
    echo "looked for $KERNEL, $DTB, and $KERNREL" >&2
    exit 1
fi
KERNVER="$(cat "$KERNREL")"

# The image is only useful if every module lapis.conf loads is actually in
# this kernel. A missing name here is how the tablet boots with a blank panel
# or with touch, Wi-Fi, and the keyboard absent.
kernel_has_module() {
    local rel="$1" name="$2"
    local dir="$ROOTFS_DIR/usr/lib/modules/$rel"
    local us="${name//-/_}" hy="${name//_/-}" found
    if [ -f "$dir/modules.builtin" ] &&
        grep -Eq "/(${us}|${hy})\\.ko$" "$dir/modules.builtin"; then
        return 0
    fi
    found="$(find "$dir" -type f \( \
        -name "${us}.ko" -o -name "${us}.ko.xz" -o -name "${us}.ko.zst" -o -name "${us}.ko.gz" -o \
        -name "${hy}.ko" -o -name "${hy}.ko.xz" -o -name "${hy}.ko.zst" -o -name "${hy}.ko.gz" \
        \) -print -quit)"
    [ -n "$found" ]
}
for MODULE_CONF in \
    "$ROOTFS_DIR/usr/lib/modules-load.d/lapis.conf" \
    "$ROOTFS_DIR/usr/lib/modules-load.d/waydroid.conf"
do
    if [ ! -f "$MODULE_CONF" ]; then
        echo "lapis-configs did not install $MODULE_CONF" >&2
        exit 1
    fi
    while read -r mod; do
        case "$mod" in
            ''|\#*) continue ;;
        esac
        if ! kernel_has_module "$KERNVER" "$mod"; then
            echo "linux-lapis $KERNVER has no module named $mod" >&2
            exit 1
        fi
    done < "$MODULE_CONF"
done
KERNEL_CFG="$ROOTFS_DIR/boot/config-$KERNVER"
if [ ! -f "$KERNEL_CFG" ]; then
    echo "linux-lapis did not install $KERNEL_CFG" >&2
    exit 1
fi
if ! grep -q '^CONFIG_DRM_MSM=y$' "$KERNEL_CFG"; then
    echo "linux-lapis must build the display driver into the kernel" >&2
    exit 1
fi
for opt in CONFIG_PSI CONFIG_ANDROID_BINDER_IPC CONFIG_ANDROID_BINDERFS; do
    if ! grep -q "^${opt}=y$" "$KERNEL_CFG"; then
        echo "linux-lapis must enable $opt for Waydroid" >&2
        exit 1
    fi
done
if ! grep -q '^CONFIG_ANDROID_BINDER_DEVICES=""$' "$KERNEL_CFG"; then
    echo "linux-lapis must leave binder devices empty so Waydroid uses binderfs" >&2
    exit 1
fi
if [ ! -x "$ROOTFS_DIR/usr/bin/waydroid" ]; then
    echo "waydroid is not installed" >&2
    exit 1
fi

# Check the installed audio stack on both desktops.
for file in \
    /usr/lib/lapis/pipewire-0.3/libpipewire-module-protocol-pulse.so \
    /usr/lib/systemd/user/pipewire-pulse.service.d/60-lapis.conf \
    /usr/share/wireplumber/scripts/monitors/lapis-alsa.lua \
    /usr/share/wireplumber/wireplumber.conf.d/lapis-audio.conf; do
    if [ ! -s "$ROOTFS_DIR$file" ]; then
        echo "Missing Lapis audio file $file" >&2
        exit 1
    fi
done
if [ -e "$ROOTFS_DIR/usr/lib/systemd/user/org.gnome.Shell@.service.d/20-lapis-audio.conf" ] ||
    [ "$(readlink "$ROOTFS_DIR/etc/systemd/user/org.gnome.Shell-disable-extensions.service" || true)" = /dev/null ]; then
    echo "Obsolete GNOME session overrides are present" >&2
    exit 1
fi

# Stock iio-sensor-proxy owns its bus name before it opens the SSC sensors and
# drops a claim that lands in between. lapis-autobright claims the light right
# then, and auto-brightness reads 0 lux for the whole boot.
if [ ! -x "$ROOTFS_DIR/usr/lib/lapis/iio-sensor-proxy" ] ||
    ! grep -qx 'ExecStart=/usr/lib/lapis/iio-sensor-proxy' \
        "$ROOTFS_DIR/usr/lib/systemd/system/iio-sensor-proxy.service.d/lapis-sensor-proxy.conf" 2>/dev/null; then
    echo "lapis-metapkg did not install lapis-sensor-proxy" >&2
    exit 1
fi

if [ ! -x "$ROOTFS_DIR/usr/lib/lapis-fingerprint/bin/gf_probe" ] ||
    [ ! -f "$ROOTFS_DIR/usr/lib/lapis-fingerprint/lib/libfprint-2.so.2" ] ||
    [ ! -f "$ROOTFS_DIR/usr/lib/systemd/system/lapis-qtee.service" ] ||
    [ ! -f "$ROOTFS_DIR/usr/lib/firmware/goodixfp64.mdt" ]; then
    echo "lapis-fingerprint did not install the Goodix TEE fingerprint stack" >&2
    exit 1
fi

echo "### Generating initramfs with dracut..."
if ! arch-chroot "$ROOTFS_DIR" sh -c 'command -v dracut >/dev/null'; then
    echo "dracut is required in the target rootfs but was not found" >&2
    exit 1
fi
if [ ! -f "$ROOTFS_DIR/usr/lib/dracut/dracut.conf.d/10-lapis.conf" ]; then
    echo "lapis-dracut did not install /usr/lib/dracut/dracut.conf.d/10-lapis.conf" >&2
    exit 1
fi
install -d "$ROOTFS_DIR/etc/dracut.conf.d"
cat > "$ROOTFS_DIR/etc/dracut.conf.d/99-plymouth.conf" <<'EOF'
add_dracutmodules+=" plymouth "
EOF
# The disk and the panel are built into the kernel. Packing every module
# into the initramfs makes boot take minutes and leaves the other devices down.
arch-chroot "$ROOTFS_DIR" dracut --force --no-hostonly --no-kernel \
    --omit "firmware kernel-modules kernel-modules-extra kernel-network-modules bluetooth crypt systemd-cryptsetup dm lvm mdraid multipath nfs nbd iscsi fcoe fips cifs qemu qemu-net hwdb resume qcom-adsp devicetree-firmware" \
    --kver "$KERNVER" \
    "/boot/initramfs-$KERNVER.img"
cp -f "$ROOTFS_DIR/boot/initramfs-$KERNVER.img" "$ROOTFS_DIR/boot/initramfs.img"
INITRAMFS_BYTES="$(stat -c '%s' "$ROOTFS_DIR/boot/initramfs.img")"
echo "Initramfs size: $INITRAMFS_BYTES bytes"
if [ "$INITRAMFS_BYTES" -lt 262144 ]; then
    echo "Dracut initramfs is unexpectedly small" >&2
    exit 1
fi
if [ "$INITRAMFS_BYTES" -gt 67108864 ]; then
    echo "Dracut initramfs is larger than 64 MiB including DSP firmware. Check for unexpected kernel modules." >&2
    exit 1
fi
INITRAMFS="$ROOTFS_DIR/boot/initramfs.img"

# This is the menu that boots the installed system. It lives on the EFI
# partition and on the boot partition. GRUB selects the ext4 volume labeled
# "boot" (single boot) or "linuxboot" (multiboot), then loads /Image, the
# Dracut initramfs, and the board DTB from there. There is no configfile chain.
# Dracut mounts root=LABEL=eos-lapis, and lapis-boot-mount mounts boot=LABEL=...
write_boot_grub_cfg() {
    local out="$1" label="$2" cmdline="$3"
    cat > "$out" <<EOF
search --no-floppy --set=root --label $label
set timeout=15
set timeout_style=menu
set default=0

menuentry 'EndeavourOS' {
  search --no-floppy --set=root --label $label
  linux /Image $cmdline
  devicetree /dtbs/qcom/$DTB_NAME
  initrd /initramfs.img
}
EOF
}

echo "### Creating the boot filesystem..."
truncate -s "${BOOT_SIZE_MB}M" "$OUT/endeavouros_boot.raw"
MKE2FS_DEVICE_SECTSIZE=4096 MKE2FS_DEVICE_PHYS_SECTSIZE=4096 \
    mkfs.ext4 -F -L "$BOOT_LABEL" -b 4096 \
    -O ^64bit,^metadata_csum,^metadata_csum_seed,^orphan_file \
    "$OUT/endeavouros_boot.raw"
mount -o loop "$OUT/endeavouros_boot.raw" "$BOOT_MNT"
cp "$KERNEL" "$BOOT_MNT/Image"
cp "$INITRAMFS" "$BOOT_MNT/initramfs.img"
mkdir -p "$BOOT_MNT/dtbs/qcom" "$BOOT_MNT/grub2"
cp -a "$ROOTFS_DIR/boot/dtbs/qcom/." "$BOOT_MNT/dtbs/qcom/"
printf '%s\n' "$CMDLINE" > "$BOOT_MNT/cmdline.txt"
write_boot_grub_cfg "$BOOT_MNT/grub2/grub.cfg" "$BOOT_LABEL" "$CMDLINE"
umount "$BOOT_MNT"

echo "### Growing the multiboot boot filesystem to 1 GiB..."
cp "$OUT/endeavouros_boot.raw" "$OUT/endeavouros_linuxboot.raw"
truncate -s "${LINUXBOOT_SIZE_MB}M" "$OUT/endeavouros_linuxboot.raw"
e2fsck -f -y "$OUT/endeavouros_linuxboot.raw" || [ "$?" -le 1 ]
resize2fs "$OUT/endeavouros_linuxboot.raw"
# lenovocust keeps LABEL=boot. linuxboot gets its own label and UUID so
# GRUB and lapis-boot-mount cannot open the other partition.
tune2fs -L "$LINUXBOOT_LABEL" -U random "$OUT/endeavouros_linuxboot.raw"
mount -o loop "$OUT/endeavouros_linuxboot.raw" "$BOOT_MNT"
printf '%s\n' "$MULTIBOOT_CMDLINE" > "$BOOT_MNT/cmdline.txt"
write_boot_grub_cfg "$BOOT_MNT/grub2/grub.cfg" "$LINUXBOOT_LABEL" "$MULTIBOOT_CMDLINE"
grep -q "boot=LABEL=${LINUXBOOT_LABEL}" "$BOOT_MNT/grub2/grub.cfg"
grep -q "boot=LABEL=${LINUXBOOT_LABEL}" "$BOOT_MNT/cmdline.txt"
grep -q -- "--label ${LINUXBOOT_LABEL}" "$BOOT_MNT/grub2/grub.cfg"
umount "$BOOT_MNT"

boot_label_now="$(blkid -s LABEL -o value "$OUT/endeavouros_boot.raw")"
linux_label_now="$(blkid -s LABEL -o value "$OUT/endeavouros_linuxboot.raw")"
if [ "$boot_label_now" != "$BOOT_LABEL" ] || [ "$linux_label_now" != "$LINUXBOOT_LABEL" ]; then
    echo "ERROR: boot labels are '$boot_label_now' and '$linux_label_now'" >&2
    exit 1
fi
BOOT_FS_UUID="$(blkid -s UUID -o value "$OUT/endeavouros_boot.raw")"
LINUXBOOT_UUID="$(blkid -s UUID -o value "$OUT/endeavouros_linuxboot.raw")"
if [ -z "$BOOT_FS_UUID" ] || [ -z "$LINUXBOOT_UUID" ] || [ "$LINUXBOOT_UUID" = "$BOOT_FS_UUID" ]; then
    echo "ERROR: linuxboot UUID is not distinct from the lenovocust boot UUID" >&2
    exit 1
fi

echo "### Creating the EFI system partition..."
truncate -s "${ESP_SIZE_MB}M" "$OUT/endeavouros_esp.raw"
# pstoredump is a 128M FAT16 volume with 4096-byte sectors.
mkfs.fat -F 16 -S 4096 -n "$ESP_LABEL" "$OUT/endeavouros_esp.raw"
mount -o loop "$OUT/endeavouros_esp.raw" "$ESP_MNT"
mkdir -p "$ESP_MNT/EFI/BOOT"
cp "$EFI_TEMPLATE/EFI/BOOT/BOOTAA64.EFI" "$ESP_MNT/EFI/BOOT/BOOTAA64.EFI"
write_boot_grub_cfg "$ESP_MNT/EFI/BOOT/grub.cfg" "$BOOT_LABEL" "$CMDLINE"
umount "$ESP_MNT"

cp "$OUT/endeavouros_esp.raw" "$OUT/endeavouros_esp_multiboot.raw"
mount -o loop "$OUT/endeavouros_esp_multiboot.raw" "$ESP_MNT"
write_boot_grub_cfg "$ESP_MNT/EFI/BOOT/grub.cfg" "$LINUXBOOT_LABEL" "$MULTIBOOT_CMDLINE"
grep -q -- "--label ${LINUXBOOT_LABEL}" "$ESP_MNT/EFI/BOOT/grub.cfg"
grep -q "boot=LABEL=${LINUXBOOT_LABEL}" "$ESP_MNT/EFI/BOOT/grub.cfg"
if grep -q -- "--label ${BOOT_LABEL}" "$ESP_MNT/EFI/BOOT/grub.cfg"; then
    echo "ERROR: multiboot ESP still searches for LABEL=${BOOT_LABEL}" >&2
    exit 1
fi
umount "$ESP_MNT"

echo "### Creating the root filesystem image..."
# pacstrap leaves the downloaded .pkg.tar.zst files in the new root. They
# are already compressed, so they inflate du and barely shrink in the zip.
rm -rf "$ROOTFS_DIR/var/cache/pacman/pkg"
install -d -m 0755 "$ROOTFS_DIR/var/cache/pacman/pkg"
rm -f "$ROOTFS_DIR/var/lib/systemd/random-seed" "$ROOTFS_DIR/etc/machine-id"
: > "$ROOTFS_DIR/etc/machine-id"
chmod 0644 "$ROOTFS_DIR/etc/machine-id"
if [ -e "$ROOTFS_DIR/var/lib/dbus/machine-id" ] &&
    [ ! -L "$ROOTFS_DIR/var/lib/dbus/machine-id" ]; then
    rm -f "$ROOTFS_DIR/var/lib/dbus/machine-id"
fi
if [ ! -e "$ROOTFS_DIR/var/lib/dbus/machine-id" ]; then
    mkdir -p "$ROOTFS_DIR/var/lib/dbus"
    ln -s /etc/machine-id "$ROOTFS_DIR/var/lib/dbus/machine-id"
fi
# Same sizing as the pipa image: the file is the installed tree plus a
# little spare room. x-systemd.growfs in fstab grows it to the partition
# on first boot, so the image is not the size of the arch partition.
ROOT_BYTES="$(du -sb "$ROOTFS_DIR" | awk '{print $1}')"
ROOT_MB="$(( ROOT_BYTES / 1024 / 1024 + ROOT_BYTES / 1024 / 1024 / 8 + 512 ))"
echo "Rootfs size: ${ROOT_MB}M"
truncate -s "${ROOT_MB}M" "$OUT/endeavouros_rootfs.raw"
MKE2FS_DEVICE_SECTSIZE=4096 MKE2FS_DEVICE_PHYS_SECTSIZE=4096 \
    mkfs.ext4 -F -L "$ROOTFS_LABEL" -b 4096 "$OUT/endeavouros_rootfs.raw"
mount -o loop "$OUT/endeavouros_rootfs.raw" "$IMAGE_MNT"
rsync -aHAX --exclude '/tmp/*' --exclude '/var/cache/pacman/pkg/*' \
    --exclude '/boot/*' \
    "$ROOTFS_DIR/" "$IMAGE_MNT/"
umount "$IMAGE_MNT"

echo "### Packing the release archive..."
cp "$SILICIUM_IMG" "$OUT/silicium.img"
cp "$VBMETA_IMG" "$OUT/vbmeta_stock.img"
cat > "$OUT/BUILDINFO.txt" <<EOF
desktop=$DE_NAME
date=$DATE
git=$BUILD_GIT_REV
kernel=$KERNVER
hostname=lapis
root_label=$ROOTFS_LABEL
boot_label=$BOOT_LABEL
linuxboot_label=$LINUXBOOT_LABEL
esp_label=$ESP_LABEL
repo=$LAPIS_REPO_URL
cmdline=$CMDLINE
multiboot_cmdline=$MULTIBOOT_CMDLINE
ssh_key=$SSH_KEY_STAMP
packages=${#AVAILABLE[@]}
skipped=${SKIPPED[*]:-none}
EOF

# Shared fastboot checks. Quoted so the generated scripts keep their own
# variables. Neither script switches slots or rewrites the LUN 4 GPT.
FLASH_PREFLIGHT="$(cat <<'EOF'
fastboot_var() {
    local name="$1" line
    line="$(target_fastboot getvar "$name" 2>&1 | tr -d '\r' | sed 's/^(bootloader) //' || true)"
    printf '%s\n' "$line" | awk -v name="$name" 'index($0, name ":") == 1 {
        val = substr($0, length(name) + 2)
        gsub(/[[:space:]]/, "", val)
        print val
        exit
    }'
}

file_size_bytes() {
    local path="$1"
    if [ ! -f "$path" ]; then
        echo "Missing image file: $path" >&2
        exit 1
    fi
    if stat -c '%s' "$path" >/dev/null 2>&1; then
        stat -c '%s' "$path"
    else
        stat -f '%z' "$path"
    fi
}

parse_fastboot_size_bytes() {
    local raw="$1" hex bytes
    raw="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
    case "$raw" in
        ''|0|0x0) return 1 ;;
        0x*) hex="${raw#0x}" ;;
        *) hex="$raw" ;;
    esac
    case "$hex" in
        ''|*[!0-9a-f]*) return 1 ;;
    esac
    bytes="$((16#$hex))"
    if [ "$bytes" -le 0 ]; then
        return 1
    fi
    printf '%d\n' "$bytes"
}

require_partition_fits() {
    local part="$1" image="$2" raw part_bytes img_bytes
    img_bytes="$(file_size_bytes "$image")"
    raw="$(fastboot_var "partition-size:${part}")"
    if ! part_bytes="$(parse_fastboot_size_bytes "$raw")"; then
        echo "Refusing to flash: partition '${part}' was not found (partition-size:${part}='${raw:-missing}')." >&2
        echo "Create '${part}' in the GPT first before running flash-multiboot.sh." >&2
        exit 1
    fi
    if [ "$part_bytes" -lt "$img_bytes" ]; then
        echo "Refusing to flash: '${image}' (${img_bytes} bytes) is larger than partition '${part}' (${part_bytes} bytes)." >&2
        exit 1
    fi
    echo "Verified partition '${part}': ${part_bytes} bytes >= ${img_bytes} bytes (${image})."
}

one_fastboot_device() {
    local devices serial
    devices=$(fastboot devices)
    serial=$(awk '$2 == "fastboot" { print $1 }' <<< "$devices")
    if [[ -z $serial || $serial == *[[:space:]]* || $serial == *'?'* ]]; then
        echo "Expected one identifiable fastboot device." >&2
        exit 1
    fi
    if [[ -n ${target_serial:-} && $target_serial != "$serial" ]]; then
        echo "Fastboot device changed during preflight." >&2
        exit 1
    fi
    target_serial=$serial
}

target_fastboot() {
    fastboot -s "${target_serial:?missing fastboot serial}" "$@"
}

require_product() {
    local product
    product="$(fastboot_var product)"
    if [ "$product" != "lapis" ]; then
        echo "Refusing to flash: product is '${product:-unknown}', expected lapis." >&2
        exit 1
    fi
}

require_slot_a() {
    local slot
    slot="$(fastboot_var current-slot)"
    initial_slot=$slot
    if [ "$slot" != "a" ]; then
        echo "Refusing to flash: current-slot is '${slot:-unknown}', not a." >&2
        echo "This script writes userdata and does not switch slots." >&2
        echo "On slot B that would replace Android data while the tablet still boots Android." >&2
        exit 1
    fi
}

require_known_slot() {
    local slot
    slot="$(fastboot_var current-slot)"
    initial_slot=$slot
    case "$slot" in
        a|b)
            echo "current-slot is ${slot}."
            ;;
        *)
            echo "Refusing to flash: current-slot is '${slot:-unknown}'." >&2
            exit 1
            ;;
    esac
}

verify_sums() {
    if [ ! -f SHA256SUMS ]; then
        if [ "${SKIP_SHA256:-0}" = 1 ]; then
            echo "WARNING: SHA256SUMS is not present; continuing because SKIP_SHA256=1." >&2
            return 0
        fi
        echo "Refusing to flash: SHA256SUMS is missing (set SKIP_SHA256=1 to override)." >&2
        exit 1
    fi
    sha256sum -c SHA256SUMS
}

# Older multiboot images labeled linuxboot as boot. Single-boot lenovocust
# still uses LABEL=boot, so warn if linuxboot is present and could still carry
# an old boot label.
refuse_boot_label_collision() {
    local other="$1" size answer
    size="$(fastboot_var "partition-size:${other}")"
    case "$size" in
        ''|0|0x0|0x00000000|0x0000000000000000) return 0 ;;
    esac
    echo "${other} is present. Single-boot lenovocust is labeled boot, and ${other} is not rewritten." >&2
    echo "If an older install left ${other} labeled boot, GRUB and lapis-boot-mount can open the wrong partition." >&2
    echo "Confirm ${other} is labeled linuxboot (or bootold) before rebooting." >&2
    read -r -p "Type ${other} to confirm it is not labeled boot: " answer
    if [ "$answer" != "$other" ]; then
        echo "Cancelled." >&2
        exit 1
    fi
}
EOF
)"

cat > "$OUT/flash.sh" <<EOF
#!/usr/bin/env bash
# Single boot. The root image replaces userdata.
# The boot filesystem goes to the stock lenovocust volume, not linuxboot.
# Verification flags are written only on vbmeta_a. dtbo_b and slot B stay.
# This script does not switch slots.
set -euo pipefail
cd "\$(dirname "\$0")"

${FLASH_PREFLIGHT}

one_fastboot_device
require_product
require_slot_a
verify_sums
refuse_boot_label_collision linuxboot
require_partition_fits vbmeta_a vbmeta_stock.img
require_partition_fits boot_a silicium.img
require_partition_fits pstoredump endeavouros_esp.raw
require_partition_fits lenovocust endeavouros_boot.raw
require_partition_fits userdata endeavouros_rootfs.raw

echo "Lenovo Yoga Tab Plus (lapis) — single boot"
echo "  silicium.img           -> boot_a"
echo "  endeavouros_esp.raw    -> pstoredump"
echo "  endeavouros_boot.raw   -> lenovocust"
echo "  endeavouros_rootfs.raw -> userdata"
echo "  erase dtbo_a"
echo "  vbmeta_stock.img       -> vbmeta_a, verity and verification off"
echo
echo "Slot B, dtbo_b, vbmeta_b, and linuxboot are not written."
read -r -p "Type yes to flash: " answer
[ "\$answer" = "yes" ] || { echo "Cancelled."; exit 1; }

one_fastboot_device
require_product
[[ \$(fastboot_var current-slot) == "\$initial_slot" ]] || { echo "Slot changed" >&2; exit 1; }
target_fastboot flash boot_a silicium.img
target_fastboot flash pstoredump endeavouros_esp.raw
target_fastboot flash lenovocust endeavouros_boot.raw
target_fastboot flash userdata endeavouros_rootfs.raw
target_fastboot erase dtbo_a
target_fastboot --disable-verity --disable-verification flash vbmeta_a vbmeta_stock.img
EOF

cat > "$OUT/flash-multiboot.sh" <<EOF
#!/usr/bin/env bash
# Multiboot. The root image goes to LINUX_NAME from sgdisk -c.
# userdata is not written. The boot filesystem goes to linuxboot.
# This script does not switch slots.
set -euo pipefail
cd "\$(dirname "\$0")"

${FLASH_PREFLIGHT}

read -r -p "Rootfs partition name (LINUX_NAME): " ROOT_PART
[ -n "\$ROOT_PART" ] || { echo "A partition name is required." >&2; exit 1; }
case "\$ROOT_PART" in
    *[!a-z0-9_]*)
        echo "Use a short lowercase name." >&2
        exit 1
        ;;
    userdata|linuxboot|lenovocust|pstoredump|boot|boot_a|boot_b|dtbo|dtbo_a|dtbo_b|vbmeta|vbmeta_a|vbmeta_b|vbmeta_system|vbmeta_system_a|vbmeta_system_b|persist|fsg|fsc|modemst1|modemst2|metadata|super|xbl|xbl_a|xbl_b|abl|abl_a|abl_b|\\
vendor_boot*|init_boot*|recovery*|misc|tz*|hyp*|aop*|uefi*|keymaster*|devcfg*|modem*|dsp*|frp|ddr|devinfo|logfs|splash)
        echo "\$ROOT_PART is not a Linux rootfs target." >&2
        exit 1
        ;;
esac

one_fastboot_device
require_product
require_known_slot
verify_sums
require_partition_fits vbmeta_a vbmeta_stock.img
require_partition_fits boot_a silicium.img
require_partition_fits pstoredump endeavouros_esp_multiboot.raw
require_partition_fits linuxboot endeavouros_linuxboot.raw
require_partition_fits "\$ROOT_PART" endeavouros_rootfs.raw

echo
echo "Lenovo Yoga Tab Plus (lapis) — multiboot"
echo "  silicium.img                -> boot_a"
echo "  endeavouros_esp_multiboot.raw -> pstoredump"
echo "  endeavouros_linuxboot.raw   -> linuxboot"
echo "  endeavouros_rootfs.raw      -> \$ROOT_PART"
echo "  erase dtbo_a"
echo "  vbmeta_stock.img            -> vbmeta_a, verity and verification off"
echo
echo "userdata is not written. Slot B, dtbo_b, vbmeta_b, and lenovocust are not written."
read -r -p "Type yes to flash: " answer
[ "\$answer" = "yes" ] || { echo "Cancelled."; exit 1; }

one_fastboot_device
require_product
[[ \$(fastboot_var current-slot) == "\$initial_slot" ]] || { echo "Slot changed" >&2; exit 1; }
target_fastboot flash boot_a silicium.img
target_fastboot flash pstoredump endeavouros_esp_multiboot.raw
target_fastboot flash linuxboot endeavouros_linuxboot.raw
target_fastboot flash "\$ROOT_PART" endeavouros_rootfs.raw
target_fastboot erase dtbo_a
target_fastboot --disable-verity --disable-verification flash vbmeta_a vbmeta_stock.img
EOF
chmod +x "$OUT/flash.sh" "$OUT/flash-multiboot.sh"

(
    cd "$OUT"
    sha256sum \
        silicium.img \
        vbmeta_stock.img \
        endeavouros_esp.raw \
        endeavouros_esp_multiboot.raw \
        endeavouros_boot.raw \
        endeavouros_linuxboot.raw \
        endeavouros_rootfs.raw \
        flash.sh \
        flash-multiboot.sh \
        BUILDINFO.txt > SHA256SUMS
)
zip -j "$OUT.zip" "$OUT"/*
echo "Wrote $OUT.zip"
