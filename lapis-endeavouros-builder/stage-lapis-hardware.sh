#!/bin/bash
# Install the pieces the package repo does not ship.
#
# linux-lapis supplies the kernel, the modules, and the DTB. The qrtr and
# hexagonrpc packages supply the sensor daemons. ath12k needs the tb520fu
# firmware directory and the generic board file. Sensors also need the SSC
# file root.
set -euo pipefail

ROOTFS="${1:?rootfs directory}"
PORT="${LAPIS_PORT_TREE:-/port}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

FIRMWARE_RAW="${FIRMWARE_RAW:-$PORT/downstream/firmware_raw}"
ATH12K_BOARD="${ATH12K_BOARD:-$PORT/initramfs_build/mini_stage/lib/wlan-sets/bdf/generic.bin}"

# Public images leave this unset. A local maintainer build sets it to 1.
case "${LAPIS_INSTALL_SSH_KEY:-}" in
    1|yes|YES|true|TRUE|Yes) INSTALL_SSH_KEY=1 ;;
    *) INSTALL_SSH_KEY=0 ;;
esac
if [ "$INSTALL_SSH_KEY" -eq 1 ] && [ -z "${SSH_PUBKEY:-}" ]; then
    echo "LAPIS_INSTALL_SSH_KEY=1 requires SSH_PUBKEY" >&2
    exit 1
fi

require() {
    if [ ! -e "$1" ]; then
        echo "missing $2: $1" >&2
        exit 1
    fi
}

require_firmware() {
    local rel="$1"
    local label="$2"
    local base="$ROOTFS/usr/lib/firmware/$rel"
    if [ -f "$base" ] || [ -f "${base}.xz" ] || [ -f "${base}.zst" ]; then
        return 0
    fi
    echo "missing ${label}: ${base}" >&2
    exit 1
}

require "$FIRMWARE_RAW/dsp/adsp" "ADSP sensor libraries"
require "$FIRMWARE_RAW/vendor/etc_sensors/config" "sensor config"
require "$FIRMWARE_RAW/vendor/etc_sensors/sns_reg_config" "sensor registry config"
require "$FIRMWARE_RAW/persist_cal/sensors/registry/sns_reg_version" "sensor calibration"
require "$ATH12K_BOARD" "generic ath12k board file"
if [ "$INSTALL_SSH_KEY" -eq 1 ]; then
    require "$SSH_PUBKEY" "USB ssh public key"
fi

echo "### Installing the ath12k board file..."
mkdir -p "$ROOTFS/usr/lib/lapis"
install -m 644 "$ATH12K_BOARD" "$ROOTFS/usr/lib/lapis/ath12k-board.bin"
install -m 755 "$SCRIPT_DIR/stage-ath12k.sh" "$ROOTFS/usr/lib/lapis/stage-ath12k.sh"
install -m 755 "$SCRIPT_DIR/restore-port-binaries.sh" "$ROOTFS/usr/lib/lapis/restore-port-binaries.sh"
"$SCRIPT_DIR/stage-ath12k.sh" "$ROOTFS"

mkdir -p "$ROOTFS/usr/share/libalpm/hooks"
cat > "$ROOTFS/usr/share/libalpm/hooks/lapis-port-files.hook" <<'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = linux-firmware
Target = linux-firmware-atheros
Target = linux-firmware-qcom

[Action]
Description = Restore the TB520FU ath12k board-file layout
When = PostTransaction
Exec = /usr/lib/lapis/restore-port-binaries.sh
EOF

echo "### Installing the sensor file root..."
SENSOR="$ROOTFS/var/lib/lapis-ssc/root"
rm -rf "$SENSOR"
mkdir -p "$SENSOR/dsp" "$SENSOR/sensors/persist" "$SENSOR/socinfo"
cp -a "$FIRMWARE_RAW/dsp/adsp" "$SENSOR/dsp/adsp"
cp -a "$FIRMWARE_RAW/vendor/etc_sensors/config" "$SENSOR/sensors/config"
install -m 644 "$FIRMWARE_RAW/vendor/etc_sensors/sns_reg_config" \
    "$SENSOR/sensors/sns_reg.conf"
cp -a "$FIRMWARE_RAW/persist_cal/sensors/registry" "$SENSOR/sensors/persist/registry"
printf 'QRD\n' > "$SENSOR/socinfo/hw_platform"
printf 'QRD\n' > "$SENSOR/socinfo/platform_subtype"
printf '0\n' > "$SENSOR/socinfo/platform_subtype_id"
printf '65536\n' > "$SENSOR/socinfo/platform_version"
printf '577\n' > "$SENSOR/socinfo/soc_id"
printf '2.0\n' > "$SENSOR/socinfo/revision"
mkdir -p "$SENSOR/data/vendor/aplogd" \
    "$SENSOR/vendor/etc/sensors" \
    "$SENSOR/mnt/vendor/persist"
: > "$SENSOR/data/vendor/aplogd/log.txt"
ln -s ../../../sensors/config "$SENSOR/vendor/etc/sensors/config"
ln -s ../../../sensors/sns_reg.conf "$SENSOR/vendor/etc/sensors/sns_reg_config"
ln -s ../../../sensors/persist "$SENSOR/mnt/vendor/persist/sensors"
if [ ! -d "$SENSOR/sensors/persist/registry/registry" ]; then
    echo "sensor registry is missing the nested registry directory" >&2
    exit 1
fi
require "$SENSOR/dsp/adsp/sns_tppe.so" "ADSP sensor library sns_tppe.so"

echo "### Checking panel and DSP firmware..."
require_firmware novatek/novatek_ts_tianma_fw.bin "Tianma touch firmware"
require_firmware novatek/novatek_ts_boe_fw.bin "BOE touch firmware"
require_firmware qcom/sm8650/lenovo/tb520fu/adsp.mbn "ADSP firmware"
require_firmware qcom/sm8650/lenovo/tb520fu/cdsp.mbn "CDSP firmware"

# mark-boot-successful.service ships in lapis-utils and is enabled there.
if [ "$INSTALL_SSH_KEY" -eq 1 ]; then
    echo "### Installing the maintainer SSH key..."
    install -Dm600 "$SSH_PUBKEY" "$ROOTFS/root/.ssh/authorized_keys"
    chmod 700 "$ROOTFS/root/.ssh"
fi

echo "Staged Wi-Fi firmware and sensors"
