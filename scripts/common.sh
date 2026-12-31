#!/usr/bin/env bash
# Shared configuration for the Radxa Dragon Q6A Talos image build.
# shellcheck shell=bash
#
# Two profiles are supported, selected with PROFILE:
#
#   PROFILE=6.18  (default)  Talos v1.14.7 + Linux 6.18.65
#                            -> pairs with SPI firmware 260120
#   PROFILE=7x                Talos v1.15.0 + Linux 7.3.10
#                            -> pairs with SPI firmware 260916
#
# Every value below can also be overridden from the environment.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${WORK:-$ROOT/work}"
DL="$WORK/downloads"
OUT="${OUT:-$ROOT/dist}"

PROFILE="${PROFILE:-6.18}"

# --- Profile defaults -----------------------------------------------------
case "$PROFILE" in
  6.18|618|default)
    PROFILE=6.18
    VARIANT=""                       # output filename suffix
    DEFAULT_SRC="$WORK/kernel-src"
    DEFAULT_PKGS_REF=v1.14.0-66-ga1a4897
    DEFAULT_TALOS=v1.14.7
    DEFAULT_LINUX=6.18.65
    DEFAULT_SHA256=c92606f956f09dc50b5a0e2af9e86763fce27ada1647de97f8d1ac8cfc95801d
    DEFAULT_DTS_SOURCE=radxa
    DEFAULT_RADXA_REF=linux-6.18.2
    ;;
  7x|7|7.3)
    PROFILE=7x
    VARIANT="-7x"
    DEFAULT_SRC="$WORK/kernel-src7"
    DEFAULT_PKGS_REF=v1.15.0-11-g5d965ca  # pkgs ref pinned by the Talos v1.15.0 Makefile
    DEFAULT_TALOS=v1.15.0
    DEFAULT_LINUX=7.3.10              # what the v1.15.0 release's pkgs config-arm64 targets
    DEFAULT_SHA256=42d0e97a7573f377b98f372b69a71c4e7551c9694937917134f076d4961030a1
    DEFAULT_DTS_SOURCE=firmware
    DEFAULT_RADXA_REF=linux-7.0.x      # only used if DTS_SOURCE=radxa
    ;;
  *)
    echo "error: unknown PROFILE '$PROFILE' (use 6.18 or 7x)" >&2
    exit 1
    ;;
esac

SRC="${SRC:-$DEFAULT_SRC}"

# --- Versions -------------------------------------------------------------
TALOS_VERSION="${TALOS_VERSION:-$DEFAULT_TALOS}"
PKGS_REF="${PKGS_REF:-$DEFAULT_PKGS_REF}"
LINUX_VERSION="${LINUX_VERSION:-$DEFAULT_LINUX}"
LINUX_SHA256="${LINUX_SHA256:-$DEFAULT_SHA256}"

# kernel.org uses v<major>.x in the URL, so derive it instead of hardcoding
LINUX_MAJOR="${LINUX_VERSION%%.*}"
LINUX_URL="https://cdn.kernel.org/pub/linux/kernel/v${LINUX_MAJOR}.x/linux-${LINUX_VERSION}.tar.xz"
PKGS_RAW="https://raw.githubusercontent.com/siderolabs/pkgs/${PKGS_REF}"

# Where the board DTS comes from:
#   firmware  - firmware 260916's own DTB + patches/fw-dts/ (profile 7x).
#               The description Radxa validated, with the FastRPC remote-heap
#               fix the firmware copy lacks. Built by 21-build-fw-dtb.sh.
#   mainline  - the kernel tree itself (present since v6.19); apply local patches
#   radxa     - Radxa's kernel tree (needed for 6.18, and for HDMI pre-6.19)
DTS_SOURCE="${DTS_SOURCE:-$DEFAULT_DTS_SOURCE}"
RADXA_KERNEL_REF="${RADXA_KERNEL_REF:-$DEFAULT_RADXA_REF}"
RADXA_DTS_URL="https://raw.githubusercontent.com/radxa/kernel/${RADXA_KERNEL_REF}/arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dts"

# Upstream Talos assets reused as-is (userspace, bootloader, disk layout).
TALOS_RELEASE="https://github.com/siderolabs/talos/releases/download/${TALOS_VERSION}"
TALOS_METAL_RAW="metal-arm64.raw.zst"
TALOS_INITRAMFS="initramfs-arm64.xz"
IMAGER_IMAGE="${IMAGER_IMAGE:-ghcr.io/siderolabs/imager:${TALOS_VERSION}}"

# --- Kernel patches pinned by siderolabs/pkgs -----------------------------
# The patch set changes between kernel generations: several of the 6.18 patches
# were merged upstream by 7.3, so each profile carries its own list (matching
# whatever that pkgs ref actually ships).
if [ "$PROFILE" = "6.18" ]; then
  KERNEL_PATCHES=(
    0001-net-macb-flush-PCIe-posted-write-after-TSTART-doorbe.patch
    0002-net-macb-insert-PCIe-read-barrier-before-TX-completi.patch
    0003-net-macb-add-TX-stall-watchdog-to-recover-from-lost-.patch
    0004-PCI-prevent-shrink-bridge-window.patch
    0008-net-cadence-macb-add-EEE-LPI-statistics-counters.patch
    0009-net-cadence-macb-implement-EEE-TX-LPI-support.patch
    0010-net-cadence-macb-add-ethtool-EEE-support.patch
    0011-net-cadence-macb-enable-EEE-for-Raspberry-Pi-RP1.patch
    0012-libceph-generalize-ceph_x_encrypt_offset-and-ceph_x_e.patch
    0013-libceph-introduce-ceph_crypto_key_prepare.patch
    0014-libceph-add-support-for-CEPH_CRYPTO_AES256KRB5.patch
    0015-libceph-adapt-ceph_x_challenge_blob-hashing-and-msgr1.patch
    0017-security-lockdown-lock-down-the-kernel-in-EFI-Secure-.patch
    0018-efistub-x86-Fix-the-size-type-of-the-Apple-propertie.patch
    0019-net-always-dissect-GSO-packets-in-__virtio_net_hdr_t.patch
    0020-net-virtio-validate-outer-protocol-of-UDP-tunnel-GSO.patch
  )
else
  # Exactly the patch set Talos v1.15.0's pkgs ref ships for this kernel
  # generation (list verified against the tag; 0018/0019 are gone, tegra/errata added).
  KERNEL_PATCHES=(
    0001-net-macb-flush-PCIe-posted-write-after-TSTART-doorbe.patch
    0002-net-macb-insert-PCIe-read-barrier-before-TX-completi.patch
    0003-net-macb-add-TX-stall-watchdog-to-recover-from-lost-.patch
    0017-security-lockdown-lock-down-the-kernel-in-EFI-Secure-.patch
    0020-soc-tegra-fuse-read-the-platform-from-HIDREV-on-TF-A.patch
    0021-arm64-cpufeature-Add-ARM64_CPUCAP_SOC_ERRATUM-for-So.patch
    0022-arm64-errata-Add-NXP-i.MX8QM-8QP-workaround-for-A53-.patch
  )
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"; }
