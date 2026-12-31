#!/usr/bin/env bash
# Build the final bootable Q6A image WITH the NPU/DSP system extension baked in.
#
# Why two stages:
#
#   Talos bakes system extensions into the *initramfs* at image-build time
#   (pkg/imager/extensions/rebuild.go appends each extension squashfs to the
#   initramfs, and for kernel-module extensions it also merges the modules and
#   regenerates modules.dep -- internal/pkg/extensions/kernel_modules.go).
#
#   The stock Talos `metal` output is a UKI, which embeds Talos' own kernel.
#   We need OUR kernel (carrying the efivars mountpoint fix that lets Talos
#   init survive this firmware, see patches/kernel/) so we let the imager do
#   the extension work, harvest the resulting initramfs out of the UKI, and
#   assemble our own plain systemd-boot image around our vmlinuz.efi.
#
# Device tree: SHIPPED, from firmware 260916's own DTB plus our fix.
#   Firmware's DTB is the description Radxa validated (HDMI bridge, 260916
#   carveouts, remoteproc wiring), but it lacks the FastRPC remote-heap wiring
#   that CDSP needs to create sessions. 21-build-fw-dtb.sh rebuilds it from the
#   decompiled firmware DTS (byte-identical round-trip) with patches/fw-dts/ on
#   top, and the boot entries load it via a `devicetree` line so it replaces
#   the firmware's copy. The `talos-fwdtb` entry deliberately has NO
#   `devicetree` line, to boot the untouched firmware DTB as a fallback.
#   See docs/DEBUG-BLACK-SCREEN.md -- the DTB was never the boot problem.
set -euo pipefail
source "$(dirname "$0")/common.sh"

need docker; need zstd; need python3; need llvm-objcopy; need mcopy; need mdel; need mmd

EXT_IMAGE="${EXT_IMAGE:-127.0.0.1:5005/siderolabs/qcs6490-npu-dsp:0.1.0}"

DOCKER_CONFIG="${DOCKER_CONFIG:-/tmp/docker-anon}"
export DOCKER_CONFIG

VMLINUZ="$SRC/arch/arm64/boot/vmlinuz.efi"
DTB="$SRC/arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dtb"

[ -f "$VMLINUZ" ] || die "missing $VMLINUZ"
[ -f "$DTB" ]     || die "missing $DTB"

mkdir -p "$WORK/image" "$OUT" "$WORK/extension-stage"

# --- 1. Let the imager build a UKI that already contains the extensions -----
log "running imager with system extension $EXT_IMAGE"
rm -rf "$WORK/extension-stage/out"
mkdir -p "$WORK/extension-stage/out"

docker run --rm --network host \
  -v "$WORK/extension-stage/out:/out" \
  "$IMAGER_IMAGE" \
  metal --arch arm64 --output /out --insecure \
  --system-extension-image "$EXT_IMAGE"

# the `metal` profile outputs zstd-compressed raw
UKI_ZST="$WORK/extension-stage/out/metal-arm64.raw.zst"
UKI_RAW="$WORK/extension-stage/out/metal-arm64.raw"
[ -f "$UKI_ZST" ] || die "imager did not produce metal-arm64.raw.zst"
zstd -d -f -q "$UKI_ZST" -o "$UKI_RAW"

# --- 2. Harvest the extension-augmented initramfs out of the UKI -----------
log "extracting the extension-augmented initramfs from the UKI"
ESP="$WORK/image/esp-uki.img"
python3 - "$UKI_RAW" "$ESP" <<'PY'
import struct, sys
img, out = sys.argv[1], sys.argv[2]
f = open(img, 'rb'); f.seek(512); h = f.read(92)
assert h[:8] == b'EFI PART'
entries_lba, = struct.unpack('<Q', h[72:80])
n, sz = struct.unpack('<II', h[80:88])
f.seek(entries_lba * 512); e = f.read(sz)
first, last = struct.unpack('<QQ', e[32:48])
off, size = first * 512, (last - first + 1) * 512
f.seek(off)
open(out, 'wb').write(f.read(size))
print(f"ESP offset={off} size={size}")
PY

UKI="$WORK/extension-stage/out/talos.efi"
rm -f "$UKI"
mcopy -i "$ESP" "::/EFI/Linux/Talos-${TALOS_VERSION}.efi" "$UKI"

INITRAMFS="$WORK/extension-stage/initramfs-with-ext.xz"
llvm-objcopy --dump-section .initrd="$INITRAMFS" "$UKI"
[ -s "$INITRAMFS" ] || die "failed to extract initramfs from UKI"
log "initramfs with extensions: $(stat -c%s "$INITRAMFS") bytes"

# --- 3. Assemble our own plain systemd-boot image --------------------------
log "assembling plain systemd-boot disk image"
BASE="$WORK/image/base-metal-arm64${VARIANT}.raw"
[ -f "$DL/${TALOS_VERSION}-$TALOS_METAL_RAW" ] || curl -fL --retry 3 -o "$DL/${TALOS_VERSION}-$TALOS_METAL_RAW" \
  "$TALOS_RELEASE/$TALOS_METAL_RAW"
zstd -d -f -q "$DL/${TALOS_VERSION}-$TALOS_METAL_RAW" -o "$BASE"

RAW="$WORK/image/metal-arm64-q6a-npu${VARIANT}.raw"
cp -f "$BASE" "$RAW"

python3 - "$RAW" "$ESP" <<'PY'
import struct, sys
img, out = sys.argv[1], sys.argv[2]
f = open(img, 'rb'); f.seek(512); h = f.read(92)
entries_lba, = struct.unpack('<Q', h[72:80])
n, sz = struct.unpack('<II', h[80:88])
f.seek(entries_lba * 512); e = f.read(sz)
first, last = struct.unpack('<QQ', e[32:48])
off, size = first * 512, (last - first + 1) * 512
f.seek(off)
open(out, 'wb').write(f.read(size))
PY

log "installing kernel / initramfs / DTB / boot entry"
mdel -i "$ESP" ::/EFI/Linux/*.efi 2>/dev/null || true
mcopy -i "$ESP" -o "$VMLINUZ"   ::/vmlinuz
mcopy -i "$ESP" -o "$INITRAMFS"  ::/initramfs.xz
mcopy -i "$ESP" -o "$DTB"        ::/qcs6490-radxa-dragon-q6a.dtb
mmd   -i "$ESP" ::/loader/entries 2>/dev/null || true
# install every loader entry we maintain (normal + debug variants)
for e in "$ROOT"/config/esp/entries/*.conf; do
  mcopy -i "$ESP" -o "$e" "::/loader/entries/$(basename "$e")"
done
mcopy -i "$ESP" -o "$ROOT/config/esp/loader.conf" ::/loader/loader.conf

log "writing ESP back into the disk image"
python3 - "$RAW" "$ESP" <<'PY'
import struct, sys
img, esp = sys.argv[1], sys.argv[2]
f = open(img, 'r+b'); f.seek(512); h = f.read(92)
entries_lba, = struct.unpack('<Q', h[72:80])
n, sz = struct.unpack('<II', h[80:88])
f.seek(entries_lba * 512); e = f.read(sz)
first, last = struct.unpack('<QQ', e[32:48])
off, size = first * 512, (last - first + 1) * 512
data = open(esp, 'rb').read()
assert len(data) <= size, (len(data), size)
f.seek(off); f.write(data); f.write(b'\x00' * (size - len(data)))
f.close()
PY

log "compressing"
zstd -T0 -19 -f -q "$RAW" -o "$OUT/metal-arm64-q6a-npu${VARIANT}.raw.zst"
cp -f "$RAW" "$OUT/metal-arm64-q6a-npu${VARIANT}.raw"

log "checksums"
# regenerate for every image in dist so repeated builds do not accumulate entries
( cd "$OUT" && sha256sum metal-arm64*.raw metal-arm64*.raw.zst | sort -k2 > SHA256SUMS )

log "done"
ls -la "$OUT"
