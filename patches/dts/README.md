# Optional board DTS patches

This directory is for **board-specific** DTS changes (GPIO keys, panel wiring,
lane configuration, ...) applied by `scripts/20-build-dtb.sh` to the board DTS
selected by `DTS_SOURCE` (`radxa` for 6.18, `mainline` as an override).

The shipping `7x` profile uses `DTS_SOURCE=firmware`, so its patches live in
[`../fw-dts/`](../fw-dts) instead. Add `*.patch` files here only when working
with the Radxa or mainline board DTS:

```sh
PROFILE=6.18 ./scripts/20-build-dtb.sh          # pristine DTS in place
cd work/kernel-src
D=arch/arm64/boot/dts/qcom/qcs6490-radxa-dragon-q6a.dts
cp "$D" /tmp/q6a.dts.orig
# edit "$D", then generate a -p1 patch against the pristine copy
diff -u --label "a/$D" --label "b/$D" /tmp/q6a.dts.orig "$D" \
  > ../../patches/dts/0001-description.patch
```

Patches are applied with `patch -p1 --forward` after the pristine DTS is put in
place, so re-runs are idempotent and edits made directly in `work/` are not
preserved. Do not add a DTS patch to chase a boot failure: the DTB was never
the Q6A's boot blocker — see `docs/DEBUG-BLACK-SCREEN.md`.
