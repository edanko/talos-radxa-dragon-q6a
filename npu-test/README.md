# NPU / CDSP functional test

Runs Qualcomm's `fastrpc_test` against the board's CDSP (FastRPC domain 3) to
prove the NPU path end-to-end at the FastRPC layer: HLOS stub → kernel
`fastrpc` driver → DSP shell → skeleton → back. No QNN/QAIRT SDK needed.

## What's in the image

A FastRPC session on the CDSP needs two halves, from two legitimate sources:

| Half | Source | Provides |
| --- | --- | --- |
| DSP payload | Debian `hexagon-dsp-binaries-radxa-dragon-q6a` (`non-free-firmware`) | `fastrpc_shell_3`, `fastrpc_shell_unsigned_3`, CDSP skeletons |
| HLOS userspace | [qualcomm/fastrpc][q] (BSD-3), built from source in the image | `fastrpc_test`, stubs, `libadsprpc` (linked statically into the test), v68 skeletons |

Debian's package is the cleanest source of the DSP payload: it is built for
exactly this board, is current, and avoids Radxa's archived board APT host.
The upstream kernel driver `misc/fastrpc` (ours, `CONFIG_FASTRPC=m`) is the
kernel half.

## Build

```sh
cd npu-test
docker build --platform linux/arm64 -t npu-test:q6a .
```

~10 min under arm64 emulation. The result is self-contained; nothing is
installed on the host.

## Run

The pod needs the host's `/dev` (for `/dev/fastrpc-cdsp`) and must be
privileged, because the container device cgroup otherwise denies the FastRPC
and DRM nodes (`Operation not permitted`) even with a hostPath mount.

Deliver the image to the node however you already deliver images. On a stock
Talos node the simplest way is a LAN registry (replace `192.168.1.217:5006`
with a registry host your node can reach):

```sh
docker run -d --name reg -p 5006:5000 registry:2
docker tag npu-test:q6a 127.0.0.1:5006/npu-test:q6a && docker push 127.0.0.1:5006/npu-test:q6a
# tell the node to trust it (plain HTTP), no reboot:
talosctl apply-config --nodes <ip> --mode no-reboot \
  -p @reg-patch.yaml -f controlplane.yaml      # machine.registries.mirrors
```

Then a privileged pod mounting `/dev` and `/sys`, running:

```
fastrpc_test -d 3 -U 1 -t linux -a v68
```

* `-d 3` CDSP · `-U 1` unsigned PD · `-a v68` the QCS6490 Hexagon arch.

`npu-test-pod.json` is the manifest used for the recorded runs.

## Results

| Run | DTB | `libcalculator` | `libmultithreading` | `libhap_example` | Log |
| --- | --- | --- | --- | --- | --- |
| before | firmware 260916 | PASS | PASS | **FAIL** `0x80000600` (`HAP_mem`) | `results/before-firmware-dtb.log` |
| after | firmware + `patches/fw-dts/0001` | PASS | **PASS** | PASS | `results/after-fw-dts-patch.log` |

`0x80000600` errors: **2 → 0**. The before-run proves the test exercises the
real path (the calculator computes on the DSP) and that the one failure is the
DSP-heap workload the remote-heap patch targets; the after-run closes it.

One `compute-cb@1: unmmap pt … ERROR` still appears in the kernel log during
teardown of the after-run. It is a cleanup-time unmap of an already-released
buffer: the test passes, results are correct, and there is no CDSP crash or
`fatal error received`. Radxa's forum reporter observes the same line "in both
crash and non-crash teardowns". Cosmetic; tracked upstream, not ours.

## Beyond this test

`fastrpc_test` proves the transport and DSP execution. A real **inference**
benchmark (ResNet50 via QAIRT, or the QNN ONNX Runtime EP) is the next layer
and needs Qualcomm's QAIRT SDK, which is not redistributable here. Radxa's docs
cover it: <https://docs.radxa.com/en/dragon/q6a/app-dev/npu-dev/qairt-sdk>.

[q]: https://github.com/qualcomm/fastrpc
