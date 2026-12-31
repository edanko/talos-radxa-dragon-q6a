#!/usr/bin/env bash
# Flash a built disk image to a block device and verify it.
#
#   sudo ./scripts/90-flash-device.sh /dev/sdX [--yes]
#   sudo ./scripts/90-flash-device.sh /dev/sdX --expect-serial S5MJNX0R100360
#
# This writes the raw GPT image exactly as built: EFI (systemd-boot + our
# kernel, initramfs and DTB) + META. It is the only install path this project
# has -- there is no installer image, because Talos's installer writes a UKI
# rather than the plain systemd-boot layout this board needs.
#
# Safety: refuses a device that is mounted, holds the running root filesystem,
# or is smaller than the image. With --expect-serial it also refuses a device
# whose serial differs, so a wrong-but-empty disk cannot be overwritten.
set -euo pipefail
source "$(dirname "$0")/common.sh"

need lsblk; need sha256sum; need dd; need blockdev

usage() {
  sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-1}"
}

DEV=""
ASSUME_YES=false
EXPECT_SERIAL=""
# Pick the image explicitly, or use the only one in dist/ (there is one per
# profile and variant, e.g. ...-npu-7x.raw, so a wrong default is not safe).
IMAGE="${IMAGE:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y) ASSUME_YES=true ;;
    --expect-serial) EXPECT_SERIAL="${2:?--expect-serial needs a value}"; shift ;;
    --image) IMAGE="${2:?--image needs a value}"; shift ;;
    -h|--help) usage 0 ;;
    -*) die "unknown option: $1" ;;
    *) [[ -z "$DEV" ]] || die "only one device may be given"; DEV="$1" ;;
  esac
  shift
done

[[ -n "$DEV" ]] || usage
[[ -b "$DEV" ]] || die "$DEV is not a block device"

if [[ -z "$IMAGE" ]]; then
  mapfile -t candidates < <(find "$OUT" -maxdepth 1 -type f -name '*.raw' | sort)
  case "${#candidates[@]}" in
    0) die "no .raw image in $OUT (run scripts/build.sh)" ;;
    1) IMAGE="${candidates[0]}" ;;
    *) die "several images in $OUT; choose one with --image: ${candidates[*]##*/}" ;;
  esac
fi
[[ -f "$IMAGE" ]] || die "image not found: $IMAGE (run scripts/build.sh)"

# Resolve /dev/disk/by-id and symlinks to the kernel name for comparison.
KNAME="$(lsblk -dno KNAME "$DEV")"
[[ -n "$KNAME" ]] || die "cannot resolve $DEV"

if [[ -n "$(lsblk -no MOUNTPOINT "/dev/$KNAME" | tr -d '[:space:]')" ]]; then
  die "/dev/$KNAME has mounted filesystems; unmount it first"
fi
ROOT_SRC="$(findmnt -no SOURCE / | sed 's/\[.*//')"
ROOT_DISK="$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null || true)"
[[ "$ROOT_DISK" != "$KNAME" ]] || die "/dev/$KNAME holds the running root filesystem"

img_bytes=$(stat -c %s "$IMAGE")
dev_bytes=$(blockdev --getsize64 "$DEV")
(( dev_bytes >= img_bytes )) || die "$DEV ($dev_bytes B) is smaller than the image ($img_bytes B)"

MODEL="$(lsblk -dno MODEL "/dev/$KNAME" | xargs)"
SERIAL="$(lsblk -dno SERIAL "/dev/$KNAME" | xargs)"
if [[ -n "$EXPECT_SERIAL" && "$SERIAL" != "$EXPECT_SERIAL" ]]; then
  die "$DEV serial is '$SERIAL', expected '$EXPECT_SERIAL'"
fi

sha_expect="$(sha256sum "$IMAGE" | awk '{print $1}')"

cat <<EOF
about to overwrite a whole disk -- this destroys it completely

  device : $DEV (/dev/$KNAME)
  model  : ${MODEL:-unknown}
  serial : ${SERIAL:-unknown}
  size   : $((dev_bytes / 1000000000)) GB
  image  : $IMAGE ($((img_bytes / 1000000000)) GB)
  sha256 : $sha_expect
EOF

if ! $ASSUME_YES; then
  printf '\ntype the device path to confirm (%s): ' "$DEV"
  read -r answer
  [[ "$answer" == "$DEV" ]] || die "aborted"
fi

log "unmounting any filesystems on /dev/$KNAME"
lsblk -no MOUNTPOINT "/dev/$KNAME" | while read -r mp; do
  [[ -n "$mp" ]] && umount "$mp"
done

log "writing $IMAGE to $DEV"
dd if="$IMAGE" of="$DEV" bs=4M conv=fsync status=progress
sync

log "verifying: reading the image back"
sha_got="$(dd if="$DEV" bs=4M count=$(( (img_bytes + 4194303) / 4194304 )) status=none \
  | head -c "$img_bytes" | sha256sum | awk '{print $1}')"
if [[ "$sha_got" != "$sha_expect" ]]; then
  die "verification FAILED: device has $sha_got, image is $sha_expect"
fi
log "verified: sha256 matches on the device"

log "done -- power off, install the disk, and boot it"
