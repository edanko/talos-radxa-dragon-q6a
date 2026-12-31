# Updating and upgrading

This image is **not** a stock Talos image: it boots via a plain systemd-boot
entry with an explicit DTB instead of the UKI that Talos normally installs.
That has direct consequences for how you update it.

---

## TL;DR — the three update paths

| What you want | How |
| --- | --- |
| New kernel / new Talos version / new extension | **rebuild the image, update the ESP** (or reflash) |
| `talosctl upgrade` | ⚠️ **not supported** — its install step must write UEFI boot variables, and this firmware has no EFI variable services (see below) |
| Preserve Kubernetes state while updating the OS | update the **ESP only** (kernel + initramfs + DTB), leave META/STATE/EPHEMERAL alone |

> **Which profile?** `scripts/common.sh` supports `PROFILE=6.18` (Talos v1.14,
> Linux 6.18.65, the build default) and `PROFILE=7x` (Talos v1.15,
> Linux 7.3.10). **The board currently runs `PROFILE=7x`**, and that is the
> profile all the operational docs assume: firmware-supplied DTB plus
> `patches/fw-dts/`, and the extension carrying signed modules. Use
> `PROFILE=7x` on every stage unless you deliberately want the 6.18 line.

---

## Why `talosctl upgrade` is not supported

`talosctl upgrade -i <image>` pulls an **installer image** and hands the install
to Talos. The installer supplies these assets:

```
/usr/install/<arch>/vmlinuz            kernel
/usr/install/<arch>/initramfs.xz       initramfs
/usr/install/<arch>/vmlinuz.efi        UKI
/usr/install/<arch>/systemd-stub.efi
/usr/install/<arch>/systemd-boot.efi
```

On the Q6A this breaks for two independent reasons. **Either one alone is
fatal.**

### 1. The firmware has no EFI variable services (the hard blocker)

Firmware 260916 returns `EFI_UNSUPPORTED` from `GetNextVariableName`; there is
no runtime-properties table and no usable variable store. That is the whole
reason this project carries a kernel patch — Talos init used to die mounting
`efivarfs` (see [`DEBUG-BLACK-SCREEN.md`](DEBUG-BLACK-SCREEN.md)).

Talos finishes both install and upgrade in `Config.setup()`
(`internal/app/machined/pkg/runtime/v1alpha1/bootloader/sdboot/sdboot.go`),
whose own comment is *"Writes down the UKI and updates the EFI variables."*
Its first action is:

```go
WriteVariable(LoaderEntryDefaultName, ukiFileName)   // -> efivarfs.NewFilesystemReaderWriter
WriteVariable(LoaderConfigTimeoutName, "5")          // -> same
efiRW, err := efivarfs.NewFilesystemReaderWriter(true)
if err != nil { return nil, err }
CreateBootEntry(efiRW, blkidInfo, ...)               // Boot#### / BootOrder
```

On this board `/sys/firmware/efi/efivars` **does not exist**, so the very first
call fails. There is no `InstallOptions` field to skip boot-entry creation.

Ordering in `sdboot.Upgrade()` makes that failure **non-destructive** — the
efivar write happens *before* old UKIs are removed and before `copyAssets()`
writes the new one, so the ESP is left intact (Talos even points the default
entry at the booted UKI first, precisely so an interrupted upgrade still boots).
It is still not a safety net: `--drain` will already have cordoned and evicted
workload, and on any firmware that *did* provide variable services the command
would proceed to write a stock kernel over ours.

Our image sidesteps all of this by being assembled **offline** as a plain
systemd-boot **Type #1** layout (`vmlinuz`, `initramfs.xz`, DTB and
`loader/entries/*.conf` written straight into the ESP). Nothing in the boot path
touches efivars.

### 2. The stock installer carries someone else's kernel

A stock Sidero installer ships Sidero's kernel: no efivars patch, no
`socinfo`/`id` alias, and modules signed with a key our kernel does not trust.
Installing it produces a board that panics on `efivarfs` before the rootfs —
the exact failure this project started from.

### 3. Device tree (profile-dependent)

For **`PROFILE=6.18`** the boot path deliberately passes an explicit
6.18-matched DTB; a stock upgrade would drop it. For **`PROFILE=7x`** the DTB
comes from firmware 260916 plus `patches/fw-dts/` (the FastRPC remote heap
fix) — a stock upgrade would drop that too, and NPU sessions would regress.

Treat the OS as **immutable and reflashed/rebuilt**, not upgraded in place.

> If firmware ever gains EFI variable services *and* the patches below land
> upstream, stock install/upgrade could become viable — but a custom installer
> image would still be needed, because Talos writes a UKI and the UKI embeds a
> DTB in its `.dtb` section (that DTB would have to be ours).

---

## Path A — full rebuild + reflash (simplest)

Use when you change the kernel version, Talos version, board DTS, or extensions.

```sh
# 1. (optional) bump versions in scripts/common.sh, e.g.
#    TALOS_VERSION=v1.15.0  PKGS_REF=v1.15.0-11-g5d965ca

# 2. rebuild everything
./scripts/build.sh                        # kernel + DTB + base image
./scripts/40-build-extension.sh           # NPU/DSP extension (if used)
./scripts/50-build-image-with-extension.sh

# 3. reflash
zstd -d dist/metal-arm64-q6a-npu.raw.zst -o talos.raw
sudo dd if=talos.raw of=/dev/sdX bs=4M status=progress conv=fsync
```

**This erases everything on the target device**, including the Talos
`EPHEMERAL` volume (container images, pod data) and `STATE`.

Before reflashing, preserve what you need:

```sh
# machine config lives on the node; keep a copy
talosctl -n <node> get mc --output yaml > machine-config.yaml
# back up anything on EPHEMERAL you care about
```

After reflashing, Talos boots into maintenance mode and you re-apply the config:

```sh
talosctl -n <node> apply-config --insecure -f machine-config.yaml
```

---

## Path B — ESP-only update (preserves cluster state)

Use when the **partition layout does not change** — i.e. same Talos major/minor,
same kernel generation — and you only need a new kernel, DTB, initramfs or
extension set. This rewrites only the EFI System Partition and leaves
`META`, `STATE` and `EPHEMERAL` untouched, so the node keeps its identity and
workloads.

### B.1 From a workstation (device attached)

```sh
# figure out the ESP partition of the target disk, e.g. /dev/sdX1
lsblk -o NAME,SIZE,FSTYPE,PARTLABEL /dev/sdX

# mount it (or use mtools directly on the partition)
sudo mkdir -p /mnt/esp
sudo mount /dev/sdX1 /mnt/esp

# replace only the boot payload
# PROFILE=7x paths (the board's current profile):
sudo cp work/kernel-src7/arch/arm64/boot/vmlinuz.efi           /mnt/esp/vmlinuz
sudo cp work/extension-stage/initramfs-with-ext.xz             /mnt/esp/initramfs.xz
sudo cp work/kernel-src7/arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dtb \
                                                                 /mnt/esp/qcs6490-radxa-dragon-q6a.dtb
# PROFILE=6.18 uses work/kernel-src/... for all three paths.
sudo cp config/esp/entries/talos.conf                          /mnt/esp/loader/entries/talos.conf
sudo cp config/esp/loader.conf                                 /mnt/esp/loader/loader.conf

Or take the three payload files straight out of the image you just built, which
cannot get out of step with the build tree:

```sh
E=work/image/esp-uki.img
mcopy -i $E -o ::/vmlinuz        /mnt/esp/vmlinuz
mcopy -i $E -o ::/initramfs.xz   /mnt/esp/initramfs.xz
mcopy -i $E -o ::/qcs6490-radxa-dragon-q6a.dtb /mnt/esp/qcs6490-radxa-dragon-q6a.dtb
```
sync
sudo umount /mnt/esp
```

> The extent-based cpio in the initramfs does not care about file placement, so
> plain file replacement is enough — no need to rewrite the whole ESP image.

### B.2 From the running node (no disk removal)

On this image the ESP is **not mounted at runtime**: `/boot` exposes only an
`EFI/` directory and there is no `/system/boot`, so `talosctl copy` cannot write
the boot payload. The ESP partition itself is free, however, and a privileged
`talosctl debug` container can mount it through `/dev/nvme0n1p1`. Because no
running filesystem is using it, that is safe while the node runs.

```sh
# Inspect the unmounted ESP and current payload (read-only):
talosctl debug docker.io/library/alpine:3.21 --nodes <node> --namespace system \
  --args=/bin/sh --args=-c \
  --args='mkdir -p /mnt/esp; mount -t vfat -o ro /dev/nvme0n1p1 /mnt/esp; ls -l /mnt/esp; umount /mnt/esp'
```

For the write, back up every file from the read-only mount first. Then mount it
`rw`, copy the new payload in (serve a tar over LAN and fetch it with `wget`,
for example), `sync`, verify the payload hashes against the build outputs, and
unmount before rebooting. The v1.15.0-rc.0 → v1.15.0 upgrade used exactly this
method; only `vmlinuz`, `initramfs.xz`, the DTB and loader files were replaced,
and `STATE` / `EPHEMERAL` were never mounted or modified.

### B.3 Verify before rebooting

```sh
# on the attached partition
mdir -i /dev/sdX1 ::/            # or check the mounted ESP
mtype -i /dev/sdX1 ::/loader/entries/talos.conf
sha256sum /mnt/esp/vmlinuz /mnt/esp/initramfs.xz
```

Then reboot and watch the serial console (115200 8N1, `ttyMSM0`). You should see
the kernel boot and, with the NPU/DSP image, the line:

```
[talos] [initramfs] enabling system extension qcs6490-npu-dsp 0.1.0
```

---

## Bumping the Talos version

Four values move together. Getting one wrong produces a build that looks fine
and fails on the board, so work through them in this order — each is derived
from the previous.

```
TALOS_VERSION  ->  PKGS_REF  ->  LINUX_VERSION + LINUX_SHA256
                              ->  KERNEL_PATCHES (the pkgs patch list)
```

### 1. Talos tag → pkgs ref

```sh
curl -s https://raw.githubusercontent.com/siderolabs/talos/<tag>/Makefile | grep '^PKGS'
```

Use the exact `PKGS` value from that tag's `Makefile`: it may be a plain tag
(`v1.15.0-rc.0` pinned `v1.15.0`) or a post-tag commit (the final `v1.15.0`
pins `v1.15.0-11-g5d965ca`). Do not assume the pkgs tag equals the Talos tag.

### 2. pkgs ref → kernel version

The kernel version is not in `common.sh`'s provenance — read it from the pkgs
ref's kernel config header:

```sh
curl -s https://raw.githubusercontent.com/siderolabs/pkgs/<PKGS_REF>/kernel/build/config-arm64 \
  | head -n 4        # -> "# Linux/arm64 7.3.10 Kernel Configuration"
```

### 3. kernel version → checksum

The build verifies the tarball, so this must be the real value:

```sh
curl -s https://cdn.kernel.org/pub/linux/kernel/v7.x/sha256sums.asc | grep linux-7.3.10.tar.xz
```

### 4. pkgs ref → patch list

`KERNEL_PATCHES` in `scripts/common.sh` must mirror **exactly** what that pkgs
tag ships, or the build dies applying a patch that no longer exists:

```sh
curl -s "https://api.github.com/repos/siderolabs/pkgs/contents/kernel/build/patches?ref=<PKGS_REF>" \
  | grep -o '"name": "[^"]*.patch"' | cut -d'"' -f4
```

The set is per kernel generation and can change after a pkgs tag: between the
rc.0 pin (`v1.15.0`) and the final release pin (`v1.15.0-11-g5d965ca`),
`0018-efistub-x86-…` and `0019-net-virtio-…` were dropped and tegra/errata
patches were added.

### 5. Rebuild and let the script check your work

`10-build-kernel.sh` now fails loudly instead of silently losing a feature:

* every patch in `common.sh:KERNEL_PATCHES` plus `patches/kernel/*.patch` must apply;
* a **platform** option check (`ARCH_QCOM`, `PINCTRL_SC7280`, …);
* a **project-critical** option check naming what each symbol is for
  (`QCOM_SOCINFO` → NPU, `INTERCONNECT_QCOM_OSM_L3` → cpufreq, `USB_HID` → taint,
  `QCOM_FASTRPC`/`QCOM_Q6V5_PAS`/`DRM_MSM` → GPU+NPU backend, …).

A symbol renamed upstream shows up here, not as a dead feature on the board.

### 6. Kubernetes version is independent

Talos rc.0 defaults to Kubernetes **1.38.0-rc.0**, but the machine config pins
its own component images:

```yaml
KubeletConfig:  image: ghcr.io/siderolabs/kubelet:v1.37.1
KubeAPIServerConfig: image: registry.k8s.io/kube-apiserver:v1.37.1
```

**This project stays on 1.37.1 deliberately** — it is the version the cluster has
actually been exercised on, and the Talos bump does not require a k8s bump
(Talos supports 6 minor versions back). Bump these only as a separate, tested
change.

> Talos major version jumps can change the disk layout. Before shipping a new
> major, diff the partition layout (see `SkipDataPartitions` in
> `pkg/machinery/imager/quirks`).

## Bumping the kernel version only

Keep the Talos side fixed and override just the kernel:

```sh
# 6.18 profile
LINUX_VERSION=6.18.70 LINUX_SHA256=<sha> ./scripts/10-build-kernel.sh
# 7x profile (what the board runs now)
PROFILE=7x LINUX_VERSION=7.3.10 LINUX_SHA256=42d0e97a7573f377b98f372b69a71c4e7551c9694937917134f076d4961030a1 \
  ./scripts/10-build-kernel.sh
```

On `PROFILE=7x` the kernel tree is `work/kernel-src7` and the DTB comes from
`20-build-dtb.sh` → `21-build-fw-dtb.sh` (firmware DTB + `patches/fw-dts/`), so
a kernel bump does **not** need a new board DTS. On `PROFILE=6.18` the board
DTS is fetched from Radxa's tree and must match that kernel generation.

Update `LINUX_SHA256` in `scripts/common.sh` to the real checksum, otherwise the
build stops at the integrity check (by design).

Caveats:

* Sidero's patches in `common.sh:KERNEL_PATCHES` are written for 6.18.x. A larger
  jump may need patches dropped/refreshed.
* The firmware's **embedded** DTB (if you ever rely on it instead of ours) is
  matched to 6.17/6.18 — another reason this image always passes its own DTB.

## Updating the NPU/DSP extension

The extension version lives in
[`extension/qcs6490-npu-dsp/manifest.yaml`](../extension/qcs6490-npu-dsp/manifest.yaml).

```sh
# bump version in manifest.yaml, then
./scripts/40-build-extension.sh
./scripts/50-build-image-with-extension.sh   # re-bake into the initramfs
```

Because extensions are baked into the initramfs at **image build time**, you
cannot hot-add or update an extension on a running node — you rebuild and
replace the initramfs (Path B) or reflash (Path A).

> Talos normally supports installing extensions at boot via
> `talosctl upgrade --system-extension` or an Image Factory schematic. Those
> paths ultimately rewrite the boot assets (UKI), which is exactly what does not
> work here, so extensions are pinned into the image instead.

---

## Rollback

Keep the previous image. Rollback == reflash or ESP-restore with the old
`vmlinuz` / `initramfs.xz` / DTB set.

```sh
# before updating, snapshot the working ESP payload
mkdir -p backup-esp && cp -a /mnt/esp/. backup-esp/
```

---

## Upgrade checklist

- [ ] Read the Talos [release notes](https://github.com/siderolabs/talos/releases)
      for the target version.
- [ ] Confirm the target pkgs ref still builds kernel 6.18.x (or plan a DTB step).
- [ ] Re-run `10`–`20`, check `scripts/10-build-kernel.sh`'s config sanity output.
- [ ] Rebuild extension (`40`) and image (`50`).
- [ ] Test-boot the new image on a spare SD card **before** touching production.
- [ ] **Back up your machine config (`controlplane.yaml` / `talosctl get mc`)** —
      it carries the cluster PKI, the NVMe `UserVolumeConfig`, the audit
      policy, kubelet log limits and CPU manager settings. A reflash is fully
      recoverable from it.
- [ ] Back up anything on the NVMe volume: it is re-provisioned from scratch.
- [ ] Update ESP or reflash.
- [ ] Re-apply machine config if the node came up in maintenance mode, then
      `talosctl bootstrap`.
- [ ] **Run `TALOSCONFIG=<talosconfig> scripts/90-verify-node.sh <ip>`
      and require `failed=0`.** It checks every fix that has silently regressed
      before: efivars patch, `modules.builtin` ownership, kernel taint,
      `socinfo`/`soc0 id`, cpufreq, GPU cooling, both FastRPC remote heaps,
      r8169 firmware, 12/12 compute-cb.
- [ ] Re-apply `config/storage/local-path-provisioner.yaml` and the privileged
      PSA label on `local-path-storage`.
- [ ] Re-run the NPU check (`npu-test/`) and, if used, inference (`npu-infer/`).
