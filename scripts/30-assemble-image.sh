#!/usr/bin/env bash
# Assemble the bootable Radxa Dragon Q6A Talos image.
#
# Design:
#   * GPT layout (EFI + META) is taken verbatim from the selected profile's
#     official Talos metal-arm64 disk image, so the disk shape stays Talos-native.
#   * The official Unified Kernel Image (UKI) is replaced by a plain
#     systemd-boot loader entry (linux + initrd + devicetree + options).
#     This is required because the Q6A UEFI firmware only gained reliable
#     systemd-stub/UKI support in the 260916 firmware, while systemd-boot Type
#     #1 entries with an explicit devicetree work on the older 260120 firmware
#     too (this is also how the TrailCurrentGodwit port boots the board).
#   * The kernel is our QCS6490-enabled build; the initramfs is Talos's own
#     (it carries the full Talos rootfs squashfs).
#   * module.sig_enforce=1 is intentionally NOT passed, because it is a
#     non-bypassable bool_enable_only parameter and our kernel does not carry
#     Sidero's module signing key.
set -euo pipefail
source "$(dirname "$0")/common.sh"

need curl; need zstd; need python3; need mcopy; need mdel; need mmd

VMLINUZ="$SRC/arch/arm64/boot/vmlinuz.efi"
DTB="$SRC/arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dtb"
[ -f "$VMLINUZ" ] || die "missing $VMLINUZ (run 10-build-kernel.sh)"
[ -f "$DTB" ]     || die "missing $DTB (run 20-build-dtb.sh)"

mkdir -p "$DL" "$WORK/image" "$OUT"

log "fetching official Talos ${TALOS_VERSION} assets"
[ -f "$DL/${TALOS_VERSION}-$TALOS_METAL_RAW" ] || curl -fL --retry 3 -o "$DL/${TALOS_VERSION}-$TALOS_METAL_RAW" \
  "$TALOS_RELEASE/$TALOS_METAL_RAW"
[ -f "$DL/${TALOS_VERSION}-$TALOS_INITRAMFS" ] || curl -fL --retry 3 -o "$DL/${TALOS_VERSION}-$TALOS_INITRAMFS" \
  "$TALOS_RELEASE/$TALOS_INITRAMFS"

BASE="$WORK/image/base-metal-arm64${VARIANT}.raw"
log "decompressing official Talos disk image"
zstd -d -f -q "$DL/${TALOS_VERSION}-$TALOS_METAL_RAW" -o "$BASE"

RAW="$WORK/image/metal-arm64-q6a${VARIANT}.raw"
cp -f "$BASE" "$RAW"

log "extracting ESP from the Talos disk image"
ESP="$WORK/image/esp.img"
python3 - "$RAW" "$ESP" <<'PY'
import struct, sys
img, out = sys.argv[1], sys.argv[2]
f = open(img, 'rb'); f.seek(512); h = f.read(92)
assert h[:8] == b'EFI PART', 'not a GPT disk'
entries_lba, = struct.unpack('<Q', h[72:80])
n, sz = struct.unpack('<II', h[80:88])
f.seek(entries_lba * 512); e = f.read(sz)
first, last = struct.unpack('<QQ', e[32:48])
off, size = first * 512, (last - first + 1) * 512
f.seek(off)
open(out, 'wb').write(f.read(size))
print(f"ESP offset={off} size={size}")
PY

log "installing kernel / initramfs / DTB / boot entry into the ESP"
mdel -i "$ESP" ::/EFI/Linux/*.efi 2>/dev/null || true
mcopy -i "$ESP" -o "$VMLINUZ"  ::/vmlinuz
mcopy -i "$ESP" -o "$DL/${TALOS_VERSION}-$TALOS_INITRAMFS" ::/initramfs.xz
mcopy -i "$ESP" -o "$DTB" ::/qcs6490-radxa-dragon-q6a.dtb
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
assert len(data) <= size
f.seek(off); f.write(data); f.write(b'\x00' * (size - len(data)))
f.close()
print(f"wrote {len(data)} bytes of ESP at {off}")
PY

log "compressing final image"
zstd -T0 -19 -f -q "$RAW" -o "$OUT/metal-arm64-q6a${VARIANT}.raw.zst"
cp -f "$RAW" "$OUT/metal-arm64-q6a${VARIANT}.raw"

log "writing checksums"
( cd "$OUT" && sha256sum metal-arm64*.raw metal-arm64*.raw.zst | sort -k2 > SHA256SUMS )

log "done:"
ls -la "$OUT"
cat "$OUT/SHA256SUMS"
