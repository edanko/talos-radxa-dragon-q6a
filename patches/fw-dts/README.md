# Firmware-DTB patches

Applied by `scripts/21-build-fw-dtb.sh` (profile `7x`, `DTS_SOURCE=firmware`) to
firmware 260916's own device tree, after it has been decompiled to DTS and
proven to recompile **byte-identical**. So the compiled DTB differs from what
UEFI hands the kernel by *exactly* these patches and nothing else.

The decompiled DTS uses literal phandles rather than labels, so patches
reference nodes as `<0x..>`. `dtc` preserves explicit `phandle` properties on
round-trip, which is what keeps those references stable.

## Active patches

| Patch | Purpose |
| --- | --- |
| `0001-fastrpc-remote-heap.patch` | Give FastRPC a usable DSP remote heap. Two properties: `compatible = "shared-dma-pool"` on `adsp-rpc-remote-heap@c6500000`, and `memory-region = <0x13e>` on the **CDSP** fastrpc node. |

### Why `0001-fastrpc-remote-heap.patch` exists

Firmware 260916's DTB under-specifies the FastRPC remote heap in two ways:

1. It declares `adsp-rpc-remote-heap@c6500000` as a bare `no-map` reserved
   region with **no `compatible`**. The reserved-memory core therefore never
   attaches `rmem_dma_ops` to it, and `of_reserved_mem_device_init_by_idx()`
   returns `-EINVAL` for every fastrpc node — so the kernel logs
   `no reserved DMA memory for FASTRPC` for **both** DSPs, ADSP included.
2. It wires `memory-region` only on the ADSP fastrpc node, not CDSP.

What that costs, measured on hardware with Qualcomm's `fastrpc_test` on the
firmware DTB (`npu-test/results/before-firmware-dtb.log`):

| test | result |
| --- | --- |
| `libcalculator.so` | PASS — runs on the DSP |
| `libmultithreading.so` | PASS |
| `libhap_example.so` | **FAIL**, `HAP_mem` sub-test, `0x80000600`; kernel: `compute-cb@1: unmmap pt … ERROR` |

So plain CDSP sessions work without the heap; **DSP-heap workloads do not**.
That is the class QNN/HTP tensor allocation falls into. The Radxa forum reached
the same conclusion independently
([thread 31078][fr]): the fix that made `fastrpc_test` pass was adding
`memory-region` to *both* fastrpc nodes **and** making the heap a
`shared-dma-pool` — exactly these two properties.

Note the driver reads `memory-region` from the **fastrpc** node itself:
`qcom_glink_match_channel()` sets the rpmsg device's `of_node` to the child of
`glink-edge` whose `qcom,glink-channels` matches, which *is* the fastrpc node.

Upstream's driver has since moved to excluding CDSP from a DT heap altogether
(newer DSP firmware declares heap at attach), so this is a 7.3-era fix. It is
still the right thing for the firmware/DSP payload this board runs.

## Adding a patch

```sh
PROFILE=7x ./scripts/21-build-fw-dtb.sh          # pristine DTS in place
cd work/kernel-src7
D=arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dts
cp $D /tmp/q6a.dts.orig
#   ...edit $D...
diff -u --label a/$D --label b/$D /tmp/q6a.dts.orig $D \
  > ../../patches/fw-dts/0002-description.patch
```

Header paths must be `a/arch/arm64/boot/dts/qcom/...` and `b/...` for `-p1` to
apply at the kernel tree root. Re-run the stage; `--forward` keeps it idempotent.

**Do not add a patch to chase a boot failure.** The DTB was never this board's
boot problem — Talos init was dying on an `efivarfs` mount because the firmware
has no EFI variable store. See `docs/DEBUG-BLACK-SCREEN.md`. Get a UART log
first.

[fr]: https://forum.radxa.com/t/dragon-q6a-fastrpc-npu-fails-fastrpc-ioctl-init-create-returns-0x80000600-on-cdsp/31078
