# System extensions and board features

How the NPU/DSP support is packaged, what else is enabled on the Q6A, and an
honest assessment of the remaining board features (GPU/HDMI, Wi-Fi/BT, audio,
cameras).

---

## How Talos system extensions work

A Talos system extension is an ordinary OCI container image with exactly two
top-level entries:

```text
/manifest.yaml
/rootfs/...
```

* `manifest.yaml` — `v1alpha1`, with `metadata.{name,version,author,description}`
  and `compatibility.talos.version`.
  (Parsed by `pkg/machinery/extensions/load.go`; any other top-level entry is
  rejected.)
* `rootfs/` — overlaid onto the Talos `/usr` at boot.

Extensions are consumed as image references, e.g.
`--system-extension-image <registry>/<name>:<tag>`, and are **baked into the
initramfs at image build time**, not installed at runtime. For kernel-module
extensions the imager additionally merges the modules and regenerates
`modules.dep` (`internal/pkg/extensions/kernel_modules.go`).

This is the same mechanism the official `siderolabs/extensions` repo uses for its
`drm/vc4`, `drm/amdgpu`, `storage/nfsd` etc. The layout in this repo follows it
exactly (`pkg.yaml` → our `scripts/40-build-extension.sh`).

### Why the modules must come from *our* kernel tree

Talos builds modules with `CONFIG_MODVERSIONS=y`. Each module records a CRC of
every kernel symbol it uses, and the kernel refuses to load modules whose CRCs do
not match. Stock Talos modules were built from the stock config, so their CRCs do
not match this custom kernel (measured: 296/429 differ).

Therefore any extension that ships kernel modules **must build them with the same
kernel** (`PKG_KERNEL` in Sidero's terms). Ours are compiled from
`work/kernel-src` (6.18) or `work/kernel-src7` (7x), exactly the kernel in the
image — so they load.

---

## The NPU / DSP extension

**Name:** `qcs6490-npu-dsp`
**Source:** [`extension/qcs6490-npu-dsp/`](../extension/qcs6490-npu-dsp/)
**Build:** `scripts/40-build-extension.sh`
**Image:** `127.0.0.1:5005/siderolabs/qcs6490-npu-dsp:0.1.0`

### What the Q6A actually has

The QCS6490 ("Kodiak") contains:

* **Hexagon 770 NPU**, ~12 TOPS
* **Adreno 643 GPU** (device tree models it as `qcom,adreno-635.0`, a660 family)
* **ADSP** — audio/sensor DSP
* **CDSP** — compute DSP, the backend the NPU toolchain actually targets

The NPU is not driven directly: userspace talks to the **CDSP** through
**FastRPC**, and QNN/SNPE run the model on the DSP. So "NPU support" ==
`remoteproc` + `fastrpc` + CDSP firmware + a userspace runtime.

### What the extension contains

Firmware (`/rootfs/usr/lib/firmware/…`) — taken from upstream `linux-firmware`,
which already ships the Q6A-specific paths:

| Path | Size | Purpose |
| --- | --- | --- |
| `qcom/qcs6490/radxa/dragon-q6a/adsp.mbn` | 9.4 MB | ADSP image |
| `qcom/qcs6490/radxa/dragon-q6a/cdsp.mbn` | 3.4 MB | CDSP image (NPU backend) |
| `qcom/qcs6490/radxa/dragon-q6a/adspr.jsn`, `cdspr.jsn`, `adspua.jsn` | < 1 KB | firmware metadata |
| `qcom/qcm6490/a660_zap.mbn` | 1.0 MB | Adreno zap shader |
| `qcom/a660_gmu.bin`, `qcom/a660_sqe.fw` | 98 KB | Adreno GMU/SQE firmware |

The `adsp.mbn` / `cdsp.mbn` paths are not a choice — they are literally what the
board DTS requests:

```dts
remoteproc@3700000 { compatible = "qcom,sc7280-adsp-pas";
                     firmware-name = "qcom/qcs6490/radxa/dragon-q6a/adsp.mbn"; };
remoteproc@a300000 { compatible = "qcom,sc7280-cdsp-pas";
                     firmware-name = "qcom/qcs6490/radxa/dragon-q6a/cdsp.mbn"; };
```

Kernel modules (`/rootfs/usr/lib/modules/<kernel-release>/kernel/…`, for example
`6.18.65-talos` or, on the current 7x profile, `7.3.10-talos`):

| Module | Purpose |
| --- | --- |
| `drivers/remoteproc/qcom_q6v5_pas.ko` | PAS remoteproc driver for ADSP/CDSP |
| `drivers/remoteproc/qcom_q6v5.ko` | common Q6V5 helpers |
| `drivers/remoteproc/qcom_common.ko` | shared remoteproc helpers |
| `drivers/remoteproc/qcom_pil_info.ko` | PIL info |
| `drivers/soc/qcom/mdt_loader.ko` | MDT/MBN firmware loader |
| `drivers/misc/fastrpc.ko` | FastRPC (`/dev/fastrpc-*`) |
| `drivers/gpu/drm/msm/msm.ko` | Adreno GPU (render node) |
| `drivers/gpu/drm/drm_exec.ko`, `drm_gpuvm.ko` | DRM exec / GPUVM helpers |
| `drivers/gpu/drm/scheduler/gpu-sched.ko` | DRM scheduler |
| `drivers/soc/qcom/ubwc_config.ko` | Qualcomm UBWC config |

The list is not hand-maintained: `scripts/40-build-extension.sh` stages every
module the kernel build produced, runs `depmod`, and ships the **transitive
dependency closure** of the root modules (`qcom_q6v5_pas`, `fastrpc`, `msm`).
Enabling another driver in the kernel config therefore pulls its modules in
automatically.

Everything the DSP modules depend on is **built into the kernel** (not shipped):
`QCOM_SMEM`, `QCOM_SMP2P`, `QCOM_SMSM`, `RPMSG_QCOM_GLINK{,_SMEM}`,
`HWSPINLOCK_QCOM`, `QCOM_SCM`, `REMOTEPROC`. The DRM helpers are already built-in
too; only `drm_exec`/`drm_gpuvm`/`gpu-sched` are modular.

### Verification performed

Booted in QEMU with the extension baked in on the current 7x profile
([log](verification/qemu-boot-7x-kernel7310-talos1150.log)):

```text
[talos] [initramfs] booting Talos v1.15.0
[talos] [initramfs] enabling system extension modules.dep 7.3.10-talos
[talos] [initramfs] enabling system extension qcs6490-npu-dsp 0.1.0
[talos] [initramfs] bind mounting /usr/lib/firmware
```

And the initramfs structure was inspected: two concatenated cpio archives
(base + extensions), with `extensions.yaml` listing `qcs6490-npu-dsp` and a
Talos-generated `modules.dep` extension.

The 6.18 profile's earlier test is in
[qemu-boot-with-npu-extension.log](verification/qemu-boot-with-npu-extension.log).
On v1.15.0 hardware, the verifier confirmed ADSP and CDSP `running`,
`/dev/fastrpc-*` present, and 12/12 CDSP compute-cb devices; the FastRPC test
passed all 3/3 tests ([log](verification/npu-fastrpc-v1.15.0-kernel7310.log)).
Real NPU inference is still unrun.

---

## Board feature status

### Enabled and verified in the kernel config

| Feature | Driver | State |
| --- | --- | --- |
| NVMe (PCIe0) | `PCIE_QCOM`, `BLK_DEV_NVME=y` | ✅ built-in |
| Gigabit Ethernet (RTL8168 on PCIe1) | `R8169=y`, `PCIE_QCOM`, `PHY_QCOM_QMP_PCIE` | ✅ built-in |
| SD / eMMC | `MMC_SDHCI_MSM=y` | ✅ built-in |
| UFS | `SCSI_UFS_HCD/QCOM=y`, `PHY_QCOM_QMP_UFS` | ✅ built-in |
| USB | `USB_XHCI_*`, `DWC3_QCOM`, QMP combo PHY | ✅ built-in |
| Serial console | `SERIAL_QCOM_GENI_CONSOLE=y` (`ttyMSM0`) | ✅ built-in |
| Thermal | `QCOM_TSENS`, `QCOM_CPR` | ✅ built-in |
| Watchdog | `QCOM_WDT` | ✅ built-in |
| ADSP/CDSP remoteproc + FastRPC | extension modules | ✅ via extension |

### GPU (Adreno 643) and HDMI — enabled

The GPU is present and enabled in the DTB (`gpu@3d00000`, `status = "okay"`,
`compatible = "qcom,adreno-635.0"` — an a660-family part). Mainline 6.18 supports
a635/a660 (`a6xx_catalog.c`: *"These are for a635 and a660"*) and sc7280 DPU.

This image **ships the driver**: `CONFIG_DRM_MSM=m` plus the DRM modules are in
the extension and the firmware is included:

| Module | Purpose |
| --- | --- |
| `drivers/gpu/drm/msm/msm.ko` | MSM DRM driver (GPU + display) |
| `drivers/gpu/drm/drm_exec.ko`, `drm_gpuvm.ko` | DRM exec / GPUVM helpers |
| `drivers/gpu/drm/scheduler/gpu-sched.ko` | DRM scheduler |
| `drivers/soc/qcom/ubwc_config.ko` | Qualcomm UBWC configuration |

Firmware (shipped): `qcom/qcs6490/a660_zap.mbn`, `qcom/a660_gmu.bin`,
`qcom/a660_sqe.fw`.

**HDMI output is enabled.** Mainline 6.18 has the whole Q6A display chain, and
the board DTS already turns it on:

| Piece | Node | Driver |
| --- | --- | --- |
| Display subsystem | `display-subsystem@ae00000` (`okay`) | `msm.ko` |
| DisplayPort controller | `displayport-controller@ae90000` (`okay`) | `DRM_MSM_DP=y` |
| DP lanes | `&mdss_dp_out { data-lanes = <0 1> }` | — |
| QMP USB3/DP phy (DP alt-mode) | `phy@88e8000` (`okay`) | `PHY_QCOM_QMP_COMBO=y` |
| HDMI bridge | `hdmi-bridge`, `compatible = "radxa,ra620"` | `DRM_SIMPLE_BRIDGE=y` |
| HDMI connector | `hdmi-connector`, `type = "a"` | `DRM_DISPLAY_CONNECTOR=y` |
| HPD pin | `dp_hot_plug_det` (GPIO47) | pinctrl |

The one thing that was missing was the driver for the `radxa,ra620` bridge.
Mainline already supports it in `drivers/gpu/drm/bridge/simple-bridge.c`
(registered as `DRM_MODE_CONNECTOR_HDMIA`), it just was not compiled. It is now
enabled with `CONFIG_DRM_SIMPLE_BRIDGE=y`.

Note the board DTS also `/delete-property/ orientation-switch` on `usb_1_qmpphy`
— the DP alt-mode orientation switch is not used, which matches a fixed
DP→HDMI bridge wiring.

Verify on the board:

```sh
ls -l /dev/dri/                      # card0, renderD128
dmesg | grep -iE 'msm|adreno|drm|ra620|hdmi'
cat /sys/class/drm/card0-HDMI-A-1/status   # "connected" with a monitor
```

**This is the one area where a DTS patch would be needed** if you want eDP or a
DSI panel instead: enable `edp@aea0000` / `dsi@ae94000` and add the panel node.
See [`patches/dts/README.md`](../patches/dts/README.md).

### Wi-Fi / Bluetooth (AIC8800) — not included

The board has a Quectel FCU760K module built on the **AIC8800 USB** chipset:

```dts
wifi@4 { compatible = "usba69c,8d80"; status = "disabled"; };
```

Assessment:

* AIC8800 is **USB**, not PCIe/SDIO, so it is not a DT-integrated peripheral —
  the node above is only optional board wiring.
* There is **no mainline driver** in 6.18. The vendor driver is out-of-tree and
  partially reverse-engineered.
* Enabling it would need: the out-of-tree module built against *this* kernel
  (so shipped in an extension, same as the DSP modules), the AIC8800 firmware
  blobs, and `status = "okay"` on the node.

**Recommendation:** not worth it for a server node. Use the wired RTL8168
Gigabit Ethernet. Documented here so the decision is explicit rather than a
silent gap.

### Audio — not included

`lpass`/`lpassaudiocc` and the SC7280 sound macros are present in the DTB and
`SC_LPASSCC_7280` is enabled, but the full audio stack (ASoC card, `q6apm`,
`q6prm`, LPASS pinctrl) is not configured and there is no userspace. Irrelevant
for a Kubernetes node.

### Cameras — not included

`camss` is in the DTB but `VIDEO_QCOM_CAMSS`, ISP and CSIPHY are not enabled.
Out of scope.

### NPU-adjacent: ISP / VPU

Not enabled. Video encode/decode (`venus`/`iris`) works on mainline 7.0 per the
Yocto bring-up, but needs additional drivers and is outside the current scope.

---

## Summary: what to include in a "board OS"

| Feature | Verdict | Why |
| --- | --- | --- |
| Ethernet, NVMe, SD/eMMC, UFS, USB, serial | **include (done)** | required to boot and be useful |
| ADSP + CDSP + FastRPC + NPU firmware | **include (done, this extension)** | the board's headline feature |
| Adreno GPU + HDMI | **include (done)** | `DRM_MSM` + `a660` firmware + RA620 bridge |
| HDMI output | **include (done)** | DP → `radxa,ra620` bridge; `DRM_SIMPLE_BRIDGE=y` |
| Wi-Fi / BT (AIC8800) | not worth it | out-of-tree USB driver, no mainline support |
| Audio, cameras | out of scope | unrelated to a Kubernetes node |
