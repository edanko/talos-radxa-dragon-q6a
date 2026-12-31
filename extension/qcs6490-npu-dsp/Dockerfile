# Talos system extension: Qualcomm QCS6490 (Q6A) NPU / DSP support.
#
# Talos system extensions are ordinary OCI images whose root filesystem is
# overlaid onto the Talos /usr at boot. The image must contain exactly:
#   /manifest.yaml
#   /rootfs/...
#
# The rootfs is populated by scripts/40-build-extension.sh, which copies the
# QCS6490 firmware blobs and the kernel modules built from our kernel tree.
FROM scratch
COPY manifest.yaml /manifest.yaml
COPY rootfs/ /rootfs/
