# Debugging a black screen + reboot on the Q6A

> ## RESOLVED — read this first
>
> **Root cause (confirmed by UART log, 2026-12-09):** nothing was crashing.
> The kernel booted perfectly every time. Talos' own `/init` aborted on its
> very first step:
>
> ```
> failed to create root filesystem: unix.Fsopen fstype="efivarfs" failed: operation not supported
> panic=0 kernel flag found. sleeping forever
> ```
>
> Firmware 260916 boots via UEFI but returns `EFI_UNSUPPORTED` from
> `GetNextVariableName`, so the kernel never registers EFI variable ops. It
> still created the empty mountpoint `/sys/firmware/efi/efivars`, and Talos
> init decides whether to mount `efivarfs` by checking only whether that
> directory *exists* ([`hasEFIVars()`][hasefivars]). It saw the directory,
> tried the mount, got `EOPNOTSUPP`, and panicked before the rootfs was ever
> mounted. `panic=0` then made it sleep forever with no message on HDMI (the
> initramfs logs only to `ttyMSM0`), and the firmware watchdog reset the board.
> Every observed symptom follows: the "5 s vs 23 s" was just `initcall_debug`
> slowing boot before the same death; `talos-fwdtb` "surviving" was a display
> artifact, not a different failure.
>
> [hasefivars]: https://github.com/siderolabs/talos/blob/v1.15.0/internal/pkg/mount/v3/helpers.go
>
> **Fix:** `patches/kernel/0001-efi-do-not-create-efivars-mountpoint-without-variable-services.patch`
> — gate the `efivars` mountpoint on `efivar_is_available()` (did the kernel's
> own runtime probe actually register the ops?) instead of on the firmware's
> advertised RT-services mask, which this firmware overstates. Talos then sees
> `ENOENT` and skips the mount. Upstreamable.
>
> **Everything below this block is the historical investigation.** Hypotheses
> A/B, the "firmware generation mismatch", the reserved-memory/QSPI DTB work
> and the DTB-fixup-gap theory were all **wrong** — the DTB was never the
> problem (our mainline DTB, the firmware DTB, and no DTB at all all boot).
> They are kept as a record of the dead ends and what disproved each one. The
> one durable lesson: **get a UART on the first boot**, not the fifth. A $2
> adapter would have shown the log above on the very first try.
>
> **Current status (image `metal-arm64-q6a-npu-7x.raw.zst`, sha256 starts
> `6e91d39e`):** the 7x profile runs Talos v1.15.0 with Linux 7.3.10 on the live
> board. It was applied as an ESP-only update (STATE/EPHEMERAL preserved) and
> the node rejoined the Kubernetes cluster `Ready`; the hardware verifier
> passed 23/23 and the FastRPC NPU test passed 3/3. The image is also
> QEMU-boot-verified. The earlier v1.15.0-rc.0 image (sha256 starts `d9a48f2b`)
> booted to a working control-plane node on firmware 260916; verified on
> hardware there were Ethernet (RTL8168, DHCP), NVMe (Samsung 128 GB), microSD
> boot, HDMI hotplug via msm/DP→RA620, ADSP + CDSP firmware boot and FastRPC
> opens (`/dev/fastrpc-cdsp`), and Adreno 643 rendering via Freedreno (GL 4.6)
> and Turnip (Vulkan 1.4). GPU rendering/HDMI were not re-run on v1.15.0.
> Known remaining items are listed at the end of this file.

Symptom being investigated: after flashing the latest SPI firmware (BIOS), the
board shows a boot menu, then goes to a black screen and reboots. Reported for
**both** this custom image and Radxa's own vendor images. No UART adapter
available.

---

## The most important clue: vendor images fail too

Our image and Radxa's own images failing **identically** means this is very
likely **not** an image bug. The common factors are the board, the firmware and
the boot medium. Work those first.

The firmware pairing matters:

| BIOS | Pairs with | Notes |
| --- | --- | --- |
| `251013` | kernel 6.17 | embedded DTB is 6.17-only |
| `251230` | 6.18-ish | intermediate |
| **`260120`** | **kernel 6.18** | the version this Talos image targets |
| **`260916`** (latest) | **kernel 7.0.11, Ubuntu 26 (r8)** | changelog: **"Not compatible with Radxa OS (Ubuntu 24)"** |

So:

* If you flashed **260916** and tried an **Ubuntu 24 vendor image**, the failure
  is documented and expected.
* If you flashed **260916** and tried the **r8 / Ubuntu 26** image
  ([notes](https://dl.radxa.com/dragon/q6a/images/radxa-q6a-radxaos-release-notes.md))
  and it still black-screens, the firmware flash or the boot medium is suspect.

**This custom image runs kernel 6.18.65, so it is matched to the 260120
generation, not 260916.**

---

## Step 0 — free checks, do these first

1. **Full power cycle.** Unplug the power supply, wait ~10 s, plug back in. This
   is the single most common post-BIOS-flash fix on Radxa boards (discussed
   repeatedly in Radxa forum threads about "can't boot after BIOS update").
2. **Check the boot medium's sector size.** The Q6A's UFS uses **4096-byte**
   logical sectors. Radxa ships two images for this reason:
   * `output_4096.img.xz` → **UFS**
   * `output_512.img.xz` → microSD / USB / eMMC / NVMe

   This image is a standard **512-byte** GPT — it is for microSD / USB / NVMe /
   eMMC, **not UFS**. Writing a 512-byte image to UFS will not boot.
3. **Use a microSD card** to remove NVMe/UFS/eMMC from the equation. The Q6A
   boot order is USB → SD → NVMe → eMMC → UFS.
4. **Re-verify what you wrote**: check the SHA-256 of the `.raw` on the card
   (`dd` back and compare, or `sha256sum` the decompressed file against
   `dist/SHA256SUMS`).

---

## Step 1 — get logs without a UART adapter

This image now ships **three** systemd-boot entries (`timeout 30`, so the menu
waits long enough to choose):

| Entry | What it does |
| --- | --- |
| `talos` (default) | normal boot, kernel log on `ttyMSM0` only |
| **`talos-debug`** | **same kernel, but the kernel log is also painted on HDMI** via `console=tty0` + `earlycon=efifb`, verbose (`loglevel=7 ignore_loglevel keep_bootcon`) |
| `talos-fwdtb` | same as debug, but **no bundled DTB** — lets the Q6A firmware supply its own. Tests the firmware/kernel DTB pairing |

**Why `console=tty0` works without the HDMI driver:** the image has the full
generic framebuffer chain compiled in —

```
CONFIG_SYSFB=y
CONFIG_SYSFB_SIMPLEFB=y
CONFIG_DRM_SIMPLEDRM=y
CONFIG_DRM_FBDEV_EMULATION=y
CONFIG_FRAMEBUFFER_CONSOLE=y
CONFIG_VT=y / CONFIG_VT_CONSOLE=y
CONFIG_EFI_EARLYCON=y      # earlycon=efifb
```

`simpledrm` takes over the **EFI GOP framebuffer** that the firmware already set
up (the same one that draws the boot menu you see). So kernel messages appear on
HDMI **even if `msm.ko` / the HDMI bridge never comes up**. And `earlycon=efifb`
starts printing from the very first kernel lines.

### What to do

1. Boot the board, and in the boot menu select **`talos-debug`**.
2. Watch the HDMI screen. Note the **last line** printed before the screen goes
   black / the machine reboots.
3. Photograph it. That line identifies the failure.

Interpretation guide:

| Last thing on screen | Likely cause |
| --- | --- |
| Nothing at all, not even `earlycon` output | payload/DTB handoff fails before the kernel's decompressor; firmware or DTB problem |
| Stops at `Booting Linux…` / decompressor | kernel image / zboot payload problem |
| Stops early in `setup_arch` / memory / clock init | DTB is wrong for this kernel (try `talos-fwdtb`, or revert firmware to 260120) |
| Panics with `Unable to mount root fs` | initramfs/ESP issue, not firmware |
| Reaches `machined` then reboots | watchdog or a driver crash later in boot |

Then repeat with **`talos-fwdtb`** and compare — if the bundled-DTB entry and the
firmware-DTB entry fail at *different* points, the DTB is the differentiator.

---

## Step 2 — firmware/kernel pairing

If you are on **260916**:

* For **vendor images**, use the **r8 / Ubuntu 26** image
  (`radxa-dragon-midstream_resolute_gnome_r8.output_512.img.xz`), not the
  Ubuntu 24 one.
* For **this custom image**, 260916 is *not* its target generation. Two sane
  options:

  **(a) Revert the BIOS to `260120`** — matches this image's kernel 6.18 and its
  bundled DTB:
  ```
  https://dl.radxa.com/dragon/q6a/images/dragon-q6a_flat_build_wp_260120.zip
  ```

  **(b) Move the build to a 7.x kernel** — the direction Radxa's firmware has
  gone. Note `siderolabs/pkgs@main` already builds **Linux 7.3.8**, so a newer
  Talos (1.15+) is the natural base. That is a real project, not a config tweak:
  the board DTS must come from a 7.x tree, and the Q6A DTB is kernel-version
  matched.

Until one of those is done, treat "this image on 260916" as unsupported.

---

## Step 3 — if it still fails: recovery paths

The firmware flash itself may be bad. From the Radxa forum thread
["Can't boot after BIOS update"](https://forum.radxa.com/t/30678) the resolution
was a **USB SPI flash programmer (CH341A)** on the 32 MiB SPI NOR chip — and the
same thread warns to use a **1.8 V**-capable programmer for these boards.

Before that, Radxa's own EDL tooling can reflash the SPI NOR over USB
(`edl-ng`), which is the less invasive recovery:

* `https://dl.radxa.com/dragon/q6a/images/edl-ng-dist.zip`
* Board in EDL mode: `lsusb | grep 9008`

---

## What is needed to go further

1. **A UART adapter.** This is genuinely mandatory for this board — both Radxa
   and the TrailCurrentGodwit port document `ttyMSM0` at **115200 8N1**
   (header pins **8 = TX, 10 = RX**, GND nearby) as *the* console. A ~$2
   CP2102/CH340 USB-UART is enough. Nothing beats real serial for a board that
   reboots before userspace.
2. **Which BIOS build exactly** (the zip filename) and **which vendor image
   exactly** (r8/Ubuntu 26, or r7/Ubuntu 24).
3. **Which medium** you are booting from (microSD / NVMe / eMMC / **UFS**).
4. **What the boot menu looks like** — is it the firmware's own boot manager, or
   a black-and-white text menu (systemd-boot / GRUB)? They fail for different
   reasons.

---

## Reference: known Q6A firmware/kernel issue threads

* [Firmware snapshot thread](https://forum.radxa.com/t/radxa-dragon-q6a-firmware-snapshot/28886) — per-release notes, embedded-DTB kernel versions
* [Dragon Q6A: ADSP/CDSP fail with -22 on 7.0.11-7-qcom](https://forum.radxa.com/t/31889) — kernel 7.0 specifics
* [Q6A 260120 + 7.0.11-5/6: qcom-iris VPU firmware fails](https://forum.radxa.com/t/31427)
* [Collecting Q6A NPU FastRPC issues](https://forum.radxa.com/t/30321)
* [Can't boot after BIOS update](https://forum.radxa.com/t/30678) — SPI flash bricking / recovery

---

## UPDATE — matching known field reports (read this first)

Two Radxa forum threads describe **this exact symptom**, and they change the
diagnosis significantly.

### 1. The identical symptom with a stock vendor image

[Dragon Q6A V1.21 resets in a loop when the Linux kernel starts](https://forum.radxa.com/t/31675)
— board **V1.21**, **microSD only**, official Radxa OS
`radxa-dragon-q6a_noble_gnome_r2.output_512.img` (**Ubuntu 24.04, kernel
6.18.2-3-qcom, 512-byte image** — the correct medium/block-size pairing):

* UEFI starts fine (`UEFI Ver: 6.0.260120.BOOT.MXF.1.0.1-00549-KODIAKWP-1`),
  DDR trains, logo shows.
* The embedded bootloader prints its menu.
* Then the board hard-resets within seconds: `PM: xVdd reset. keypad S3`,
  then `PM: Reset by PSHOLD / Hard Reset`, looping.
* **"No Linux text ever appears, not even the first 'Booting Linux' line."**
  They also tried `loglevel=8 ignore_loglevel panic=0 earlycon=...` — still nothing.

So: **a *stock vendor* 6.18.2 image fails the same way on microSD.** This is
strong evidence that the problem is **not specific to this custom image**, and
that it is a **firmware↔kernel-generation** or **board-level** problem.

### 2. A kernel generation where the board does work

[Ubuntu 26.04.1 LTS images for the Q6A, now on Linux 7.2.9](https://forum.radxa.com/t/31574)
— a community image author reports on real hardware:

* kernel **6.18.2** → the problem symptoms above;
* kernel **7.0 / 7.2.3** → **HDMI broken** on this board;
* kernel **7.2.9** (+ ArmBian's QCS6490 DisplayPort/DPU patches) → **works**:
  boots from NVMe/USB, HDMI, Wi-Fi/BT, audio, NPU.

So there is a band of kernels that work on this board, and 6.18.x appears not to
be in it.

### What this means for this image

**This image runs kernel 6.18.65 — the same generation as the failing stock
6.18.2 image.** If your board is one of the affected units, this image will fail
the same way regardless of anything else in it, and no boot-entry tweak will fix
it.

### Immediate test (2 minutes)

Boot this image and pick **`talos-debug`** in the systemd-boot menu, which adds
`console=tty0 earlycon=efifb loglevel=7 ignore_loglevel`:

| What you see on HDMI | Conclusion |
| --- | --- |
| **Absolutely nothing**, then reboot | Matches the forum report exactly: the reset happens at/just after the firmware→kernel handoff. Kernel generation / firmware / board issue — **not** a userspace or ESP problem. |
| Any kernel text at all (even one line) | The kernel is starting; the failure is later. Capture the last line and it becomes a normal kernel-debug problem. |

### Recommended path

1. **Confirm the board is otherwise healthy** by booting the community Ubuntu 26
   image with kernel 7.2.9 (thread 31574). If that also fails, suspect the board
   or the firmware flash — see the recovery section below.
2. **Move this build to a 7.x kernel.** (Historical: this decision was taken
   on **v1.15.0-beta.1**; at the time of this investigation the 7x profile
   pinned **v1.15.0-rc.0** / Linux 7.3.8. It now pins v1.15.0 / Linux 7.3.10.)
   Talos **v1.15.0-beta.1** pins pkgs
   `v1.15.0-alpha.0-90-g888015c`, which builds **Linux 7.3.6** — above the
   known-good 7.2.9. Mainline also carries
   `arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dts` natively from **v6.19**
   onward, so the board DTS no longer needs Radxa's tree.

   That is a real rebuild (config fragment re-derived for 7.3.6, extension
   modules recompiled against 7.3.6), not a config tweak — but it is the path
   that matches what actually boots on this hardware generation.
3. If you prefer to stay on this (6.18) build, use BIOS **260120**, and accept
   that it may still hit the same board-level issue.

---

## CONFIRMED DIAGNOSIS — firmware generation mismatch

Field data from your board settles it:

* On BIOS **2601xx (260120)** the vendor Ubuntu images **booted fine**.
* After flashing **260916**, both the vendor Ubuntu image and this image show the
  boot menu, then **nothing at all**, then reboot.

Combined with Radxa's own changelog for `260916`:

> ### Features
> - Compatable and tested with Radxa OS (Ubuntu 26)
>
> ### Known issues
> - **Not compatible with Radxa OS (Ubuntu 24)**

Ubuntu 24.04 is the **kernel 6.18.x** generation. This image is **kernel
6.18.65** — the same generation. So:

**260916 is not compatible with 6.18-based payloads, including this image.** The
"nothing at all, instant reboot" you see is the firmware failing the handoff to a
kernel generation it no longer supports. No boot entry, cmdline or ESP tweak can
fix that — the fix is to change one side of the pairing.

(This also matches [forum thread 31675](https://forum.radxa.com/t/31675), where a
stock 6.18.2 vendor image on microSD resets with *"No Linux text ever appears,
not even the first 'Booting Linux' line"*.)

---

## Fix A (recommended, fastest) — revert SPI firmware to 260120

This restores the pairing that already worked on your board: **260120 + 6.18
kernel**, which covers both the vendor Ubuntu images and this custom image.

Firmware: <https://dl.radxa.com/dragon/q6a/images/dragon-q6a_flat_build_wp_260120.zip>

Tooling: `edl-ng` from <https://dl.radxa.com/dragon/q6a/images/edl-ng-dist.zip>

```sh
# 1. Enter EDL mode on the board (hold EDL button while connecting power;
#    the board appears as USB 9008)
lsusb | grep 9008

# 2. Unzip the 260120 bundle; you need the dir containing prog_firehose_ddr.elf
unzip dragon-q6a_flat_build_wp_260120.zip
cd flat_build/spinor/dragon-q6a

# 3. Flash the SPI NOR
sudo edl-ng --memory=spinor rawprogram rawprogram0.xml patch0.xml \
             --loader=prog_firehose_ddr.elf

# 4. Reset
sudo edl-ng reset     # or fully unplug and re-plug power
```

Then boot this image (or the vendor Ubuntu 24 image) again.

> Do **not** erase the BIOS unless you intend to reflash it — see the warning in
> Radxa's docs. Also do a **full power cycle** (unplug, wait ~10 s) after any
> firmware flash; that alone fixes some post-flash boot problems.

---

## Fix B — stay on 260916 and move to kernel 7.x

260916 pairs with **Ubuntu 26 / kernel 7.0.11+**, and the community reports that
**7.2.9 is the first fully working kernel** on this board (HDMI + Wi-Fi/BT + audio
+ NPU), while 7.0 / 7.2.3 boot but break HDMI.

For a vendor baseline, use Radxa OS **r8**:
`radxa-dragon-midstream_resolute_gnome_r8.output_512.img.xz`
(512-byte image for microSD/USB/eMMC/NVMe; use `output_4096.img.xz` for UFS).

For this **Talos** image, moving to 7.x means:

* base on **Talos v1.15.0-rc.0** (originally v1.15.0-beta.1) — pins pkgs `v1.15.0`,
  which builds **Linux 7.3.6**;
* take the board DTS from **mainline** (present since v6.19 at
  `arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dts`), no Radxa tree needed;
* re-derive `config/q6a.config` for 7.3.6 and recompile the extension modules
  against it.

That is a real port, not a config tweak — but it is the path that matches the
firmware Radxa now ships.

---

## UPDATE 2 — 7.x boots but dies ~5 s in (HDMI log works)

Field result with the **7x image** (kernel 7.3.6, firmware 260916), all on microSD:

| Entry | Behaviour |
| --- | --- |
| `talos` (normal) | black screen, reboot — no output |
| `talos-debug` / `talos-fwdtb` | **kernel log visible on HDMI for ~5 s**, then black + reboot |

What this proves:

* the firmware **does** hand off to a 7.x kernel (so 260916 + 7.x is the right pairing);
* `console=tty0` + `earlycon=efifb` works — **HDMI can show the kernel log**, so we can
  debug without UART;
* the failure is now a **kernel-level hang/reset ~5 s into boot**, not a handoff failure.

Because both our mainline DTB *and* the firmware's own DTB behave the same, the
DTB is **not** the differentiator.

### Diagnostic entries in the 7x image

| Entry | Extra options | Use |
| --- | --- | --- |
| `talos-debug` | `loglevel=8 panic=0` | on a **panic** the screen freezes with the message instead of rebooting |
| **`talos-initcall`** | `+ initcall_debug` | **every driver probe is printed → the LAST line names the driver that hung** |
| `talos-nodsp` | `+ module_blacklist=qcom_q6v5_pas,qcom_q6v5,qcom_common,qcom_pil_info,mdt_loader,fastrpc,msm` | if this gets further, the DSP/GPU stack is the culprit |
| `talos-fwdtb` | nodsp + no `devicetree` line | firmware supplies the DTB |

### Two live hypotheses

**A. The APSS watchdog is not ours to pet.** In `kodiak.dtsi`:

```dts
watchdog: watchdog@17c10000 {
	compatible = "qcom,apss-wdt-sc7280", "qcom,kpss-wdt";
	status = "reserved"; /* Owned by Gunyah hyp */
};
```

It is reserved for the **Gunyah hypervisor**. If the bootloader arms it and the
kernel never takes it over, the board resets at a *fixed* interval after handoff
— which matches "~5 s then reboot" (a time-based reset, not a fault).

Note `qcom,apss-wdt-sc7280` is also **not** in this kernel's `qcom-wdt.c`
compatible list, so even without `status = "reserved"` it would not bind.

**B. DSP/GPU probe hangs.** Mainline's DTS enables `&gpu` and both remoteprocs,
and the NPU/DSP extension loads `msm.ko`, `qcom_q6v5_pas.ko`, `fastrpc.ko` at
boot (they *do* load — built from the same tree). DSP firmware load is a known
Q6A failure point on 7.x ([forum 31889](https://forum.radxa.com/t/31889)).
`talos-nodsp` tests this directly.

### What to capture

1. `talos-initcall` — photograph the **last lines** before it dies. The final
   `calling <driver>+0x0/0x…` line names the hang.
2. `talos-fwdtb` — if it now **boots to the Talos dashboard** while the bundled-DTB
   entries still die, the DTB/firmware fixup mismatch is confirmed (see below).

---

## UPDATE 3 — field results + the DTB fixup gap (2026-12-09)

Tested on **firmware 260916 + microSD**, image `metal-arm64-q6a-npu-7x` (all
entries HDMI `console=tty0 earlycon=efifb`, `panic=0`):

| Entry | DTB used | Result |
| --- | --- | --- |
| `talos` (1st) | bundled mainline 7.3.6 | **reboots**, nothing useful on screen |
| `talos-initcall` | bundled | **powers off after ~23 s**, panic never stays |
| `talos-nodsp` | bundled | **powers off after ~5 s**, panic never stays |
| `talos-fwdtb` | firmware's embedded v7.0 DTB | **stays alive** — blue LED double-flashes (the `heartbeat` trigger in the firmware DTB); no reboot/power-off |

The controlled variable is the `devicetree` line: `talos-nodsp` and
`talos-fwdtb` are byte-identical except that one line. The `msm`/DSP modules
are blacklisted in both, so neither GPU/DSP probes nor the reserved-memory
remoteproc regions are touched — yet the outcomes diverge. That rules out
hypotheses A (watchdog: dead at a *fixed* time — but `initcall_debug` stretches
5 s → 23 s because printing every initcall to the slow `efifb` console takes
~20 s longer to reach the same probe) and B (GPU/DSP) as the *sole* cause.

### Root cause: firmware 260916 moved the memory map; our DTB didn't

Firmware 260916's `DtPlatformDxe` applies `EFI_DT_FIXUP_PROTOCOL` fixups to
the DTB it loads — including `KillQSPI` (disable `spi@88dc000`, add
`gpio-reserved-ranges = <12 6>` on TLMM, add the QSPI clocks to
`protected-clocks`) — and its embedded v7.0 DTB reserves a *different*
memory map than mainline 7.3.6 (XBL grew to 0x80600000/2 MiB; trusted-apps
grew to 0x2200000; ADSP/CDSP/video/zap/lpass carveouts moved/windows changed).
`systemd-boot` does **not** call `EFI_DT_FIXUP_PROTOCOL` (no GUID in
`BOOTAA64.efi`), so entries with `devicetree /qcs6490-radxa-dragon-q6a.dtb`
run the *unfixed* mainline DTB: GPIO12-17 (QSPI pins) look valid to gpiolib,
the QSPI clocks look clockable, and — worst — the buddy allocator owns live
EL3/TZ RAM at 0x80600000–0x80700000 and 0xc3400000–0xc3a00000. The first touch
traps in EL3: no kernel panic can print, `panic=0` never gets a chance, and
the board resets/powers off silently. (`talos` reboots rather than powers
off; the exact reset-vs-poweroff split depends on where EL3 traps — either
way it never reaches a readable panic.)

Conversely `talos-fwdtb` stays alive because the firmware DTB it uses is
already fixed up *and* correctly reserved — and with `msm` blacklisted the
kernel reaches userspace: the LED's `heartbeat` trigger (firmware DTB) vs
`none`+`panic-indicator` (mainline DTB) is itself proof the kernel is
scheduled and alive. HDMI probably went black when `usb_1`/QMP combo
(`phy@88e8000`, built-in) reprobed without `msm`/DP to re-drive display —
a display issue, not a boot failure.

### Fix shipped in this image

An earlier mainline-DTB experiment baked the firmware's map + KillQSPI fixups
into a bundled DTB: reserved-memory aligned to 260916 (DSP regions repointed via the
existing node labels kodiak.dtsi references, `gpu_zap_mem` extended in place
to 0x90300000), `&qspi { status = "disabled"; }`, `gpio-reserved-ranges =
<12 6>` on `&tlmm`, and the three QSPI clocks in `&gcc protected-clocks`.
Verified blob: `gpio-reserved-ranges = <0x0c 0x06>`, QSPI clocks
`0xa6 0xa7 0xa8` protected, QSPI `disabled`, zap at 0x90300000, and the ESP
DTB on the card was byte-identical to the build output. That mainline-DTS patch
is not part of this repository: the current 7x image uses firmware 260916's own
DTB plus `patches/fw-dts/`, which already carries the required map and HDMI bridge.

### What to test now

1. Boot the default **`talos`** entry — it should reach the Talos dashboard
   (HDMI) / respond over Ethernet instead of rebooting.
2. If `talos` still dies, boot **`talos-initcall`** and photograph the last
   `calling ...` line; with the memory map fixed that line should name a
   real driver, and a panic will now actually stay on screen (`panic=0`).
3. **`talos-fwdtb` is now redundant** as a control (same fixed map via
   firmware + fixups) — useful only to check whether the remaining
   differences (hdmi-bridge/`radxa,ra620`, UFS, USB-C/DP, PCIe `msi-map`)
   matter for display. Note the bundled mainline DTB still has no
   `hdmi-bridge` node, so HDMI display output may stay broken on bundled
   entries even when boot succeeds — that's a separate DTS/driver gap
   (`CONFIG_DRM_SIMPLE_BRIDGE` is enabled; the node is missing).

### Remaining open items (not boot blockers)

* **HDMI bridge node missing** in mainline DTB → no DP→HDMI path on bundled
  entries. Firmware DTB has it; porting it (plus `&usb_1`/QMP combo
  orientation) is follow-up work.
* **`dload-mode`/`sram`**: mainline has `sram = <&minidump_sram>` on
  `qcom_scm` that fw4 lacks — harmless (optional minidump mapping), left as-is.
* **PCIe `msi-map`/`interconnects`/`perst-gpios`**: fw4 (Radxa tree) differs
  from mainline; `of_check_bad_map` tolerates the mainline 4-cell form, so
  boot should proceed — watch NVMe/GbE probe in the initcall log.

---

## Remaining items (after the efivars fix — 2026-12-09)

All of these are verified on hardware unless marked. Ordered by impact.

### Fixed in the current image (`metal-arm64-q6a-npu-7x.raw.zst`, sha256 starts `6e91d39e`)

* **Module signing → kernel taint.** `make modules` with `CONFIG_MODULE_SIG_ALL`
  only signs at `modules_install` time, which the extension build never ran, so
  all 11 extension `.ko` files were unsigned and the kernel tainted itself
  (flag 8192) on load. `40-build-extension.sh` now signs every shipped module
  with the kernel's own build key via `scripts/sign-file`.
  Talos' base image also ships `efi-pstore.ko` signed with Sidero's *production*
  key, which the custom kernel does not trust. That one is now avoided rather
  than overridden: `config/q6a.config` sets `# CONFIG_EFI_VARS_PSTORE is not set`
  (this firmware has no EFI variable store, so the efivar pstore backend could
  never work), so the kernel never `request_module()`s it and Talos' copy is
  never loaded. **Expected taint after reflash: 0.**
  (Until the rc.0 rebase this directive was silently ignored — the config
  fragment merge skipped every line starting with `#`, so `is not set` was a
  no-op. Fixed in `10-build-kernel.sh`.)
* **CPU frequency scaling.** Root cause was a single config symbol:
  `CONFIG_INTERCONNECT_QCOM_OSM_L3` was off, so the EPSS-L3 provider
  (`interconnect@18590000`, `qcom,sc7280-epss-l3`) never probed, CPU0's third
  interconnect path could not resolve, and `qcom-cpufreq-hw` deferred forever
  (`Failed to find icc paths`). Now `=y`. The board scales instead of sitting
  at boot frequency.
* **GPU thermal throttling.** `CONFIG_DEVFREQ_THERMAL` was off, so
  `msm_devfreq_init()` logged `Couldn't register GPU cooling device` and the
  Adreno could never throttle. Now `=y`.
* **Realtek NIC firmware.** `rtl_nic/rtl8168h-2.fw` added to the fetch list;
  r8169 no longer falls back to the ROM blob.
* **Residual taint from `nvme` (modules.builtin mismatch).** With the module
  signing fixed the kernel still came up `tainted=8704`:
  `nvme: module verification failed`. Our kernel has `CONFIG_BLK_DEV_NVME=y`
  (the working driver is built in), so nothing needed loading — but Talos'
  modprobe usermodehelper (`internal/app/modprobe`, invoked by the kernel's
  `request_module()`, since `CONFIG_STATIC_USERMODEHELPER_PATH=/sbin/init`)
  decides "is it built in?" by scanning the **text** `modules.builtin`, and
  Talos' base copy is generated from *Sidero's* config where the NVMe PCI
  driver is `=m`, so `nvme.ko` is absent from it. The helper therefore loaded
  Talos' `nvme.ko`, the signature check failed against our key, taint. Fix at
  the owner: the extension now ships **our** `modules.builtin` (+`.modinfo`)
  from our kernel build; the imager overlays it and re-runs `depmod`, and
  Talos enables the overlay before the first `request_module()`. Verified in
  the shipped `modules.dep.sqsh`. Confirmed on the board: `modules.builtin is
  ours` passes and the nvme taint is gone. The same mismatch then surfaced for
  **`usbhid`** (our kernel had it `=m`, so Talos' unsigned copy loaded) — fixed
  the same way with `CONFIG_USB_HID=y`; the board has no HID hardware (0 input
  devices), so nothing is lost. Shipped `modules.builtin` now carries 1589
  built-ins including both `nvme.ko` and `usbhid.ko`.
* **NPU inference: `soc0/id` for QNN.** Running real inference (Radxa's public
  ResNet50 QAIRT example, `npu-infer/`) got past library loading and failed at
  SoC detection: `No Snapdragon SOC detected → Failed to init router`. Native
  `strace` on the board (ptrace does **not** work under qemu user emulation on
  the build host — run traces on the node) caught the exact probe:
  `openat("/sys/devices/system/soc/soc0/id") = -1 ENOENT`. Two gaps: the
  `qcom-socinfo` driver was `=m` and nothing ever loads it, and mainline
  exposes `soc_id` but not `id` — a downstream-Android name QNN's proprietary
  runtime hard-codes. Fixed by `CONFIG_QCOM_SOCINFO=y` plus
  `patches/kernel/0002-soc-add-id-alias-of-soc_id-for-qualcomm-npu-userspace.patch`
  (`id` is a true alias of `soc_id`, same value). **Confirmed on the board**
  (`8e9ea87f…`): `soc0/id = 498` (QCS6490).
* **NPU inference: WORKING.** With the above, Radxa's ResNet50 QAIRT example
  runs on the CDSP: `Executing Graphs → Finished`, exit 0, **4/4 images
  classified correctly** (acoustic guitar, trifle, tabby, proboscis monkey),
  ~45–70 ms/image. Proven to be on the DSP, not the CPU: the run opens
  `/dev/fastrpc-cdsp-secure` and pushes `fastrpc_shell_unsigned_3` +
  `libQnnHtpV68Skel.so`. Two remaining compatibility shims live in the
  container (`npu-infer/`): `libcdsprpc.so` → the open `libadsprpc.so`
  (QNN dlopen()s the vendor name from a hardcoded search list that excludes
  `/usr/local/lib`), and a tmpfs sysfs shim presenting downstream's
  `/sys/devices/system/soc/soc0` layout. Full write-up and failure table:
  `npu-infer/README.md`.
* **FastRPC remote heap (NPU).** The firmware DTB wires `memory-region` only on
  the ADSP fastrpc node, and declares the heap itself as a bare `no-map`
  region with **no `compatible`** — so even ADSP fails
  (`of_reserved_mem_device_init_by_idx` → no `rmem_ops` → `-EINVAL`), and the
  kernel logs `no reserved DMA memory for FASTRPC` for both DSPs. We now ship
  our own DTB (`patches/fw-dts/0001-fastrpc-remote-heap.patch`), built from the
  firmware's own DTB so it is byte-identical apart from two properties:
  `compatible = "shared-dma-pool"` on `adsp-rpc-remote-heap@c6500000`, and
  `memory-region` on the CDSP fastrpc node. See the NPU section below for what
  this does and does not fix.

### NPU status: measured, not assumed

There is now a real functional test: `npu-test/Dockerfile` builds an arm64
image with Qualcomm's BSD-3 `fastrpc_test` plus the DSP payload from Debian's
`hexagon-dsp-binaries-radxa-dragon-q6a` (ships `fastrpc_shell_3` and
`fastrpc_shell_unsigned_3`). Run it with `/dev` mounted, privileged:

```
fastrpc_test -d 3 -U 1 -t linux -a v68      # CDSP, unsigned PD, v68
```

**Before the DTB fix** (firmware DTB, `npu-test/results/before-firmware-dtb.log`):

| test | result |
|---|---|
| `libcalculator.so` | **PASS** — sum 499500 / max 999 computed on the DSP |
| `libmultithreading.so` | **PASS** |
| `libhap_example.so` | **FAIL** on the `HAP_mem` sub-test, `0x80000600`; kernel logs `compute-cb@1: unmmap pt … ERROR` |

So the "no reserved DMA" message is **partly** benign: ordinary CDSP sessions
work without the heap. It is *not* benign for DSP-heap workloads, which is
exactly the class QNN/HTP tensor allocation falls into. The Radxa forum thread
[31078][fr-31078] reached the same conclusion independently.

**After the DTB fix** (`npu-test/results/after-fw-dts-patch.log`, same board,
same test, image `e032b103…` — i.e. before the modules.builtin fix below): **3/3 PASS**,
`RESULT: All applicable tests PASSED`, `0x80000600` errors 2 → 0, the
`HAP_mem` sub-test now passing. The heap fix is proven on the board. One
teardown-time `unmmap pt … ERROR` remains in the kernel log (cleanup of an
already-released buffer; no crash, results correct) — cosmetic, see the test
README. A full QNN/HTP inference (ResNet50 via QAIRT) is the step beyond this;
it needs the non-redistributable QAIRT SDK.

### Open

* **DP pixel-clock `WARN` on hotplug.** `disp_cc_mdss_dp_pixel_clk_src: rcg
  didn't update its configuration` (`clk-rcg2.c:136`). The RCG genuinely
  doesn't ack within 500 µs on this firmware/PHY. Cosmetic — display comes up.
  Do NOT apply the LKML "limit voltage swing to 2 for RA620" patch: Qualcomm
  rejected it for capping every DP controller, and the author withdrew it.
  The real defect is upstream's to fix, scoped to the bridge.
* **BTF mismatch for base modules** (`failed to validate module [x] BTF: -22`).
  Talos' own `.ko`s were built against a slightly different config. Cosmetic
  unless you use eBPF CO-RE against them.
* **`talosctl upgrade` is unsupported on this board.** It fails at its first
  efivar write (this firmware has no variable services) — non-destructively, but
  it will have cordoned/drained the node; and if the firmware ever gained
  variable services it would proceed to write a stock kernel over ours. See
  [`UPDATE-UPGRADE.md`](UPDATE-UPGRADE.md) for the code path and the update
  runbook.
* **Upstream the efivars patch** and report Talos' `hasEFIVars()` fragility.
  Both are genuine bugs: a mountpoint advertised for an unmountable fs, and a
  presence check used as a capability check. The FastRPC heap wiring is a
  third, board-specific candidate (firmware DTB omits `shared-dma-pool`).
* **Audio-offload on ADSP** uses the same remote heap and is fixed by the same
  DTB change; not tested (Talos has no audio path).

[fr-31078]: https://forum.radxa.com/t/dragon-q6a-fastrpc-npu-fails-fastrpc-ioctl-init-create-returns-0x80000600-on-cdsp/31078
