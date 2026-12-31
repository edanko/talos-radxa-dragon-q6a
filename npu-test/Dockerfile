# NPU/CDSP functional test for the Radxa Dragon Q6A (QCS6490).
#
# Two halves are needed to create a FastRPC session on the CDSP:
#   1. the DSP-side payload: fastrpc_shell_{,unsigned_}3 + skels. Debian ships
#      this for exactly this board as hexagon-dsp-binaries-radxa-dragon-q6a
#      (non-free-firmware); we install it at the paths FastRPC expects.
#   2. the HLOS-side userspace: Qualcomm's BSD-3 libfastrpc + fastrpc_test, with
#      its v68 skeletons. Built from source on-device (arm64 native stage).
# Run against the host's /dev and the kernel's fastrpc driver:
#   docker run --rm --privileged -v /dev:/dev npu-test fastrpc_test -d 3 -U 1 -t linux -a v68
FROM debian:sid-slim
ARG FASTRPC_REF=development

RUN sed -i 's/^Components: .*/Components: main non-free-firmware/' /etc/apt/sources.list.d/debian.sources \
 && apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends \
      hexagon-dsp-binaries-radxa-dragon-q6a \
      git ca-certificates autoconf automake libtool pkg-config make gcc g++ \
      libyaml-dev libmd-dev libbsd-dev \
 && rm -rf /var/lib/apt/lists/*

# Qualcomm's userspace. gitcompile is the project's autogen+configure wrapper.
RUN git clone --depth 1 -b "$FASTRPC_REF" https://github.com/qualcomm/fastrpc /src/fastrpc \
 && cd /src/fastrpc && ./gitcompile && make -j"$(nproc)" && make install && ldconfig

# Debian installs the payload under /usr/share/hexagon-dsp/<soc>/<board>/dsp/<dom>/
# but libfastrpc and fastrpc_shell look under ADSP_LIBRARY_PATH, conventionally
# /usr/lib/dsp/<dom>/ and /usr/lib/rfsa/adsp. Lay it out both ways.
RUN set -eu; P=/usr/share/hexagon-dsp/qcs6490/radxa/dragon-q6a/dsp; \
    mkdir -p /usr/lib/dsp /usr/lib/rfsa/adsp; \
    for d in adsp cdsp; do cp -a "$P/$d" "/usr/lib/dsp/$d"; done; \
    ln -sf /usr/lib/dsp/cdsp /usr/lib/rfsa/adsp/cdsp; \
    ln -sf /usr/lib/dsp/adsp /usr/lib/rfsa/adsp/adsp
ENV ADSP_LIBRARY_PATH=/usr/lib/dsp/cdsp:/usr/lib/rfsa/adsp:/usr/lib/dsp/adsp

# Where make install put the test's own stubs and skeletons.
RUN find /usr/local -name "*fastrpc_test*" -o -name "libcalculator*" -o -name "libhap_example*" | sort | head -n 20 > /installed.txt; cat /installed.txt
CMD ["fastrpc_test", "-d", "3", "-U", "1", "-t", "linux", "-a", "v68"]
