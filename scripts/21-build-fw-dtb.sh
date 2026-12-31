#!/usr/bin/env bash
# Build the DTB we ship, starting from the firmware's own (known-good on
# hardware) board description and applying only the deltas this project needs.
#
# Why the firmware DTB and not mainline qcs6490-radxa-dragon-q6a.dts?
#   Firmware 260916's embedded DTB is what Radxa validated on this board: the
#   HDMI bridge (radxa,ra620), USB3/DP combo PHY wiring, 260916 reserved-memory
#   carveouts and remoteproc layout. The decompiled DTS recompiles
#   byte-identical, so our deltas are the ONLY difference from what UEFI hands
#   over. We ship it explicitly (a `devicetree` line in the boot entry) rather
#   than relying on the firmware's copy, because the deltas below are needed
#   for FastRPC and the firmware copy can't be changed.
#
# The deltas live in patches/fw-dts/*.patch and are applied with `patch -p1`
# against work/fw-dtbs/<name>.dts. Re-runs are idempotent (--forward).
set -euo pipefail
source "$(dirname "$0")/common.sh"

need dtc; need patch

# Extracted from the 260916 XBL (LZMA stream at 0x229b18); index 4 = Q6A v7.0.
FW_DTS="${FW_DTS:-$WORK/fw-dtbs/fw260916_xbl.elf_4.dts}"
FW_DTB="${FW_DTB:-$WORK/fw-dtbs/fw260916_xbl.elf_4.dtb}"
[ -f "$FW_DTS" ] || die "firmware DTS not found: $FW_DTS"
[ -f "$FW_DTB" ] || die "firmware DTB not found: $FW_DTB"

DTS_DIR="$SRC/arch/arm64/boot/dts/qcom"
OUT_DTS="$DTS_DIR/qcs6490-radxa-dragon-q6a.dts"
OUT_DTB="$DTS_DIR/qcs6490-radxa-dragon-q6a.dtb"
PATCH_DIR="$ROOT/patches/fw-dts"

log "verifying firmware DTB round-trips (so our deltas are the only change)"
RT="$(mktemp --suffix=.dtb)"
dtc -I dts -O dtb -o "$RT" "$FW_DTS" 2>/dev/null
cmp -s "$RT" "$FW_DTB" || die "firmware DTS does not round-trip to its DTB; refusing to build on it"
rm -f "$RT"

log "installing firmware DTS as our board DTS"
mkdir -p "$DTS_DIR"
cp "$FW_DTS" "$OUT_DTS"

if compgen -G "$PATCH_DIR/*.patch" > /dev/null; then
  for p in "$PATCH_DIR"/*.patch; do
    log "applying firmware-DTS patch $(basename "$p")"
    patch -d "$SRC" -p1 --forward --silent < "$p" \
      || die "failed to apply $(basename "$p")"
  done
else
  die "no patches in $PATCH_DIR -- then we would be shipping the firmware DTB verbatim; drop the devicetree line instead"
fi

log "compiling DTB"
dtc -I dts -O dtb -o "$OUT_DTB" "$OUT_DTS" 2>/dev/null
[ -s "$OUT_DTB" ] || die "DTB was not produced"
log "DTB: $OUT_DTB ($(stat -c%s "$OUT_DTB") bytes)"
