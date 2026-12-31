# Local kernel patches

Applied by `scripts/10-build-kernel.sh` after Sidero's own kernel patches, with
`patch -p1 --forward` (idempotent on re-runs). Same mechanism as `patches/dts/`.

| Patch | Purpose |
| --- | --- |
| `0001-efi-do-not-create-efivars-mountpoint-without-variable-services.patch` | Firmware 260916 boots via UEFI but returns `EFI_UNSUPPORTED` from `GetNextVariableName`, so the kernel never registers efivar ops. It still created `/sys/firmware/efi/efivars`, though — and Talos init treats that directory's existence as "efivarfs is mountable", tries the mount, gets `EOPNOTSUPP` and aborts before mounting the rootfs (`failed to create root filesystem: unix.Fsopen fstype="efivarfs" failed: operation not supported`). Skip the mountpoint when variable services are missing so Talos's `os.Stat` sees `ENOENT` and moves on. Upstreamable. |
| `0002-soc-add-id-alias-of-soc_id-for-qualcomm-npu-userspace.patch` | Qualcomm's **downstream** kernels expose the numeric SoC ID as `/sys/devices/system/soc/soc0/id`. The proprietary QNN/HTP NPU runtime (the only way to run inference on the CDSP) hard-codes that path and aborts with `No Snapdragon SOC detected` when it is missing — confirmed by native `strace` on the board: `openat("/sys/devices/system/soc/soc0/id") = -1 ENOENT`. Mainline `soc` exposes the same value as `soc_id` and has no `id`. This patch adds `id` as a **true alias** of `soc_id` (same attribute handler, same string, gated on `soc_id` being present) — four one-line additions in `drivers/base/soc.c`, no new information exposed. Needs `CONFIG_QCOM_SOCINFO=y` (set in `config/q6a.config`); as `=m` nothing ever triggers `request_module()` for it. Vendor-userspace compatibility; upstreamable as such. |
