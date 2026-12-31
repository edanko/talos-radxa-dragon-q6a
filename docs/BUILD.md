# Building the Q6A Talos image from scratch

This is the detailed rebuild guide. For the short version see
[README.md](../README.md#building-from-source).

Everything is driven by `scripts/`. Each stage is idempotent and can be re-run.

---

## Prerequisites

### Host

| Requirement | Notes |
| --- | --- |
| Linux x86_64 | tested on CachyOS / Arch; any modern distro works |
| ~25 GB free disk | kernel tree + build artifacts + images |
| 8 GB RAM minimum | 16 GB recommended for a parallel kernel build |
| 16+ cores | optional but a kernel build is the long pole (~15–30 min) |

### Tools

```sh
# Arch
sudo pacman -S --needed base-devel clang lld llvm pahole bc flex bison perl \
    python3 dtc zstd mtools docker curl tar patch openssl cpio

# Debian/Ubuntu
sudo apt install build-essential clang lld llvm pahole bc flex bison perl \
    python3 device-tree-compiler zstd mtools docker.io curl tar patch openssl cpio
```

Verified on this build host: `clang 23.1.7`, `ld.lld 23.1.7`, `pahole`, `dtc`,
`zstd`, `mtools`, Docker 29.x.

> The kernel is cross-compiled natively with `LLVM=1`. No QEMU and no arm64
> hardware is needed to build.

### Network

The build downloads:

* the selected profile's kernel tarball from `cdn.kernel.org`
  (checksum-verified: `linux-6.18.65` by default, `linux-7.3.10` for 7x)
* Sidero's kernel config, patches and signing key from `raw.githubusercontent.com`
* the Q6A board DTS from `raw.githubusercontent.com/radxa/kernel`
* Qualcomm DSP firmware from `gitlab.com/kernel-firmware/linux-firmware`
* the official Talos `metal-arm64.raw.zst` + `initramfs-arm64.xz` from GitHub
  releases (v1.14.7 for the 6.18 profile, v1.15.0 for 7x)
* the stock Talos imager image from `ghcr.io`

If you are behind a proxy or in a restricted region:

```sh
export https_proxy=http://192.168.1.234:7897
export http_proxy=http://192.168.1.234:7897
```

### Docker / GHCR credentials

The build pulls `ghcr.io/siderolabs/imager` **anonymously**. If your
`~/.docker/config.json` contains a stale/invalid `ghcr.io` credential, pulls fail
with `denied: denied`. Work around it without touching your credentials:

```sh
mkdir -p /tmp/docker-anon && echo '{}' > /tmp/docker-anon/config.json
export DOCKER_CONFIG=/tmp/docker-anon   # the scripts default to this
```

A local OCI registry is used for the extension and kernel images:

```sh
docker run -d --name talos-registry -p 127.0.0.1:5005:5000 registry:2
```

---

## Pipeline overview

```text
scripts/01-fetch-firmware.sh     → work/firmware-dl/          DSP/GPU firmware
scripts/10-build-kernel.sh       → work/kernel-src/vmlinuz.efi  custom 6.18.65 kernel
scripts/20-build-dtb.sh          → (6.18) Radxa board DTS  |  (7x) delegates to 21
scripts/21-build-fw-dtb.sh       → work/kernel-src7/.../qcs6490-radxa-dragon-q6a.dtb  (7x: firmware DTB + patches/fw-dts)
scripts/30-assemble-image.sh     → dist/metal-arm64-q6a.*      base image (no extensions)
scripts/40-build-extension.sh    → OCI image (local registry)  NPU/DSP extension
scripts/50-build-image-with-extension.sh → dist/metal-arm64-q6a-npu.*
```

`scripts/build.sh` runs 10 → 20 → 30 (the base image). To also produce the
extension-enabled image, run the firmware fetch and stages 40 and 50 afterwards:

```sh
./scripts/01-fetch-firmware.sh
./scripts/build.sh
./scripts/40-build-extension.sh
./scripts/50-build-image-with-extension.sh
```

All stages read shared settings from [`scripts/common.sh`](../scripts/common.sh);
every value can be overridden through the environment.

### Profiles (kernel generations)

This board has two incompatible firmware/kernel generations, so the pipeline has
two profiles (`PROFILE` env var, default `6.18`):

| | `PROFILE=6.18` | `PROFILE=7x` |
| --- | --- | --- |
| Talos base | v1.14.7 | v1.15.0 |
| siderolabs/pkgs ref | `v1.14.0-66-ga1a4897` | `v1.15.0-11-g5d965ca` |
| Linux kernel | **6.18.65** | **7.3.10** |
| Board DTS source | Radxa `linux-6.18.2` | firmware 260916 DTB + `patches/fw-dts/` |
| Kernel patches | 16 (whatever pkgs ships) | 7 (most were upstreamed) |
| Pairs with SPI firmware | **260120** | **260916+** |
| Output suffix | (none) | `-7x` |

```sh
./scripts/10-build-kernel.sh            # 6.18.65  -> work/kernel-src
./scripts/10-build-kernel.sh            # (default profile)

PROFILE=7x ./scripts/10-build-kernel.sh # 7.3.10   -> work/kernel-src7
PROFILE=7x ./scripts/20-build-dtb.sh
PROFILE=7x ./scripts/40-build-extension.sh
PROFILE=7x ./scripts/50-build-image-with-extension.sh
```

Each profile keeps its own kernel tree (`work/kernel-src` vs `work/kernel-src7`)
and its own cached Talos assets (keyed by Talos version in `work/downloads/`), so
both can coexist and be built independently.

**Reproducibility note:** the 6.18 image in `dist/` was produced before the config
fragment was completed (several options had been enabled interactively), so a
fresh `PROFILE=6.18` rebuild differs in a handful of symbols (notably the LTO
choice and the LPASS pinmux/CPUFREQ options added for 7.x). The fragment is now
self-contained and `CONFIG_LTO_NONE=y` is pinned, so **`PROFILE=7x` is fully
reproducible from the repo**; for 6.18, rebuild and re-verify if exact parity with
the shipped image matters.

**Why the split exists:** the Q6A's UEFI firmware and the kernel are a matched
pair. Firmware `260916` refuses to hand off to a 6.18 kernel (board reboots with
no kernel output at all), and firmware `260120` predates the 7.x kernel support.
Pick the profile that matches the firmware on the board.

### Board DTS: mainline vs Radxa

* `DTS_SOURCE=radxa` (6.18 profile) — Radxa's `linux-6.18.2` tree has the board
  DTS for exactly that kernel generation.
* `DTS_SOURCE=firmware` (7x profile, default) — firmware 260916's own DTB plus
  `patches/fw-dts/`. Carries the HDMI bridge (`radxa,ra620`) and the FastRPC
  remote-heap fix; see "20 — device tree" below.
* `DTS_SOURCE=mainline` (override only) — the kernel tree's board DTS. It lacks
  the `hdmi-bridge` node (no HDMI) and the firmware's FastRPC wiring; kept for
  experiments, not for shipping.

---

## Stage details

### 01 — firmware (`scripts/01-fetch-firmware.sh`)

Downloads the QCS6490 firmware from upstream `linux-firmware`:

| File | Size | Purpose |
| --- | --- | --- |
| `qcom/qcs6490/radxa/dragon-q6a/adsp.mbn` | 9.4 MB | ADSP image |
| `qcom/qcs6490/radxa/dragon-q6a/cdsp.mbn` | 3.4 MB | CDSP (compute DSP / NPU backend) |
| `qcom/qcs6490/radxa/dragon-q6a/adspr.jsn`, `cdspr.jsn`, `adspua.jsn` | small | firmware metadata |
| `qcom/qcm6490/a660_zap.mbn` | 1.0 MB | GPU zap shader |
| `qcom/a660_gmu.bin`, `qcom/a660_sqe.fw` | 98 KB | GPU GMU + SQE firmware |

The `adsp.mbn` / `cdsp.mbn` paths are **not arbitrary**: they are exactly what
the board device tree asks for (`firmware-name` in `remoteproc@3700000` and
`remoteproc@a300000`). See `docs/EXTENSIONS.md`.

### 10 — kernel (`scripts/10-build-kernel.sh`)

1. Downloads and verifies Linux **6.18.65** (the version Sidero's `pkgs`
   `v1.14.0-66-ga1a4897` builds for Talos v1.14.7).
2. Fetches Sidero's `kernel/build/config-arm64` and the 16 kernel patches that
   Talos ships, plus the `x509.genkey` module-signing key.
3. Merges [`config/q6a.config`](../config/q6a.config) into the config. The
   fragment enables the QCS6490/SC7280 platform (clocks, interconnect, RPMh,
   pinctrl, GENI serial, UFS, PCIe PHY, RTL8168, USB) — see
   [config delta](#kernel-config-delta).
4. Runs `make olddefconfig`, applies the patches, builds with `LLVM=1`.

Outputs: `work/kernel-src/arch/arm64/boot/vmlinuz.efi` (PE/zboot EFI image, 19 MB)
and `ZImage`-style `Image` for testing.

**Important:** all boot-critical drivers are forced to `=y` (built-in) in the
fragment. Stock Talos initramfs modules cannot be loaded by this kernel because
`CONFIG_MODVERSIONS` symbol CRCs differ — see
[Kernel modules and CRCs](#kernel-modules-and-crcs).

### 20 — device tree (`scripts/20-build-dtb.sh`)

Where the board DTS comes from is selected by `DTS_SOURCE` (set per profile in
`scripts/common.sh`):

| `PROFILE` | `DTS_SOURCE` | Built by | Source |
|---|---|---|---|
| `7x` (Talos v1.15, Linux 7.3.10) | `firmware` | `21-build-fw-dtb.sh` | firmware 260916's own DTB + `patches/fw-dts/` |
| `6.18` (Talos v1.14, Linux 6.18.65) | `radxa` | `20-build-dtb.sh` | Radxa `linux-6.18.2` board DTS |
| override | `mainline` | `20-build-dtb.sh` | the kernel tree's board DTS |

**`firmware` (7x).** Mainline only gained `qcs6490-radxa-dragon-q6a.dts` in
v6.19 and it still lags the board (no HDMI bridge node), while firmware
260916's DTB is what Radxa validated on this hardware. `21-build-fw-dtb.sh`
takes the decompiled firmware DTS from `work/fw-dtbs/`, proves it recompiles
**byte-identical**, then applies `patches/fw-dts/*.patch` and compiles. The
only differences from what UEFI hands over are therefore exactly the patches:

* `0001-fastrpc-remote-heap.patch` — the firmware declares
  `adsp-rpc-remote-heap@c6500000` as a bare `no-map` region (no
  `compatible`, so the reserved-mem core gives it no `device_init` ops and
  `of_reserved_mem_device_init_by_idx()` returns `-EINVAL`) and wires
  `memory-region` only on the ADSP fastrpc node. The patch adds
  `compatible = "shared-dma-pool"` to the heap and `memory-region` to the
  CDSP fastrpc node. Without it the kernel logs `no reserved DMA memory for
  FASTRPC` for both DSPs and DSP-heap workloads on the CDSP fail with
  `0x80000600`. Measured effect in `npu-test/results/` and
  `docs/DEBUG-BLACK-SCREEN.md`.

Every boot entry loads the DTB via a `devicetree` line **except**
`talos-fwdtb.conf`, which deliberately has none so it boots the untouched
firmware DTB as a fallback.

**`radxa` (6.18).** Radxa's `linux-6.18.2` tree has the board DTS for exactly
the 6.18 kernel generation and includes the same `sc7280.dtsi` that mainline
6.18.65 ships, so it compiles unchanged. The script fetches that `.dts`,
registers it in the qcom `Makefile`, and builds it. It enables `pcie0`/`pcie1`,
`ufs`, `sdhc_1`/`sdhc_2`, `uart5` (console), `remoteproc@3700000` (ADSP),
`remoteproc@a300000` (CDSP), `gpu@3d00000`; it leaves `edp`/`dsi` and the
`wifi@4` (AIC8800 USB) node disabled. The firmware DTB is **not** validated
against a 6.18 kernel — do not switch this profile to `firmware` without
testing on hardware.

> Do not add DTS patches to chase boot failures. The DTB was never the boot
> problem; Talos init was dying on an efivarfs mount. Get a UART log first.

### 30 — base image (`scripts/30-assemble-image.sh`)

Takes the selected profile's official Talos `metal-arm64.raw` (v1.14.7 for
6.18, v1.15.0 for 7x), and inside its ESP:

* deletes the stock UKI (`EFI/Linux/Talos-*.efi`),
* installs our `vmlinuz`, Talos's initramfs, our DTB,
* installs a **plain systemd-boot Type #1 entry** (`loader/entries/talos.conf`)
  which passes the DTB explicitly via `devicetree`.

See [README → Boot loader](../README.md#boot-loader-plain-systemd-boot-instead-of-a-uki)
for why the UKI cannot be used on this board.

### 40 — NPU/DSP extension (`scripts/40-build-extension.sh`)

Builds a standard Talos system extension (OCI image) containing:

* `/manifest.yaml`
* `/rootfs/usr/lib/firmware/...` — the DSP/GPU firmware
* `/rootfs/usr/lib/modules/<kernel-release>/kernel/drivers/...` — DSP kernel
  modules (for example `6.18.65-talos`, or `7.3.10-talos` on 7x)

then runs `depmod` inside the extension rootfs and pushes the image to
`127.0.0.1:5005/siderolabs/qcs6490-npu-dsp:0.1.0`.

### 50 — image with extension (`scripts/50-build-image-with-extension.sh`)

Talos bakes extensions into the **initramfs** at image build time, so:

1. Runs the official imager with `--system-extension-image` to produce a UKI
   whose initramfs already contains the extensions (and, for kernel-module
   extensions, the merged `modules.dep`).
2. Extracts that initramfs from the UKI's `.initrd` section.
3. Assembles our plain systemd-boot image (as stage 30) but with the
   extension-augmented initramfs.

Output: `dist/metal-arm64-q6a-npu.raw{,.zst}`.

---

## Kernel config delta

`config/q6a.config` is merged over Sidero's arm64 config. The meaningful changes:

**QCS6490 / SC7280 platform (newly enabled)**

```text
COMMON_CLK_QCOM, SC_GCC_7280, SC_GPUCC_7280, SC_DISPCC_7280, SC_VIDEOCC_7280,
SC_CAMCC_7280, SC_LPASSCC_7280, QCOM_CLK_RPMH, QCOM_A53PLL, QCOM_HFPLL,
INTERCONNECT_QCOM, INTERCONNECT_QCOM_SC7280, PINCTRL_SC7280,
PINCTRL_SC7280_LPASS_LPI, PINCTRL_QCOM_SPMI_PMIC, QCOM_RPMH, QCOM_COMMAND_DB,
QCOM_RPMHPD, REGULATOR_QCOM_RPMH, QCOM_TZMEM_MODE_SHMBRIDGE, QCOM_AOSS_QMP,
QCOM_APCS_IPC, QCOM_PDC, QCOM_MPM, QCOM_CPR, QCOM_IPCC, QCOM_LLCC,
QCOM_TSENS, NVMEM_QCOM_QFPROM, QCOM_SPMI_ADC_TM5, QCOM_SPMI_ADC5,
QCOM_GENI_SE, SERIAL_QCOM_GENI, SERIAL_QCOM_GENI_CONSOLE,
SCSI_UFSHCD, SCSI_UFSHCD_PLATFORM, SCSI_UFS_QCOM, PHY_QCOM_QMP,
PHY_QCOM_QMP_PCIE, PHY_QCOM_QMP_UFS, PHY_QCOM_QMP_COMBO, PHY_QCOM_QUSB2,
PHY_QCOM_USB_SNPS_FEMTO_V2, QCOM_WDT
```

**Boot-critical drivers forced built-in (`=y`)**

```text
BLK_DEV_NVME, MMC_SDHCI, MMC_SDHCI_PLTFM, MMC_SDHCI_MSM, SATA_AHCI,
R8169, USB_XHCI_HCD, USB_XHCI_PLATFORM, USB_STORAGE
```

**GPU (Adreno 643, compute / render only)**

```text
DRM_MSM=m, DRM_MSM_GPU_STATE=y, DRM_MSM_KMS=y, DRM_MSM_MDP4=y, DRM_MSM_MDP5=y,
DRM_MSM_DPU=y, DRM_MSM_DP=y, DRM_MSM_DSI=y, DRM_MSM_MDSS=y, DRM_MSM_HDMI=y,
DRM_EXEC=m, DRM_GPUVM=m, DRM_SCHED=m, QCOM_UBWC_CONFIG=m
```

**NPU / DSP subsystem (added for the extension)**

```text
REMOTEPROC=y, HWSPINLOCK=y, HWSPINLOCK_QCOM=y,
QCOM_SMEM=y, QCOM_SMP2P=y, QCOM_SMSM=y,
RPMSG_QCOM_GLINK=y, RPMSG_QCOM_GLINK_SMEM=y,
QCOM_Q6V5_PAS=m, QCOM_Q6V5_COMMON=m, QCOM_PIL_INFO=m,
QCOM_MDT_LOADER=m, QCOM_RPROC_COMMON=m, QCOM_FASTRPC=m
```

`CONFIG_SCSI_UFSHCD=y` is a deliberate deviation from the stock config (which
has it as a module): the stock initramfs has no UFS platform driver and we want
UFS available without modules.

---

## Kernel modules and CRCs

This is the single most important thing to understand before changing the
kernel config.

* Talos builds modules with `CONFIG_MODVERSIONS=y`, so every module records a CRC
  of each kernel symbol it uses.
* Any config change can change those CRCs. The **stock Talos initramfs modules
  therefore do not load** into this kernel (measured: 296 of 429 symbol CRCs
  differed). They are signed as well, but signature checks are irrelevant here
  because we do not pass `module.sig_enforce=1`.
* Consequence: **every driver needed before `/usr` is available must be
  built-in** (`=y`), which is why the fragment promotes NVMe/MMC/RTL8169/USB/SATA
  to `=y`.
* Modules are still fine for optional functionality — but they must be built from
  *this* kernel tree. That is exactly what the NPU/DSP extension does.

If you add a new option as `=m` and want it available at boot, either build it in
or ship it in an extension **built from the same kernel tree**.

---

## Customizing

All knobs live in [`scripts/common.sh`](../scripts/common.sh) and can be
overridden via the environment:

| Variable | Default | Meaning |
| --- | --- | --- |
| `TALOS_VERSION` | `v1.14.7` | Talos userspace/initramfs/disk layout |
| `PKGS_REF` | `v1.14.0-66-ga1a4897` | Sidero pkgs ref (kernel config + patches) |
| `LINUX_VERSION` | `6.18.65` | kernel version |
| `RADXA_KERNEL_REF` | `linux-6.18.2` | Radxa tree providing the board DTS |
| `EXT_IMAGE` | `127.0.0.1:5005/siderolabs/qcs6490-npu-dsp:0.1.0` | extension image ref |
| `IMAGER_IMAGE` | `ghcr.io/siderolabs/imager:${TALOS_VERSION}` | imager used for stage 50 |
| `OUT` | `dist` | output dir |

### Changing kernel options

1. Add the symbol to [`config/q6a.config`](../config/q6a.config).
2. `./scripts/10-build-kernel.sh` (incremental, only recompiles what changed).
3. If it is a boot-path driver, use `=y`. If it is optional, `=m` and add it to
   the extension's module list in `scripts/40-build-extension.sh`.
4. Rebuild the DTB if the board DTS changed, then re-run stages 30/50.

### Changing the board device tree

The DTS is installed fresh on every run (fetched from Radxa, or copied from
the firmware DTB), so **do not edit it in place** — the edit would be
overwritten. Add a patch instead; both stages apply `*.patch` from their own
directory with the same `patch -p1` mechanism as the kernel patches, and
`--forward` makes re-runs idempotent:

| Profile | Patch directory | Applied by | Base |
|---|---|---|---|
| `7x` (`DTS_SOURCE=firmware`) | `patches/fw-dts/` | `21-build-fw-dtb.sh` | firmware 260916 DTB (decompiled; *literal phandles*, e.g. `<0x13e>`) |
| `6.18` / `mainline` | `patches/dts/` | `20-build-dtb.sh` | Radxa / mainline board DTS (*labels*, e.g. `<&adsp_rpc_remote_heap_mem>`) |

```sh
# 1. build once so the pristine DTS is in place, keep a copy, then edit
PROFILE=7x ./scripts/21-build-fw-dtb.sh
cd work/kernel-src7
D=arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dts
cp $D /tmp/q6a.dts.orig
#   ...edit $D...
# 2. generate a -p1 patch with a/b headers matching the kernel tree layout
diff -u --label a/$D --label b/$D /tmp/q6a.dts.orig $D \
  > ../../patches/fw-dts/0001-my-change.patch
cd ../.. && PROFILE=7x ./scripts/21-build-fw-dtb.sh
```

**You probably don't need one.** The firmware DTB already describes PCIe0/1,
UFS, SD/eMMC, USB, serial, GPU, both DSPs, the full MDSS/DisplayPort pipeline
and the `radxa,ra620` HDMI bridge; the 6.18 Radxa DTS enables the same minus
HDMI. HDMI in particular is a *kernel driver* option
(`CONFIG_DRM_SIMPLE_BRIDGE=y` for the `radxa,ra620` bridge), not a DTS change.
The one patch we do ship exists because the firmware under-specifies the
FastRPC remote heap — a measured, board-specific gap, not a boot workaround.

> Do not add a DTS patch to chase a boot failure. The DTB was never the boot
> problem; Talos init was dying on an efivarfs mount. Get a UART log first.

> Patching from stage 10 would not work: stage 20 re-fetches the DTS and would
> silently discard it.

### Adding another system extension

1. Extend `scripts/40-build-extension.sh` (or add a sibling script).
2. Pass every extension to the imager in stage 50:

```sh
--system-extension-image 127.0.0.1:5005/siderolabs/qcs6490-npu-dsp:0.1.0 \
--system-extension-image 127.0.0.1:5005/siderolabs/<other>:<tag>
```

---

## Reproducing / verifying a build

```sh
sha256sum -c dist/SHA256SUMS     # image integrity
```

The kernel and DTB are content-addressed and stable; the FAT timestamps inside
the ESP make the raw image not bit-for-bit reproducible between runs, but the
payload SHA-256s are.

To verify the extension really is embedded:

```sh
# ESP → initramfs
mtype -i esp.img ::/initramfs.xz > initramfs.xz
zstd -dc initramfs.xz | grep -a -c 'TRAILER!!!'   # expect 2 (base + extensions)
zstd -dc initramfs.xz | strings | grep -c qcs6490-npu-dsp
```

See [docs/verification/](verification/) for real QEMU boot logs showing
`enabling system extension qcs6490-npu-dsp 0.1.0`.
