#!/usr/bin/env bash
# Build the custom Talos kernel for the selected profile with Qualcomm QCS6490
# (SC7280) platform support enabled, using Sidero's matching config + patches.
set -euo pipefail
source "$(dirname "$0")/common.sh"

need curl; need tar; need patch; need make; need clang; need pahole; need bc
mkdir -p "$DL" "$SRC"

log "downloading Linux ${LINUX_VERSION}"
if [ ! -f "$DL/linux-${LINUX_VERSION}.tar.xz" ]; then
  curl -fL --retry 3 -o "$DL/linux-${LINUX_VERSION}.tar.xz" "$LINUX_URL"
fi
echo "${LINUX_SHA256}  $DL/linux-${LINUX_VERSION}.tar.xz" | sha256sum -c -

log "fetching Sidero kernel config + patches (${PKGS_REF})"
mkdir -p "$DL/patches" "$DL/certs"
curl -fsSL -o "$DL/config-arm64" "$PKGS_RAW/kernel/build/config-arm64"
curl -fsSL -o "$DL/certs/x509.genkey" "$PKGS_RAW/kernel/build/certs/x509.genkey"
for p in "${KERNEL_PATCHES[@]}"; do
  [ -f "$DL/patches/$p" ] || curl -fsSL -o "$DL/patches/$p" "$PKGS_RAW/kernel/build/patches/$p"
done

log "unpacking kernel source"
# Re-extract whenever the pinned kernel version changes: a plain "tree already
# exists?" check silently kept the OLD tree and built it, while everything else
# (module paths, extension, image) was labelled with the NEW version.
# The stamp is written only AFTER extraction and all patching succeed, so an
# interrupted run leaves no stamp and the next run starts from a clean tree
# instead of re-applying patches to an already-patched one.
STAMP="$SRC/.q6a-kernel-version"
if [ ! -f "$SRC/Makefile" ] || [ "$(cat "$STAMP" 2>/dev/null)" != "$LINUX_VERSION" ]; then
  NEED_PREP=1
  log "preparing a fresh tree (version ${LINUX_VERSION})"
  rm -rf "$SRC"
  mkdir -p "$SRC"
  tar -xJf "$DL/linux-${LINUX_VERSION}.tar.xz" -C "$SRC" --strip-components=1
else
  NEED_PREP=0
  log "kernel tree already prepared for ${LINUX_VERSION}; skipping extract+patch"
fi

log "merging Sidero config with the Q6A fragment"
cp "$DL/config-arm64" "$SRC/.config"
mkdir -p "$SRC/certs" && cp "$DL/certs/x509.genkey" "$SRC/certs/"
python3 - "$SRC/.config" "$ROOT/config/q6a.config" <<'PY'
import re, sys
cfg, frag = sys.argv[1], sys.argv[2]
overrides = {}
for line in open(frag):
    line = line.strip()
    if not line:
        continue
    # "CONFIG_FOO=value"
    m = re.match(r'^(CONFIG_\w+)=(.*)$', line)
    if m:
        overrides[m.group(1)] = m.group(2)
        continue
    # "# CONFIG_FOO is not set" -- real Kconfig syntax for "disabled". Skipping
    # every line starting with '#' silently dropped these directives, so a
    # fragment could never disable an option.
    n = re.match(r'^# (CONFIG_\w+) is not set$', line)
    if n:
        overrides[n.group(1)] = None
        continue
    # Any other comment is documentation.
out = []
for line in open(cfg).read().splitlines():
    m = re.match(r'^(?:CONFIG_(\w+)=|# CONFIG_(\w+) is not set$)', line)
    name = (m.group(1) or m.group(2)) if m else None
    if name and name in overrides:
        continue
    out.append(line)
out += [f"{k}={v}" if v is not None else f"# {k} is not set"
        for k, v in overrides.items()]
open(cfg, 'w').write('\n'.join(out) + '\n')
PY

if [ "$NEED_PREP" = 1 ]; then
  log "applying Sidero kernel patches"
  for p in "${KERNEL_PATCHES[@]}"; do
    patch -d "$SRC" -p1 --forward --silent < "$DL/patches/$p" || die "failed to apply $p"
  done
fi

# Local kernel patches (patches/kernel/*.patch), applied like the DTS patches with
# `patch -p1 --forward` so re-runs are idempotent. See patches/kernel/README.md.
if [ "$NEED_PREP" = 1 ]; then
  if compgen -G "$ROOT/patches/kernel/*.patch" > /dev/null; then
    for p in "$ROOT"/patches/kernel/*.patch; do
      log "applying local kernel patch $(basename "$p")"
      patch -d "$SRC" -p1 --forward --silent < "$p" \
        || die "failed to apply local kernel patch $(basename "$p")"
    done
  fi
  # prep finished cleanly: record it so re-runs skip extract+patch
  printf '%s\n' "$LINUX_VERSION" > "$STAMP"
fi

log "resolving config (non-interactive)"
make -C "$SRC" ARCH=arm64 LLVM=1 olddefconfig >/dev/null 2>&1

# Sanity-check the platform options that make the board boot.
log "verifying QCS6490 platform options"
missing=0
for o in ARCH_QCOM SC_GCC_7280 PINCTRL_SC7280 INTERCONNECT_QCOM_SC7280 \
         QCOM_RPMH QCOM_RPMHPD REGULATOR_QCOM_RPMH QCOM_AOSS_QMP \
         SERIAL_QCOM_GENI SERIAL_QCOM_GENI_CONSOLE PHY_QCOM_QMP_PCIE \
         SCSI_UFS_QCOM MMC_SDHCI_MSM R8169 BLK_DEV_NVME; do
  grep -q "^CONFIG_${o}=y" "$SRC/.config" || { echo "  missing: CONFIG_${o}=y"; missing=1; }
done
[ "$missing" = 0 ] || die "kernel config is missing required platform options"

# Symbols this project depends on that are NOT in Sidero's base config. A kernel
# or pkgs bump can rename/drop one of these; olddefconfig then silently discards
# the fragment entry and the feature disappears (stuck cpufreq, no NPU, tainted
# kernel). Fail here instead of on the board. Each line names what breaks.
log "verifying project-critical options (config/q6a.config)"
missing=0
check_y()  { grep -q "^CONFIG_${1}=y" "$SRC/.config" || { echo "  missing: CONFIG_${1}=y  ($2)"; missing=1; }; }
# Enabled either way ("y" or "m") is enough for these; which tristate is a
# deliberate build choice, not a requirement.
check_on() { grep -qE "^CONFIG_${1}=[ym]$" "$SRC/.config" || { echo "  missing: CONFIG_${1}=y|m  ($2)"; missing=1; }; }
# Must be built in: as a module, Talos' modprobe helper loads Sidero's unsigned
# copy and taints the kernel (see docs/DEBUG-BLACK-SCREEN.md).
check_y USB_HID                "as =m, Talos modprobes its unsigned copy and taints the kernel"
check_y QCOM_SOCINFO           "soc0 sysfs; QNN aborts 'No Snapdragon SOC detected'"
check_y DEVFREQ_THERMAL        "Adreno cannot register as a cooling device"
check_y INTERCONNECT_QCOM_OSM_L3 "EPSS-L3 provider; without it qcom-cpufreq-hw defers forever"
check_y EFIVAR_FS              "Talos init mounts efivarfs (patched to skip when unavailable)"
check_y PSTORE                 "pstore support expected by Talos"
check_on DRM_MSM               "Adreno GPU / display"
check_on QCOM_Q6V5_PAS         "ADSP + CDSP remoteproc (NPU backend)"
check_on QCOM_FASTRPC          "userspace <-> DSP channel (NPU backend); symbol is QCOM_FASTRPC"
check_on BLK_DEV_NVME          "NVMe root/user-volume support"
[ "$missing" = 0 ] || die "kernel config lost project-critical options (see above)"

log "building kernel (LLVM=1)"
make -C "$SRC" -j"$(nproc)" ARCH=arm64 LLVM=1
make -C "$SRC" -j"$(nproc)" ARCH=arm64 LLVM=1 modules

log "kernel build complete: $SRC/arch/arm64/boot/vmlinuz.efi"
