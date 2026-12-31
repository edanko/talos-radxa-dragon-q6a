#!/usr/bin/env bash
# Post-flash verification for the Q6A image. Checks every fix from this round
# against the live node, so a reflash is one command to confirm rather than
# another session of probing. Run after the node is up (maintenance mode is
# fine; nothing here needs a cluster).
#
#   TALOSCONFIG=~/.talos/config scripts/90-verify-node.sh <IP>
#   PROFILE=7x EXPECTED_KVER=7.3.10-talos scripts/90-verify-node.sh <IP>
#
# Exit code is the number of failed checks.
set -uo pipefail
source "$(dirname "$0")/common.sh"

B="${1:-}"
[ -n "$B" ] || die "usage: $0 <node-ip>"
export TALOSCONFIG="${TALOSCONFIG:-$HOME/.talos/config}"
export TALOSCTL="${TALOSCTL:-talosctl}"

r() { timeout 25 "$TALOSCTL" read "$1" --nodes "$B" 2>/dev/null; }
# Kernel log, fetched once into a file with talosctl's
# "NODE: kern: <level>: [ts]: " prefix stripped, so every check greps the raw
# message. A file (not a function|grep pipe): `grep -q` closes its stdin at the
# first match, which under pipefail turned every check into a false negative.
DMESG="$(mktemp)"; trap 'rm -f "$DMESG"' EXIT
fetch_dmesg() { timeout 40 "$TALOSCTL" dmesg --nodes "$B" 2>/dev/null \
  | sed -E 's/^[^ ]+: [a-z]+: +[a-z]*: \[[^]]*\]: //' > "$DMESG"; }
has() { grep -q -- "$1" "$DMESG"; }

pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass+1)); }
bad() { echo "  FAIL  $1"; fail=$((fail+1)); }

echo "node: $B"
if ! timeout 15 "$TALOSCTL" version --nodes "$B" >/dev/null 2>&1; then
  die "node not reachable at $B (TALOSCONFIG=$TALOSCONFIG)"
fi
echo "kernel: $(r /proc/sys/kernel/osrelease)   uptime: $(r /proc/uptime | cut -d' ' -f1)s"
fetch_dmesg
echo

echo "[ kernel ]"
kver="$(r /proc/sys/kernel/osrelease)"
# efivars fix: Talos only reached userspace if init survived the efivarfs check.
EXPECTED_KVER="${EXPECTED_KVER:-7.3.10-talos}"
case "$kver" in
  "$EXPECTED_KVER") ok "efivars patch: Talos init passed the efivarfs mount ($kver)" ;;
  *)           bad "unexpected kernel '$kver' — stock UKI? efivars fix may be missing" ;;
esac

# Our DTB vs the firmware's is proven under [ DSP ] (CDSP remote heap).

# Taint: 0 means every module loaded signed. Bit 8192 = unsigned module.
# The modprobe usermodehelper reads the TEXT modules.builtin to skip loads of
# built-ins. It must be OURS (generated from our config), listing e.g. nvme.ko:
# Talos' base copy comes from Sidero's config where the NVMe driver is =m, so
# the helper "loads" Talos' nvme.ko, the signature check fails against our key,
# and the kernel taints for a module that was never needed. Our extension
# overlays the file; Talos enables it before any request_module().
# (grep -c exits 1 on zero matches; under pipefail that would abort the script,
#  so count explicitly.)
_builtin="$(r "/usr/lib/modules/$(r /proc/sys/kernel/osrelease)/modules.builtin" 2>/dev/null || true)"
builtin_nvme="$(printf '%s\n' "$_builtin" | grep -c '^kernel/drivers/nvme/host/nvme.ko$' || true)"
if [ "$builtin_nvme" = "1" ]; then
  ok "modules.builtin is ours (nvme.ko listed as built-in)"
else
  bad "modules.builtin lacks nvme.ko -- Talos' copy in use; modprobe will taint (bit 8192)"
fi

t="$(r /proc/sys/kernel/tainted)"
case "$t" in
  0|"") ok "taint: kernel is untainted (tainted=$t)" ;;
  *)    if [ $((t & 8192)) -ne 0 ]; then
          bad "taint=$t: an UNSIGNED module loaded (bit 8192)"
        else
          echo "  note  tainted=$t (no unsigned modules; other bits are informational)"
          pass=$((pass+1)); fi ;;
esac
if has "^efi_pstore: .*module verification failed"; then
  bad "efi_pstore loads unsigned (extension override not applied?)"
else
  ok "efi_pstore: no unsigned-load message"
fi

# QNN/HTP (NPU inference runtime) identifies the chip from the SoC id. Mainline
# exposes it at /sys/devices/soc0/ (downstream puts it at
# /sys/devices/system/soc/soc0/; the npu-infer container presents that path to
# the vendor runtime itself -- see npu-infer/README.md).
# Needs CONFIG_QCOM_SOCINFO=y: as =m nothing triggers request_module() for it,
# so it never probes and QNN aborts "No Snapdragon SOC detected".
# patches/kernel/0002 adds `id` as an alias of soc_id (downstream name).
_soc_id="$(r /sys/devices/soc0/id 2>/dev/null || true)"
_soc_socid="$(r /sys/devices/soc0/soc_id 2>/dev/null || true)"
_soc_machine="$(r /sys/devices/soc0/machine 2>/dev/null || true)"
if [ -n "$_soc_id" ]; then
  ok "socinfo: soc0 id=$_soc_id ($_soc_machine) -- QNN can identify the SoC"
else
  bad "socinfo: /sys/devices/soc0/id missing -- QNN will abort 'No Snapdragon SOC detected'"
fi
if [ -n "$_soc_id" ] && [ "$_soc_id" = "$_soc_socid" ]; then
  ok "socinfo: id is an alias of soc_id ($_soc_id)"
fi

echo
echo "[ CPU frequency scaling ]"
# Was: qcom-cpufreq-hw deferred forever because the EPSS L3 provider was off.
if r /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq >/dev/null 2>&1; then
  ok "cpufreq: registered; cpu0 at $(r /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq) kHz, governor $(r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
  echo "        available: $(r /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_frequencies | tr ' ' '\n' | sort -n | sed -n '1p;$p' | tr '\n' ' ') kHz (min max)"
else
  bad "cpufreq: still not registered — OSM_L3 provider or icc path still deferred"
  grep -i "cpufreq\|epss\|icc" "$DMESG" | tail -n 4 | sed 's/^/        /'
fi
if has "18591000.cpufreq: deferred probe"; then
  bad "cpufreq: deferred-probe message present (EPSS L3 / icc path unresolved)"
else
  ok "cpufreq: no deferred-probe for 18591000.cpufreq"
fi

echo
echo "[ GPU ]"
if has "Couldn't register GPU cooling device"; then
  bad "GPU cooling: registration still fails (DEVFREQ_THERMAL not built in?)"
else
  ok "GPU cooling: no registration error"
fi
gpu_cooling=0
# devfreq cooling device appears as a cooling device tied to the gpu
if r /sys/class/thermal/cooling_device0/type >/dev/null 2>&1; then
  n=0; while t2=$(r /sys/class/thermal/cooling_device$n/type 2>/dev/null) && [ -n "$t2" ]; do
    case "$t2" in *gpu*|*3d00000*|*devfreq*) gpu_cooling=1; break;; esac; n=$((n+1)); [ $n -gt 40 ] && break; done
fi
[ $gpu_cooling -eq 1 ] && ok "GPU cooling device present in thermal zone list" \
  || echo "  note  no devfreq cooling device enumerated yet (appears once the GPU is used)"
gf="$(r /sys/class/devfreq/3d00000.gpu/cur_freq)"
[ -n "$gf" ] && ok "Adreno devfreq: $((gf/1000000)) MHz" || bad "Adreno devfreq node missing (msm not bound?)"

echo
echo "[ DSP / NPU ]"
for i in 0 1; do
  name=$(r /sys/class/remoteproc/remoteproc$i/name)
  st=$(r /sys/class/remoteproc/remoteproc$i/state)
  fw=$(r /sys/class/remoteproc/remoteproc$i/firmware)
  [ "$st" = "running" ] && ok "$name: running ($fw)" || bad "$name: $st"
done
for d in fastrpc-adsp fastrpc-cdsp fastrpc-cdsp-secure; do
  r /sys/class/misc/$d/dev >/dev/null 2>&1 && ok "/dev/$d present" || bad "/dev/$d missing"
done
# This is THE proof our DTB is in use and the CDSP fix landed: the message is
# printed once per fastrpc node lacking memory-region. Firmware DTB => "cdsp"
# logs it. Ours => only neither logs it.
# The kernel logs "no reserved DMA memory for FASTRPC" per fastrpc node when
# of_reserved_mem_device_init_by_idx() fails, naming the remoteproc base:
#   a300000 = CDSP (NPU), 3700000 = ADSP (audio).
# Our DTB (patches/fw-dts/0001-fastrpc-remote-heap.patch) wires BOTH: the
# firmware wires only ADSP, and declares the heap as a bare no-map region with
# no shared-dma-pool compatible, so even ADSP fails on the firmware DTB. This
# message on CDSP is what makes FastRPC sessions fail with 0x80000600 on
# domain 3 -- it is NOT benign on this board (see Radxa forum thread 31078).
# Either message present => our DTB is not in use or the patch is broken.
if has "^qcom,fastrpc a300000\..*no reserved DMA memory"; then
  bad "CDSP fastrpc: NO remote heap -- our DTB not in use / patch broken (NPU sessions will fail 0x80000600)"
else
  ok "CDSP fastrpc: remote heap wired"
fi
if has "^qcom,fastrpc 3700000\..*no reserved DMA memory"; then
  bad "ADSP fastrpc: NO remote heap -- shared-dma-pool compatible missing from heap node?"
else
  ok "ADSP fastrpc: remote heap wired"
fi
# Positive proof the reserved-mem core actually claimed the heap as a DMA pool
# (only a shared-dma-pool node gets device_init ops and this sysfs entry).
if r /sys/firmware/devicetree/base/reserved-memory/adsp-rpc-remote-heap@c6500000/compatible 2>/dev/null | grep -q shared-dma-pool; then
  ok "remote heap node is shared-dma-pool (live DTB = ours)"
else
  bad "live DTB heap lacks shared-dma-pool -- firmware DTB is in use, not ours"
fi

# What QNN/HTP really uses: one compute-cb platform device per session, each in
# its own IOMMU group. CDSP on this board exposes cb@1..8,11..14 (12 sessions).
n_cb=0
for i in 1 2 3 4 5 6 7 8 11 12 13 14; do
  r /sys/bus/platform/devices/"a300000.remoteproc:glink-edge:fastrpc:compute-cb@$i"/uevent >/dev/null 2>&1 \
    && n_cb=$((n_cb+1))
done
if [ "$n_cb" -ge 8 ]; then
  ok "CDSP compute sessions: $n_cb/12 compute-cb devices registered"
else
  bad "CDSP compute sessions: only $n_cb compute-cb devices -- of_platform_populate() incomplete"
fi

echo
echo "[ network / storage ]"
if has "Unable to load firmware rtl_nic/rtl8168h-2.fw"; then
  bad "r8169: still can't load rtl_nic/rtl8168h-2.fw"
else
  ok "r8169: firmware rtl8168h-2.fw loads"
fi
# NVMe is the current boot/root disk. microSD is optional (the board now boots
# from NVMe, and a verifier run without a card inserted must not fail).
if r /sys/block/nvme0n1/size >/dev/null 2>&1; then
  ok "/sys/block/nvme0n1: $(( $(r /sys/block/nvme0n1/size) * 512 / 1000000000 )) GB"
else
  bad "/sys/block/nvme0n1 absent"
fi
if r /sys/block/mmcblk1/size >/dev/null 2>&1; then
  ok "/sys/block/mmcblk1: $(( $(r /sys/block/mmcblk1/size) * 512 / 1000000000 )) GB"
else
  echo "  note  /sys/block/mmcblk1 absent (no microSD inserted; NVMe boot does not need it)"
fi
# talosctl get addresses emits a stream of JSON objects, one per address, with
# the value in metadata.id as "<link>/<addr>/<cidr>" (spec.addresses is empty).
ip="$(timeout 15 "$TALOSCTL" get addresses --nodes "$B" -o json 2>/dev/null \
      | python3 -c 'import sys,json
dec=json.JSONDecoder(); s=sys.stdin.read(); i=0
while i < len(s):
    while i < len(s) and s[i].isspace(): i+=1
    if i >= len(s): break
    o,i=dec.raw_decode(s,i)
    link,_,rest=o["metadata"]["id"].partition("/")
    addr=rest.partition("/")[0]
    if link not in ("lo","cni0","flannel.1") and not link.startswith("veth") and ":" not in addr:
        print(link, addr); raise SystemExit' 2>/dev/null)"
[ -n "$ip" ] && ok "network: $ip" || bad "no global IPv4 address on node"

echo
echo "[ known-benign ]"
echo "  psci: failed to set PC mode  — harmless (firmware PSCI 0.2 lacks PC mode)"
echo "  DP pixel clk rcg WARN      — cosmetic; upstream RA620 link-training bug, no fix to apply"
echo "  BTF -22 for base modules   — Talos' own .ko vs our config; affects eBPF CO-RE only"
echo
echo "passed=$pass failed=$fail"
exit $fail
