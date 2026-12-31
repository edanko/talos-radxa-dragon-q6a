# ResNet50 inference on the Q6A NPU (HTP backend) via the HTP quantized context
# from Radxa's public modelscope repo radxa/resnet50_qairt, run against the
# host's /dev/fastrpc-cdsp. Layers on npu-test (which provides the DSP payload
# and Qualcomm's open libadsprpc).
FROM npu-test:q6a
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends python3-numpy strace && rm -rf /var/lib/apt/lists/*
# Fetch the public ModelScope sample at build time. Only the 6490 model and
# the shared data/scripts trees are needed.
RUN git clone --depth 1 https://www.modelscope.cn/radxa/resnet50_qairt.git /resnet50_qairt \
 && rm -rf /resnet50_qairt/.git /resnet50_qairt/9075 /resnet50_qairt/8280
WORKDIR /resnet50_qairt/6490
# Qualcomm's runtime dlopen()s "libcdsprpc.so" from a hardcoded search list:
# <cwd>, <arch-multiarch>/lib, /lib, /usr/lib -- it does NOT look in
# /usr/local/lib (proved with strace). Put the open qualcomm/fastrpc build,
# which is the same library, where it actually looks.
RUN for d in /usr/lib /usr/lib/aarch64-linux-gnu /lib /lib/aarch64-linux-gnu; do \
      mkdir -p "$d"; \
      ln -sf /usr/local/lib/libadsprpc.so "$d/libcdsprpc.so"; \
      ln -sf /usr/local/lib/libadsprpc.so.1 "$d/libcdsprpc.so.1"; \
    done && ldconfig
ENV ADSP_LIBRARY_PATH=/resnet50_qairt/6490:/usr/lib/dsp/cdsp:/usr/lib/rfsa/adsp:/usr/lib/dsp/adsp
RUN chmod +x /resnet50_qairt/6490/qnn-net-run
COPY run.sh /run.sh
# strace kept in: ptrace only works natively on the board, keep it for diagnosis.
CMD ["/run.sh"]
