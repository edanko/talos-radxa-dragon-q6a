# Using the NPU / DSP on the Q6A

How to check that the DSPs are up, how to reach them from a container, and how to
run an actual model.

> Everything here requires the **NPU/DSP image**
> (`metal-arm64-q6a-npu-7x.raw{,.zst}` from the release for firmware 260916+,
> or `metal-arm64-q6a-npu.raw{,.zst}` for 260120; a local build writes them to
> `dist/`). This is the image built by `scripts/50-build-image-with-extension.sh`.
> The plain image has neither the firmware nor the remoteproc/FastRPC modules.

---

## 1. Check that the DSPs booted

The Q6A DTB enables both remoteprocs. After boot, Talos should have probed
`qcom_q6v5_pas` and started the ADSP and CDSP:

```sh
# via the serial console (ttyMSM0, 115200 8N1) or a privileged debug container
cat /sys/class/remoteproc/remoteproc0/firmware
# qcom/qcs6490/radxa/dragon-q6a/adsp.mbn
cat /sys/class/remoteproc/remoteproc0/state
# running

cat /sys/class/remoteproc/remoteproc1/firmware
# qcom/qcs6490/radxa/dragon-q6a/cdsp.mbn
cat /sys/class/remoteproc/remoteproc1/state
# running
```

If `state` is `running` for both, the NPU/DSP complex is alive. This is the same
check the [Yocto bring-up](https://rootcommit.com/2026/board-bring-up-radxa-dragon-q6a-with-mainline-linux-and-yocto/)
uses to confirm the NPU works.

Useful kernel diagnostics:

```sh
dmesg | grep -iE 'remoteproc|q6v5|fastrpc|adsp|cdsp|qcom_scm|smem'
```

Expected fragments:

```text
qcom_q6v5_pas 3700000.remoteproc: registered adsp
qcom_q6v5_pas a300000.remoteproc: registered cdsp
```

## 2. Check FastRPC

FastRPC is the userspace → DSP channel. When `fastrpc.ko` loads and the CDSP is
up, it exposes character devices:

```sh
ls -l /dev/fastrpc-*
# /dev/fastrpc-adsp  /dev/fastrpc-cdsp  /dev/fastrpc-sdsp  ...
```

`/dev/fastrpc-cdsp` is the one the NPU toolchain uses.

If the devices are missing, check that the extension loaded and the modules are
present:

```sh
dmesg | grep -i fastrpc
cat /proc/modules | grep -E 'fastrpc|qcom_q6v5_pas'
```

## 3. Run a model

There is no in-tree userspace for the Hexagon NPU: inference runs through a
DSP-side runtime that you provide.

### Option A — QNN (recommended for NPU)

Qualcomm's **QNN SDK** (Qualcomm AI Engine Direct) has the `qnn-net-run`-style
tooling and the `libQnnHtp.so` HTP backend that targets the Hexagon NPU. It is
proprietary, distributed through Qualcomm's package manager
(`qpm-cli` / `qnn` package), so it is **not** bundled in this image.

Typical flow, from a container that has the QNN SDK installed:

```sh
# 1. cross-compile the model to a QNN context binary on the host
#    (qairt-converter / qnn-context-binary-generator)
# 2. copy it to the node
# 3. run it with the HTP backend against /dev/fastrpc-cdsp
qnn-net-run --backend libQnnHtp.so --input_list input.txt \
            --retrieve_context model.bin
```

The HTP backend finds the DSP through FastRPC automatically — no extra plumbing
is needed once `/dev/fastrpc-cdsp` exists.

### Option B — TFLite / ONNX via SNPE

Same story: SNPE's `libSnpeHtpV68Skel.so` talks to the Hexagon via FastRPC. Use
the HTP runtime and the CDSP.

### Option C — hexagonrpc (open source, for the ADSP/sensor side)

[`linux-msm/hexagonrpc`](https://github.com/linux-msm/hexagonrpc) is a small
FastRPC ioctl wrapper plus a reverse tunnel. It is a good reference for how
`/dev/fastrpc-*` is used (it targets the sensor DSP, not the NPU, but the
transport is identical):

```sh
git clone https://github.com/linux-msm/hexagonrpc
meson setup build && ninja -C build && sudo ninja -C build install
```

---
## 4. Reaching the DSP from Kubernetes

Talos is immutable; the usual way to run accelerator work is a privileged pod
that bind-mounts the device nodes. FastRPC devices are not managed by the device
plugin framework, so a simple hostPath mount is enough:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: npu-demo
spec:
  containers:
    - name: qnn
      image: registry.example.com/qnn-app:latest
      securityContext:
        privileged: true          # required for /dev/fastrpc-* + DMA-BUF
      volumeMounts:
        - name: fastrpc
          mountPath: /dev/fastrpc-cdsp
        - name: fastrpc-adsp
          mountPath: /dev/fastrpc-adsp
        - name: dri                 # only if the DRM/GPU extension is added
          mountPath: /dev/dri
  volumes:
    - name: fastrpc
      hostPath: { path: /dev/fastrpc-cdsp }
    - name: fastrpc-adsp
      hostPath: { path: /dev/fastrpc-adsp }
    - name: dri
      hostPath: { path: /dev/dri }
```

Notes:

* `privileged: true` is the pragmatic option (the same approach the
  [Sidero GPU extension article](https://gluo.be/creation-of-sidero-labs-omni-system-extension/)
  uses for `/dev/dri`). A tighter setup would add the device cgroup rules and the
  `dma_heap`/`ion` nodes explicitly.
* The DSP firmware and modules live on the host (`/usr`), not in the pod, so the
  container only needs the userspace runtime (QNN/SNPE) and your model.
* Models are loaded from the DSP's own memory; large models are limited by the
  CDSP carveout in the DTB (`cdsp@8e000000`, see the `reserved-memory` node).

## 5. Sanity check helper

A tiny script to run over serial (or in a debug pod) and print the whole DSP
state at once:

```sh
#!/bin/sh
echo "== kernel =="; uname -r
echo "== modules =="; cat /proc/modules | grep -E 'fastrpc|q6v5|remoteproc' || echo "none"
for r in /sys/class/remoteproc/remoteproc*; do
    [ -e "$r" ] || continue
    printf '%s: %-9s fw=%s\n' "$(basename "$r")" \
        "$(cat "$r/state")" "$(cat "$r/firmware")"
done
echo "== fastrpc =="; ls -l /dev/fastrpc-* 2>/dev/null || echo "no fastrpc devices"
echo "== dmesg =="; dmesg | grep -iE 'q6v5|remoteproc|fastrpc' | tail -20
```

Expected on a healthy Q6A:

```text
remoteproc0: running   fw=qcom/qcs6490/radxa/dragon-q6a/adsp.mbn
remoteproc1: running   fw=qcom/qcs6490/radxa/dragon-q6a/cdsp.mbn
/dev/fastrpc-adsp
/dev/fastrpc-cdsp
```

---

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| No `/sys/class/remoteproc` at all | NPU/DSP extension not in the image, or `REMOTEPROC` not enabled |
| `remoteproc` state `offline` / firmware load error | firmware missing at the exact DTB path, or `QCOM_SCM`/`SMEM` broken |
| `fastrpc` devices missing but DSP running | `fastrpc.ko` not loaded (check extension contents) |
| `qcom_q6v5_pas` fails to load module | module CRCs do not match the kernel — the extension was built against a different kernel tree |
| DSP boots but userspace cannot open the device | permission/privileged container, or QNN SDK version mismatch |

See [docs/EXTENSIONS.md](EXTENSIONS.md) for what the extension contains and how it
is built, and [docs/UPDATE-UPGRADE.md](UPDATE-UPGRADE.md) for how to ship a new
version of it.
