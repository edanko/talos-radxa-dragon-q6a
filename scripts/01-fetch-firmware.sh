#!/usr/bin/env bash
# Fetch the Qualcomm QCS6490 firmware blobs used by the Q6A from the upstream
# linux-firmware tree.
#
# The board device tree asks for these exact paths:
#   qcom/qcs6490/radxa/dragon-q6a/adsp.mbn   (ADSP / audio + sensor DSP)
#   qcom/qcs6490/radxa/dragon-q6a/cdsp.mbn   (CDSP / compute DSP, NPU backend)
# and the Adreno GPU needs the zap shader and GMU/SQE firmware.
set -euo pipefail
source "$(dirname "$0")/common.sh"

need curl
mkdir -p "$WORK/firmware-dl"

LINUX_FIRMWARE_URL="${LINUX_FIRMWARE_URL:-https://gitlab.com/kernel-firmware/linux-firmware/-/raw/main}"

FILES=(
  # GENI/QUP firmware: required by the Qualcomm GENI serial driver that provides
  # the ttyMSM0 console (referenced by &qupv3_id_0 / &qupv3_id_1 in the DTS).
  qcom/qcm6490/qupv3fw.elf
  qcom/qcs6490/a660_zap.mbn
  # ADSP/CDSP: two path sets exist in upstream linux-firmware. The board-specific
  # one under qcs6490/radxa/dragon-q6a/ is what the Radxa (6.18) DTS asks for and
  # is newer; mainline (7.x) asks for qcom/qcs6490/cdsp.mbn.
  qcom/qcm6490/cdsp.mbn
  qcom/qcs6490/cdsp.mbn
  qcom/qcs6490/radxa/dragon-q6a/adsp.mbn
  qcom/qcs6490/radxa/dragon-q6a/adspr.jsn
  qcom/qcs6490/radxa/dragon-q6a/adspua.jsn
  qcom/qcs6490/radxa/dragon-q6a/cdsp.mbn
  qcom/qcs6490/radxa/dragon-q6a/cdspr.jsn
  qcom/qcm6490/a660_zap.mbn
  qcom/a660_gmu.bin
  qcom/a660_sqe.fw
  # Realtek RTL8168h PCIe NIC. Without it the driver logs "Unable to load
  # firmware rtl_nic/rtl8168h-2.fw" and falls back to the ROM blob, which
  # works but is older and lacks some fixes.
  rtl_nic/rtl8168h-2.fw
)

for f in "${FILES[@]}"; do
  out="$WORK/firmware-dl/$f"
  if [ -s "$out" ]; then
    log "have $f"
    continue
  fi
  log "fetching $f"
  mkdir -p "$(dirname "$out")"
  # Some entries in linux-firmware are git symlinks (e.g. qcom/qcs6490/*.mbn ->
  # ../qcm6490/*.mbn) and raw download 404s for those. Resolve them locally the
  # same way the symlink does.
  if ! curl -fSL --retry 3 ${HTTP_PROXY:+--proxy "$HTTP_PROXY"} -o "$out" \
        "$LINUX_FIRMWARE_URL/$f"; then
    case "$f" in
      qcom/qcs6490/*)
        real="$WORK/firmware-dl/qcom/qcm6490/${f##*/}"
        [ -s "$real" ] || die "failed to download $f and no local fallback $real"
        cp -f "$real" "$out"
        log "resolved symlink-ish $f from $real"
        ;;
      *) die "failed to download $f" ;;
    esac
  fi
done

log "firmware checksums:"
( cd "$WORK/firmware-dl" && find . -type f | sort | xargs sha256sum )
