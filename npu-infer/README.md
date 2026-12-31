# ResNet50 inference on the Q6A NPU (QNN HTP backend)

Real neural-network inference on the CDSP/HTP, using Radxa's public example
[`radxa/resnet50_qairt`][ms] (ModelScope): an AIMET-quantized ResNet50 context
for the `6490` SoC, Qualcomm's `qnn-net-run`, the HTP backend with its **v68**
DSP skeleton, and four ImageNet `.raw` inputs with known labels.

## What's in the image

| Layer | From | Note |
|---|---|---|
| DSP payload (`fastrpc_shell_3`, skels) | Debian `hexagon-dsp-binaries-radxa-dragon-q6a` | via `npu-test` base |
| FastRPC userspace | `qualcomm/fastrpc` (BSD-3) → `libadsprpc.so` | symlinked as `libcdsprpc.so`: QNN `dlopen`s that name; it's the same library, and it **loads** (verified: `qnn-net-run v2.37.1` starts) |
| QNN runtime + model | `radxa/resnet50_qairt` / `6490/` | downloaded from ModelScope during image build; proprietary, redistributable via the public repo |
| `resnet50_qairt/` | fetched by `Dockerfile` (`6490/`, `data/`, `scripts/`) | not committed; 9075/8280 trees removed |

## Run on the board

Needs `/dev` + privileged, like `npu-test`. Build (this downloads the
ModelScope sample), push to a registry the node can reach, and adjust the image
reference in `pod.json` to your registry host:

```sh
cd npu-infer && docker build --platform linux/arm64 -t npu-infer:q6a .
docker tag npu-infer:q6a 127.0.0.1:5006/npu-infer:q6a && docker push 127.0.0.1:5006/npu-infer:q6a
# apply npu-infer/pod.json with your kubeconfig; then read the pod log
```

`run.sh` runs `qnn-net-run` with the HTP backend and classifies the four
inputs with `scripts/show_resnet50_classifications.py`.

## Status: WORKING — real inference on the NPU

`qnn-net-run` executes the quantized ResNet50 graph on the CDSP and classifies
all four images correctly (`results/run6-v3.log`):

| input | class | label |
|---|---|---|
| `ILSVRC2012_val_00003441.raw` | 402 | acoustic guitar |
| `ILSVRC2012_val_00008465.raw` | 927 | trifle |
| `ILSVRC2012_val_00010218.raw` | 281 | tabby |
| `ILSVRC2012_val_00044076.raw` | 376 | proboscis monkey |

It is genuinely running on the DSP, not the CPU (`results/run7-proof.log`):
the run opens `/dev/fastrpc-cdsp-secure` and pushes `fastrpc_shell_unsigned_3`
plus `libQnnHtpV68Skel.so` onto the CDSP; ~45–70 ms per image end-to-end.

## What it took (four failures, each a real compatibility gap)

| # | Symptom | Cause | Fix |
|---|---|---|---|
| 1 | `Permission denied` | ModelScope archive stores `qnn-net-run` 0644 | `chmod +x` in the Dockerfile |
| 2 | `No Snapdragon SOC detected` | QNN reads `/sys/devices/system/soc/soc0/id` (downstream-Android path). Mainline exposes it at `/sys/devices/soc0`, and `qcom-socinfo` was `=m` so it never probed | kernel: `CONFIG_QCOM_SOCINFO=y` + `patches/kernel/0002` (`id` alias of `soc_id`); runtime: sysfs shim below for the *path* |
| 3 | `Failed to create transport instance: 4000` | QNN `dlopen`s `libcdsprpc.so` from a **hardcoded list** (`<cwd>`, `/usr/lib[/aarch64-linux-gnu]`, `/lib...`) — it does **not** consult `/usr/local/lib`, where the open `qualcomm/fastrpc` build installs `libadsprpc.so` | symlink `libcdsprpc.so{,.1}` → `libadsprpc.so` into `/usr/lib` and `/usr/lib/aarch64-linux-gnu` |
| 4 | — | — | inference runs |

### The two shims, stated plainly

1. **Library name.** Qualcomm's proprietary runtime expects `libcdsprpc.so`;
   the open `qualcomm/fastrpc` (BSD-3, same codebase) builds `libadsprpc.so`.
   Symlinked. It is a real, working substitute for this workload.
2. **sysfs path.** QNN reads the SoC id from downstream's
   `/sys/devices/system/soc/soc0/id`. Mainline puts the same value at
   `/sys/devices/soc0/`. `run.sh` mounts a tmpfs over `/sys/devices/system`,
   symlinks the real entries back, and materialises `soc/soc0` with values
   copied from the mainline device. Values are not invented — they are read
   from `/sys/devices/soc0`.

A cleaner long-term fix for (2) is a kernel-side change exposing downstream's
path (or a QNN build that probes both); the shim avoids another flash cycle and
is confined to the container.

## Lessons recorded for the next person

* **Pin image tags.** Re-pushing the *same* tag left the node running the old
  digest; use a new tag + `imagePullPolicy: Always`.
* **Trace on the board.** `strace` under qemu user-mode (the amd64 build host)
  fails with `PTRACE_TRACEME: Function not implemented` and silently captures
  nothing — every "it doesn't open X" derived there was false.
* **Pod name lives in `metadata.name`**, not the create URL.
* The cluster needs its `default` ServiceAccount before pods with a token
  mount are admitted; `automountServiceAccountToken: false` avoids the race
  right after `talosctl bootstrap`.
