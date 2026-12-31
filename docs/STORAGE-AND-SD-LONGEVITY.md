# Storage and microSD longevity

The board boots from a 64 GB microSD (`mmcblk1`) and has a 128 GB NVMe
(`nvme0n1`) that shipped completely unused. This is how the two are laid out
now, and why.

## Layout

| Device | Mount | Filesystem | Holds |
|---|---|---|---|
| `/dev/mmcblk1p4` | `/var` | xfs | Talos EPHEMERAL: etcd, containerd images, logs |
| `/dev/nvme0n1p1` | `/var/mnt/data` | xfs, `noatime`, 100 GiB | application data, PersistentVolumes |

`/system/state` (machine config) is on `mmcblk1p3`. **Nothing is "in memory"** —
`talosctl apply-config` persists to disk and survives reboots.

## NVMe as a Talos user volume

Added as a `UserVolumeConfig` document in the machine config:

```yaml
---
apiVersion: v1alpha1
kind: UserVolumeConfig
name: data
provisioning:
    diskSelector:
        match: disk.transport == "nvme"
    # Required by the schema. The disk is ~119 GiB usable.
    minSize: 100GiB
filesystem:
    type: xfs
mount:
    disableAccessTime: true   # fewer metadata writes on flash
```

Notes learned the hard way:

* `minSize` **or** `maxSize` is **required**; omitting both fails with
  `min size or max size is required`.
* `available` for sizing is `LargestContiguousAllocatable()`. If a stale
  partition already covers the disk, `available` is ~0 and provisioning fails
  with `no disks matched … 1 have not enough space` — which reads like a size
  problem but is a leftover-partition problem. Clear it with
  `talosctl wipe disk nvme0n1 <node>` after removing the volume document.
* The volume is labelled `u-data`; if the label is missing, Talos will not
  adopt an existing partition and will try (and fail) to allocate a new one.

## PersistentVolumes on NVMe

`local-path-provisioner` v0.0.30, applied from
[`config/storage/local-path-provisioner.yaml`](../config/storage/local-path-provisioner.yaml):

* `config.json` points at `/var/mnt/data/local-path` — **not** the upstream
  default `/opt/local-path-provisioner` on Talos, which is an overlay path
  backed by RAM; data written there is lost on reboot.
* The provisioner pod and its helper pods tolerate the
  `node-role.kubernetes.io/control-plane` taint (single-node cluster).
* The namespace must be labelled `pod-security.kubernetes.io/enforce=privileged`,
  because helper pods use `hostPath`. Without it, provisioning fails with
  `violates PodSecurity "baseline:latest": hostPath volumes`.
* Marked the default StorageClass.

Verified end-to-end: a 1 Gi test PVC bound to
`/var/mnt/data/local-path/pvc-…`, a pod wrote a file through it, and the file
was readable directly off the node at that path.

## microSD write reduction

Measured on the running node (`/var` = 55.7 GB usable, 3.3 GB in use):

| Consumer | Size | Movable? |
|---|---|---|
| `/var/lib/containerd` | 2.0 GB | no — Talos pins it to EPHEMERAL |
| `/var/log/audit` | 128 MB and growing | only by policy |
| `/var/lib/etcd` | 124 MB | no — `data-dir` is deny-listed in Talos |
| `/var/log` (service logs) | ~7 MB | bounded by Talos rotation |

etcd and containerd cannot be moved off the SD: Talos hard-sets etcd's
`data-dir` to `/var/lib/etcd` via `denyListArgs` (it cannot be overridden with
`machine.etcd.extraArgs`), and `machine.install.disk` decides where EPHEMERAL
lives. The only way to move them is to install Talos to the NVMe, which needs a
custom installer image carrying this project's kernel (see
[`DEBUG-BLACK-SCREEN.md`](DEBUG-BLACK-SCREEN.md)).

### Audit log: the real offender

Talos appends Kubernetes audit events to
`/var/log/audit/kube/kube-apiserver.log` with **no rotation**. The default
policy was `- level: Metadata` for *everything*, so every controller's
`get`/`list`/`watch` was written to the SD card.

Measured growth, same node, same load:

| Policy | Rate | Per day |
|---|---|---|
| Talos default (`Metadata` everywhere) | 18.4 MB/h | ~442 MB |
| drop `get/list/watch` | 5.5 MB/h | ~131 MB |
| also drop Events, Leases, `*/status` | **1.0 MB/h** | **~24 MB** |

The current policy (in the machine config's `KubeAuditPolicyConfig`):

```yaml
configuration:
    apiVersion: audit.k8s.io/v1
    kind: Policy
    omitStages: [RequestReceived]
    rules:
        - level: None
          verbs: ["get", "list", "watch"]
        - level: None
          resources:
            - group: ""
              resources: ["events"]
            - group: "events.k8s.io"
              resources: ["events"]
            - group: "coordination.k8s.io"
              resources: ["leases"]
        - level: None
          resources:
            - group: "*"
              resources: ["*/status"]
        - level: Metadata
```

This keeps an audit trail for real state changes at metadata level (no
request/response bodies) and cut the write rate by ~18×.

If you would rather have **no** audit trail, replace the rules with a single
`- level: None`, which drops the writes to essentially zero. The trade-off is
losing all API-change auditing.

The pre-existing 97 MB file is left in place; it is harmless (52 GB free) and
Talos never rotates it, so it simply stops growing as fast.

### Container logs

Bounded in `KubeletConfig` (`/etc/kubernetes/kubelet.yaml` on the node):

```yaml
config:
    containerLogMaxSize: 10Mi
    containerLogMaxFiles: 2     # was 5
```

Talos' own syslog lives in a **memory** ring buffer (there is no
`/var/log/messages`), so container logs were the only log writer under kubelet.

## CPU placement (heterogeneous 4+3+1)

| CPUs | Core | Max | `cpu_capacity` |
|---|---|---|---|
| `cpu0–3` | 4× Cortex-A55 | 1958 MHz | 382 |
| `cpu4–6` | 3× Cortex-A78 | 2400 MHz | 889 |
| `cpu7` | Cortex-A78 prime | 2707 MHz | 1024 |

Kubernetes has no "run on core N" field, and `cpu_capacity` does not affect the
scheduler — it only counts `cpu: 8`. What is configured:

```yaml
KubeletConfig:
    config:
        cpuManagerPolicy: static
        reservedSystemCPUs: "0,1"
```

Confirmed active via `/var/lib/kubelet/cpu_manager_state`
(`{"policyName":"static","defaultCpuSet":"0-7"}`).

With `static`, pods requesting **integer** CPU in **Guaranteed** QoS get
exclusive cores; system work is pinned to the two slowest cores so the A78s are
left for workloads. You still cannot choose *which* core.

For DSP-bound work (`qnn-net-run`, `fastrpc_test`) the process mostly waits on
the CDSP, so pinning it to the little cores is better than letting it float:
use `taskset -c 0-3` in the container entrypoint.
