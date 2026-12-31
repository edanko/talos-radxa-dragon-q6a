#!/usr/bin/env bash
# Build qcs6490-radxa-dragon-q6a.dtb from Radxa's 6.18.x board DTS.
#
# PROFILE=6.18 (default): mainline only gained qcs6490-radxa-dragon-q6a.dts in
# v6.19, while the Talos v1.14 kernel is 6.18.65. Radxa's linux-6.18.2 tree
# carries the board DTS for exactly that kernel generation; it includes the
# same sc7280.dtsi that mainline 6.18.65 ships, so it compiles against our
# tree unchanged.
#
# PROFILE=7x: DTS_SOURCE=firmware -- this stage delegates to
# 21-build-fw-dtb.sh, which builds from firmware 260916's DTB with
# patches/fw-dts/ (the FastRPC remote-heap fix) on top.
#
# The `mainline` branch below is kept as an override (DTS_SOURCE=mainline) for
# experimenting with the kernel tree's own board DTS. It lacks the firmware's
# FastRPC wiring and the HDMI bridge; do not use it to chase boot failures --
# the DTB was never the boot problem (the real cause was Talos init dying on an
# efivarfs mount; see docs/DEBUG-BLACK-SCREEN.md). Get a UART log first.
set -euo pipefail
source "$(dirname "$0")/common.sh"

# Profile 7x builds from the firmware DTB; that has its own stage.
if [ "$DTS_SOURCE" = "firmware" ]; then
  log "DTS_SOURCE=firmware -> delegating to 21-build-fw-dtb.sh"
  exec "$(dirname "$0")/21-build-fw-dtb.sh"
fi

need curl; need make
[ -f "$SRC/Makefile" ] || die "kernel source not found; run 10-build-kernel.sh first"

DTS_DIR="$SRC/arch/arm64/boot/dts/qcom"
DTS="$DTS_DIR/qcs6490-radxa-dragon-q6a.dts"

if [ "$DTS_SOURCE" = "mainline" ]; then
  log "using mainline board DTS from the kernel tree"
  [ -f "$DTS" ] || die "mainline DTS not found: $DTS (kernel too old?)"
else
  log "fetching Radxa board DTS (${RADXA_KERNEL_REF})"
  curl -fsSL -o "$DTS" "$RADXA_DTS_URL"
fi

# Optional local DTS patches, for genuine board changes (GPIO keys, panel
# wiring, lane config) -- NOT for boot debugging. Applied after the pristine DTS
# is in place so they are never overwritten; --forward makes re-runs idempotent.
if compgen -G "$ROOT/patches/dts/*.patch" > /dev/null; then
  for p in "$ROOT"/patches/dts/*.patch; do
    log "applying DTS patch $(basename "$p")"
    patch -d "$SRC" -p1 --forward --silent < "$p" \
      || die "failed to apply DTS patch $(basename "$p")"
  done
else
  log "no DTS patches in patches/dts/ (pristine board DTS)"
fi

log "registering DTB in the qcom Makefile"
python3 - "$DTS_DIR/Makefile" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
if 'qcs6490-radxa-dragon-q6a.dtb' not in s:
    lines = s.split('\n')
    out = []
    for line in lines:
        out.append(line)
        if 'qcs6490-rb3gen2.dtb' in line and 'radxa-dragon' not in line:
            out.append('dtb-$(CONFIG_ARCH_QCOM) += qcs6490-radxa-dragon-q6a.dtb')
    open(p, 'w').write('\n'.join(out))
PY

log "building DTB"
make -C "$SRC" ARCH=arm64 LLVM=1 qcom/qcs6490-radxa-dragon-q6a.dtb

DTB="$SRC/arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dtb"
[ -f "$DTB" ] || die "DTB was not produced"
log "DTB: $DTB ($(stat -c%s "$DTB") bytes)"
