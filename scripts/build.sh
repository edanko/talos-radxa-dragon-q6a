#!/usr/bin/env bash
# Build the complete Radxa Dragon Q6A Talos image from scratch.
#
#   ./scripts/build.sh
#
# Outputs (in ./dist):
#   metal-arm64-q6a.raw        - flashable disk image
#   metal-arm64-q6a.raw.zst    - zstd-compressed disk image
#   SHA256SUMS
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

echo "==> [1/3] building kernel"
"$HERE/10-build-kernel.sh"

echo "==> [2/3] building device tree blob"
"$HERE/20-build-dtb.sh"

echo "==> [3/3] assembling disk image"
"$HERE/30-assemble-image.sh"

echo "==> done"
