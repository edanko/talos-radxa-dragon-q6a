#!/usr/bin/env bash
# Build the Talos system extension providing Qualcomm QCS6490 (Q6A) NPU / DSP
# and Adreno GPU support.
#
# Talos system extension layout (see pkg/machinery/extensions/load.go):
#   /manifest.yaml
#   /rootfs/...
#
# Talos overlays /rootfs onto /usr at boot. Kernel modules are picked up from
# /rootfs/usr/lib/modules/<kver>/ and the imager merges them with the base
# initramfs modules and regenerates modules.dep
# (see internal/pkg/extensions/kernel_modules.go).
#
# The module list is not hardcoded: we stage every module the kernel build
# produced, run depmod once, and ship the transitive dependency closure of the
# root modules we care about. That way enabling another driver in the kernel
# config automatically pulls the right modules into the extension.
set -euo pipefail
source "$(dirname "$0")/common.sh"

need docker; need depmod; need python3

EXT_NAME="qcs6490-npu-dsp"
EXT_DIR="$ROOT/extension/$EXT_NAME"
KREL=$(cat "$SRC/include/config/kernel.release")
FW_SRC="$WORK/firmware-dl"
ROOTFS="$EXT_DIR/rootfs"
STAGE="$WORK/extension-stage/modules"

[ -d "$SRC" ] || die "kernel tree missing; run 10-build-kernel.sh"
[ -d "$FW_SRC" ] || die "firmware missing; run scripts/01-fetch-firmware.sh"

# --- 1. Build the module dependency closure ---------------------------------
# These are the "entry point" modules. Everything they depend on is included
# automatically below.
ROOT_MODULES=(
  drivers/remoteproc/qcom_q6v5_pas.ko   # ADSP + CDSP remoteproc (NPU backend)
  drivers/misc/fastrpc.ko               # FastRPC userspace <-> DSP channel
  drivers/gpu/drm/msm/msm.ko            # Adreno GPU (compute / render node)
  # NOTE: efi-pstore.ko is deliberately absent. config/q6a.config disables
  # CONFIG_EFI_VARS_PSTORE outright: this firmware has no EFI variable store, so
  # the efivar pstore backend cannot work, and leaving it (built in or as a
  # module) only caused the kernel to request_module() a backend it never
  # needed. With it disabled nothing requests the module and Talos' unsigned
  # copy is never loaded, so no taint and no override needed.
)

# Resolve symlinks: $SRC may be a symlink (work/kernel-src -> src) and find(1)
# does not descend into a symlink used as its starting point.
SRC_REAL="$(readlink -f "$SRC")"

log "kernel release: $KREL"
log "staging all built modules to compute dependency closure"
rm -rf "$STAGE"
mkdir -p "$STAGE/usr/lib/modules/$KREL"

count=0
while IFS= read -r ko; do
  rel="${ko#"$SRC_REAL"/}"
  install -D -m 0644 "$ko" "$STAGE/usr/lib/modules/$KREL/kernel/$rel"
  count=$((count + 1))
done < <(find "$SRC_REAL" -name '*.ko' -type f)
log "staged $count modules"
[ "$count" -gt 0 ] || die "no kernel modules found under $SRC_REAL; did the kernel build succeed?"

depmod -b "$STAGE/usr" "$KREL"

log "computing closure of: ${ROOT_MODULES[*]}"
python3 - "$STAGE/usr/lib/modules/$KREL" "$KREL" "${ROOT_MODULES[@]}" > "$STAGE/closure.txt" <<'PY'
import os
import sys

moddir, krel = sys.argv[1], sys.argv[2]
roots = sys.argv[3:]

# modules.dep lines look like:
#   kernel/drivers/foo/bar.ko: kernel/drivers/dep/baz.ko
deps = {}
with open(os.path.join(moddir, "modules.dep")) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        target, _, rest = line.partition(":")
        target = target.removesuffix(".xz")
        deps[target] = [d.removesuffix(".xz") for d in rest.split()]

want = []
seen = set()
stack = [os.path.normpath(os.path.join("kernel", r)) for r in roots]
missing = []
while stack:
    m = stack.pop()
    if m in seen:
        continue
    if m not in deps:
        missing.append(m)
        continue
    seen.add(m)
    want.append(m)
    stack.extend(deps[m])

for m in sorted(want):
    print(m)
for m in missing:
    print(f"MISSING {m}", file=sys.stderr)
PY

if [ ! -s "$STAGE/closure.txt" ]; then
  die "empty module dependency closure; check root module paths: ${ROOT_MODULES[*]}"
fi

log "dependency closure:"
sed 's/^/    /' "$STAGE/closure.txt"

# --- 2. Populate the extension rootfs --------------------------------------
log "resetting extension rootfs"
rm -rf "$ROOTFS"
mkdir -p "$ROOTFS/usr/lib/firmware" "$ROOTFS/usr/lib/modules/$KREL"

log "copying DSP / GPU firmware"
( cd "$FW_SRC" && tar -cf - . ) | ( cd "$ROOTFS/usr/lib/firmware" && tar -xf - )

log "copying kernel modules"
while IFS= read -r m; do
  install -D -m 0644 "$STAGE/usr/lib/modules/$KREL/$m" \
    "$ROOTFS/usr/lib/modules/$KREL/$m"
done < "$STAGE/closure.txt"

# Sign every module with the kernel's own build-time key. `make modules` with
# CONFIG_MODULE_SIG_ALL only signs at modules_install time, which we never run,
# so the .ko files arrive unsigned and the kernel taints itself (flag 8192,
# "unsigned module") when it loads them. The kernel embeds the matching x509
# in its system keyring, so signing here makes the extension load cleanly.
SIGN_FILE="$SRC/scripts/sign-file"
SIGN_KEY="$SRC/certs/signing_key.pem"
SIGN_X509="$SRC/certs/signing_key.x509"
if [ -x "$SIGN_FILE" ] && [ -f "$SIGN_KEY" ] && [ -f "$SIGN_X509" ]; then
  log "signing kernel modules with the kernel build key"
  while IFS= read -r m; do
    "$SIGN_FILE" sha512 "$SIGN_KEY" "$SIGN_X509" "$ROOTFS/usr/lib/modules/$KREL/$m"
  done < "$STAGE/closure.txt"
else
  log "WARNING: kernel signing key not found; modules will load unsigned (taints kernel)"
fi

# Ship OUR modules.builtin, generated by our kernel build. This is what Talos'
# modprobe usermodehelper (internal/app/modprobe) reads to decide whether a
# request_module() name is already built into the running kernel; if so it
# returns without loading. Talos' base copy is generated from Sidero's config,
# where e.g. the NVMe PCI driver is =m, so it does not list nvme.ko. Our kernel
# has it =y -- the helper then "loads" Talos' nvme.ko, the signature check
# fails against our key, and the kernel taints itself (bit 8192) for a module
# that was never needed. Overwriting the text file is enough: the imager runs
# depmod on the merged tree and regenerates modules.builtin.bin from it.
if [ -f "$SRC/modules.builtin" ]; then
  log "installing modules.builtin from our kernel build ($(grep -c . "$SRC/modules.builtin") built-ins)"
  install -D -m 0644 "$SRC/modules.builtin" "$ROOTFS/usr/lib/modules/$KREL/modules.builtin"
  # depmod also wants the modinfo sidecar for built-ins; without it it warns.
  [ -f "$SRC/modules.builtin.modinfo" ] && \
    install -D -m 0644 "$SRC/modules.builtin.modinfo" "$ROOTFS/usr/lib/modules/$KREL/modules.builtin.modinfo"
else
  log "WARNING: $SRC/modules.builtin missing; Talos' copy will be used (built-in mismatch -> taint)"
fi

log "generating module dependency data inside the extension"
depmod -b "$ROOTFS/usr" "$KREL"

log "extension rootfs contents:"
( cd "$ROOTFS" && find . -type f | sort | sed 's/^/    /' )
du -sh "$ROOTFS"

# --- 3. OCI image ----------------------------------------------------------
IMAGE="${EXT_IMAGE:-127.0.0.1:5005/siderolabs/qcs6490-npu-dsp:0.1.0}"

log "building extension image $IMAGE"
DOCKER_CONFIG="${DOCKER_CONFIG:-/tmp/docker-anon}" docker build \
  --platform linux/amd64 \
  --tag "$IMAGE" \
  "$EXT_DIR"

if [ "${PUSH:-true}" = "true" ]; then
  log "pushing extension image"
  DOCKER_CONFIG="${DOCKER_CONFIG:-/tmp/docker-anon}" docker push "$IMAGE"
fi

log "extension ready: $IMAGE"
