#!/bin/sh
# ResNet50 (AIMET-quantized, 6490 context) on the HTP backend, then classify.
#
# Two compatibility shims, both for vendor userspace on mainline:
#  1. sysfs: QNN reads the SoC id from /sys/devices/system/soc/soc0/id
#     (downstream layout); mainline exposes it at /sys/devices/soc0.
#  2. library name: QNN dlopen()s libcdsprpc.so; the open qualcomm/fastrpc
#     build ships it as libadsprpc.so (symlinked in the image).
[ -f /sys/devices/system/soc/soc0/id ] || {
  mkdir -p /run/orig-system; mount --bind /sys/devices/system /run/orig-system 2>/dev/null
  mount -t tmpfs tmpfs /sys/devices/system 2>/dev/null
  for d in /run/orig-system/*; do ln -s "$d" "/sys/devices/system/$(basename "$d")" 2>/dev/null; done
  mkdir -p /sys/devices/system/soc/soc0
  for a in id soc_id machine family revision sku; do
    v=$(cat /sys/devices/soc0/$a 2>/dev/null) && echo "$v" > /sys/devices/system/soc/soc0/$a 2>/dev/null
  done
}
echo "soc id: $(cat /sys/devices/system/soc/soc0/id 2>/dev/null)"
cd /resnet50_qairt/6490
./qnn-net-run --backend ./libQnnHtp.so \
  --retrieve_context ./resnet50_aimet_quantized_6490.bin \
  --input_list ./test_list.txt --output_dir /tmp/output_bin 2>&1
rc=$?
echo "qnn-net-run exit=$rc"
[ $rc -eq 0 ] || exit $rc
echo "=== classifications ==="
python3 ../scripts/show_resnet50_classifications.py \
  --input_list ./test_list.txt -o /tmp/output_bin/ \
  --labels_file ../data/imagenet_classes.txt
