# syntax=docker/dockerfile:1.7
#
# pycurl（不含 IMPERSONATE）：自编 curl + ngtcp2 / nghttp3，TLS 用 Alpine 的 OpenSSL 3.5
#
# 三个出口：
#   build   编译 ngtcp2 / nghttp3 / curl 与 pycurl，auditwheel 把 DT_NEEDED 闭包收进
#           pycurl.libs/，产出 /wheels（wheel + SHA256SUMS + system-packages.txt + 索引）
#   wheel   FROM scratch，只有 /wheels —— wheelhouse 镜像，供上层 bind mount 消费
#   runtime 只从 wheelhouse 装 pycurl，没有编译工具，也没有 /wheels
#
# 镜像里不带 ddddocr / onnxruntime：OCR 由上层从各自的 wheelhouse 装。因此这条线同时供给
# latest 与 lite-latest 两个 tag（同一个 manifest）。
ARG ALPINE_VERSION=3.24
# loong64 没有官方 alpine 镜像，构建时传 --build-arg BASE_IMAGE=ghcr.io/loong64/alpine:3.24
ARG BASE_IMAGE=alpine:${ALPINE_VERSION}
# cryptography 与 pycurl 一起放进 wheelhouse：QD 的 MySQL 连接在 caching_sha2_password
# 下需要它。版本独立于 curl / pycurl，可由 CI 覆盖。
ARG CRYPTOGRAPHY_VERSION=50.0.2

########################################################################
# cryptography：Rust 源码编译，供 MySQL caching_sha2_password 使用
#
# 不从 Alpine 的 py3-cryptography apk 重打包：那个包的 .so 动态链接系统 OpenSSL，
# wheel 不再自包含；而且 apk 里的 WHEEL 标签是 linux_*（armv7/armhf 还误写成
# armv8l），要额外改写元数据。这里与 pycurl 走同一条 auditwheel 收依赖的路径，
# 产物自带 libssl/libcrypto，换基座或升 Alpine 大版本不受影响。
#
# build isolation 是必需的：cryptography 50 要求 maturin>=1.14.1，Alpine 3.24 的
# py3-maturin 只有 1.11.5。少数没有 maturin 轮子的架构（armv6 / s390x / loong64）
# 由 pip 从 sdist 现编 maturin，需要 cargo（已装）。
#
# 单独成 stage 是为了让本地能只测这一段，也让改 cryptography 版本不失效 curl /
# pycurl 的编译缓存。
########################################################################
FROM ${BASE_IMAGE} AS crypto-build

ARG APK_MIRROR=""
ARG PIP_MIRROR=""
ARG CRYPTOGRAPHY_VERSION=50.0.2
ARG AUDITWHEEL_VERSION=6.8.2
ARG TARGETVARIANT

RUN if [ -n "${APK_MIRROR}" ]; then \
        sed -i "s|https://dl-cdn.alpinelinux.org|${APK_MIRROR%/}|g" /etc/apk/repositories; \
    fi \
 && cat /etc/apk/repositories

# rust 包只带 rustc，cargo 是独立包；cryptography 的 Rust 构建与 maturin 自举都要它
RUN apk add --no-cache \
        build-base python3 python3-dev py3-pip \
        openssl-dev libffi-dev pkgconf \
        rust cargo patchelf

COPY patches /patches
COPY src/pack_wheel.py src/compliance.py /usr/local/bin/
COPY src/licenses /usr/local/share/qdpack/licenses

# 与 build 阶段同一条 armv6 补丁逻辑：官方 auditwheel 6.8.2 的 Architecture 枚举
# 里没有 armv6l，repair 在 armhf 上直接抛 ValueError。
RUN set -eux; \
    if [ -n "${PIP_MIRROR}" ]; then pip_args="-i ${PIP_MIRROR}"; else pip_args=""; fi; \
    if [ "${TARGETVARIANT}" = "v6" ]; then \
        python3 -m pip download --no-cache-dir --no-deps --no-binary=:all: \
            ${pip_args} -d /tmp/aw "auditwheel==${AUDITWHEEL_VERSION}"; \
        tar -C /tmp -xzf /tmp/aw/auditwheel-*.tar.gz; \
        cd /tmp/auditwheel-${AUDITWHEEL_VERSION}; \
        patch -p1 < /patches/0001-support-musllinux-armv6l.patch; \
        python3 -m pip install --no-cache-dir --break-system-packages ${pip_args} .; \
        cd /; rm -rf /tmp/aw /tmp/auditwheel-${AUDITWHEEL_VERSION}; \
    else \
        python3 -m pip install --no-cache-dir --break-system-packages \
            ${pip_args} "auditwheel==${AUDITWHEEL_VERSION}"; \
    fi; \
    python3 -m auditwheel --version

# armv6 的平台标签不能从 uname 推：QEMU 默认 CPU 报 armv7l，CI 上则可能跑在 arm64
# runner 的内核兼容模式里报 aarch64，两者都推不出 armv6l。因此这里显式声明 bdist_wheel
# 的标签来源（_PYTHON_HOST_PLATFORM）与 auditwheel 的策略来源（AUDITWHEEL_ARCH），
# 前者还必须写在 pip wheel 之前才生效——maturin 在构建时就定下标签。Cargo 侧同样显式
# 指定目标，让 rustc 按 armv6 生成代码；QEMU_CPU 则管住构建期新起的进程（build script、
# 探测程序），使它们看到的是真实 CPU 而不是 QEMU 的默认模型。
RUN set -eux; \
    if [ -n "${PIP_MIRROR}" ]; then \
        pip_args="-i ${PIP_MIRROR}"; \
        export PIP_INDEX_URL="${PIP_MIRROR}"; \
    else pip_args=""; fi; \
    arch_args=""; \
    [ "${TARGETVARIANT}" != "v6" ] || arch_args="--expect-arch armv6l"; \
    if [ "${TARGETVARIANT}" = "v6" ]; then \
        export QEMU_CPU=arm1176; \
        export _PYTHON_HOST_PLATFORM=linux-armv6l; \
        export AUDITWHEEL_ARCH=armv6l; \
        export CARGO_BUILD_TARGET=armv6-alpine-linux-musleabihf; \
    fi; \
    python3 -m pip wheel --no-cache-dir --no-binary cryptography --no-deps \
        ${pip_args} --wheel-dir /raw "cryptography==${CRYPTOGRAPHY_VERSION}"; \
    python3 /usr/local/bin/pack_wheel.py \
        --wheel-dir /raw \
        --out-dir /wheels \
        --expect-version "${CRYPTOGRAPHY_VERSION}" \
        ${arch_args} \
        --require-lib 'libssl*.so.3*' \
        --require-lib 'libcrypto*.so.3*'

########################################################################
# 构建：编译传输栈 + pycurl
########################################################################
FROM ${BASE_IMAGE} AS build

ARG APK_MIRROR=""
ARG PIP_MIRROR=""
ARG GIT_DOMAIN="https://github.com"
ARG PYCURL_VERSION=7.49.0
# OpenSSL 3.5 为 LTS（支持至 2030-04），3.5.0+ 原生提供 QUIC API，ngtcp2 1.12+ 可直接对接，
# 无需已废弃的 quictls fork。Alpine 3.24 的 openssl 已是 3.5.9（与本文件旧版自编版本同号），
# 直接用发行版包：省一次全量编译，CA 路径也天然是 /etc/ssl
ARG CURL_VERSION=8.23.0
ARG NGTCP2_VERSION=1.25.0
ARG NGHTTP3_VERSION=1.18.0
ARG AUDITWHEEL_VERSION=6.8.2
# 由全局 ARG 继承；这里重新声明才能在本 stage 的 RUN 里使用
ARG CRYPTOGRAPHY_VERSION
# 自动平台参数要在每个 stage 内重新声明才能用于 RUN
ARG TARGETVARIANT

LABEL maintainer="a76yyyy <q981331502@163.com>"
LABEL org.opencontainers.image.source=https://github.com/qd-today/pycurl-docker

RUN if [ -n "${APK_MIRROR}" ]; then \
        sed -i "s|https://dl-cdn.alpinelinux.org|${APK_MIRROR%/}|g" /etc/apk/repositories; \
    fi \
 && cat /etc/apk/repositories

# 构建阶段整层都会被丢弃，不需要 .build_deps 那套「装完再删、把被覆盖的库备份再还原」的
# 把戏。patchelf 是 auditwheel 改写 RPATH 时调用的外部程序
RUN apk add --no-cache \
        autoconf automake libtool m4 pkgconf \
        build-base linux-headers perl bzip2 git wget \
        openssl-dev \
        nghttp2-dev zlib-dev brotli-dev libidn2-dev libgsasl-dev krb5-dev \
        zstd-dev c-ares-dev libpsl-dev \
        python3 python3-dev py3-pip py3-setuptools py3-wheel \
        patchelf

# --prefix=/usr --libdir=lib：装进系统路径，auditwheel 才能在默认搜索路径里定位到它们
RUN set -eux; \
    git clone --depth 1 -b v${NGHTTP3_VERSION} ${GIT_DOMAIN}/ngtcp2/nghttp3 /tmp/nghttp3; \
    cd /tmp/nghttp3; \
    git submodule update --init; \
    autoreconf -fi; \
    ./configure --prefix=/usr --libdir=/usr/lib --enable-lib-only; \
    make -j"$(nproc)"; \
    make install; \
    cd /; rm -rf /tmp/nghttp3

RUN set -eux; \
    git clone --depth 1 -b v${NGTCP2_VERSION} ${GIT_DOMAIN}/ngtcp2/ngtcp2 /tmp/ngtcp2; \
    cd /tmp/ngtcp2; \
    git submodule update --init; \
    autoreconf -fi; \
    ./configure --prefix=/usr --libdir=/usr/lib --enable-lib-only --with-openssl; \
    make -j"$(nproc)"; \
    make install; \
    cd /; rm -rf /tmp/ngtcp2

# 发布 tarball 自带 configure，不需要 autoreconf。--disable-static：wheel 里要的是动态库
RUN set -eux; \
    cd /tmp; \
    wget -q https://curl.se/download/curl-${CURL_VERSION}.tar.bz2; \
    tar xjf curl-${CURL_VERSION}.tar.bz2; \
    rm curl-${CURL_VERSION}.tar.bz2; \
    cd /tmp/curl-${CURL_VERSION}; \
    ./configure \
        --with-openssl=/usr \
        --with-nghttp2=/usr \
        --with-nghttp3=/usr \
        --with-ngtcp2=/usr \
        --prefix=/usr \
        --libdir=/usr/lib \
        --enable-ipv6 \
        --enable-unix-sockets \
        --with-libidn2 \
        --disable-static \
        --disable-ldap \
        --with-pic \
        --with-gssapi \
        --enable-ares; \
    make -j"$(nproc)"; \
    make install; \
    curl --version | grep -q HTTP3; \
    cd /; rm -rf /tmp/curl-${CURL_VERSION}

# pycurl 官方只有 sdist（PyPI 无 musllinux 轮子），这里编出 linux_<arch> wheel，交给
# auditwheel 改标签。--no-build-isolation：用 apk 的 setuptools/wheel，不去 PyPI 再取一遍
# 合规模块与许可证全文：pack_wheel.py 在收尾（--compliance）时按同目录 import。
# 只进构建阶段，运行镜像里没有这些文件。
#
# armv6 有两件事要做，都只影响这一条线：
#   1) 打补丁的 auditwheel。它的 Architecture 枚举里没有 armv6l，detect() 直接抛 ValueError，
#      连 repair --help 都起不来。补丁随仓库走（patches/）、按 AUDITWHEEL_VERSION 固定，
#      改四处：加枚举、补 musllinux 策略的 armv6l 符号表、补 libc soname 映射（Alpine armhf
#      的 soname 是 libc.musl-armhf.so.1）、放行「目标 armv6l 却读到 armv7l ELF 头」的情况
#      ——后两者源于 armv6 与 armv7 共用同一 EM_ARM 和解释器名，工具无从区分。
#      从 sdist 装不用 --no-build-isolation：版本由 setuptools_scm 定，apk 里没有它。
#   2) 显式声明目标平台。标签不能靠 uname 推：armv6 的 wheel 任务跑在原生 arm64 runner
#      的内核 compat 模式下（uname 报 aarch64），而 QEMU 构建默认报 armv7l，两者都推不出
#      armv6l。因此用 _PYTHON_HOST_PLATFORM 让 bdist_wheel 打出 linux_armv6l，用
#      AUDITWHEEL_ARCH 让补丁版 auditwheel 按 armv6l 定策略。编译本身不依赖这两个变量：
#      Alpine armhf 的 gcc 默认就是 -march=armv6，标签与指令集是两件事，两件都要对，
#      后者由 pack_wheel.py 的 --expect-arch 复核。
#
# 这一段放在编译之后，是为了让改补丁不失效 nghttp3 / ngtcp2 / curl 的编译缓存。
COPY patches /patches

RUN set -eux; \
    if [ -n "${PIP_MIRROR}" ]; then pip_args="-i ${PIP_MIRROR}"; else pip_args=""; fi; \
    if [ "${TARGETVARIANT}" = "v6" ]; then \
        python3 -m pip download --no-cache-dir --no-deps --no-binary=:all: \
            ${pip_args} -d /tmp/aw "auditwheel==${AUDITWHEEL_VERSION}"; \
        tar -C /tmp -xzf /tmp/aw/auditwheel-*.tar.gz; \
        cd /tmp/auditwheel-${AUDITWHEEL_VERSION}; \
        patch -p1 < /patches/0001-support-musllinux-armv6l.patch; \
        python3 -m pip install --no-cache-dir --break-system-packages \
            ${pip_args} .; \
        cd /; rm -rf /tmp/aw /tmp/auditwheel-${AUDITWHEEL_VERSION}; \
    else \
        python3 -m pip install --no-cache-dir --break-system-packages \
            ${pip_args} "auditwheel==${AUDITWHEEL_VERSION}"; \
    fi; \
    python3 -m auditwheel --version

COPY src/pack_wheel.py src/compliance.py /usr/local/bin/
COPY src/licenses /usr/local/share/qdpack/licenses

RUN set -eux; \
    if [ -n "${PIP_MIRROR}" ]; then pip_args="-i ${PIP_MIRROR}"; else pip_args=""; fi; \
    arch_args=""; \
    [ "${TARGETVARIANT}" != "v6" ] || arch_args="--expect-arch armv6l"; \
    if [ "${TARGETVARIANT}" = "v6" ]; then \
        export _PYTHON_HOST_PLATFORM=linux-armv6l; \
        export AUDITWHEEL_ARCH=armv6l; \
    fi; \
    PYCURL_SSL_LIBRARY=openssl \
    python3 -m pip wheel --no-cache-dir --no-build-isolation --no-deps \
        ${pip_args} --wheel-dir /raw "pycurl==${PYCURL_VERSION}"; \
    python3 /usr/local/bin/pack_wheel.py \
        --wheel-dir /raw \
        --out-dir /wheels \
        --expect-version "${PYCURL_VERSION}" \
        ${arch_args} \
        --require-lib 'libcurl*.so.4*' \
        --require-lib 'libssl*.so.3*' \
        --require-lib 'libcrypto*.so.3*' \
        --require-lib 'libngtcp2*.so.*' \
        --require-lib 'libnghttp3*.so.*'

# cryptography 在独立 stage 编译；把它的 wheel 并进同一个 wheelhouse，
# 这样索引、SHA256SUMS、NOTICE 都由下面同一次 --emit-index --compliance 生成。
COPY --from=crypto-build /wheels/ /wheels/

# apk 清单随 wheelhouse 发布，上层照单安装即可，不必各自维护
COPY system-packages.txt /wheels/system-packages.txt

# 把 curl 命令行收进 /opt/curl-cli：二进制 + 它实际链接的库。
# 用 ldd 结果收集而不是手写库名：库的集合随编译配置变（HTTP/3 后端、TLS 实现），
# 手写清单迟早会漏一个，报错还表现在运行期。
RUN set -eux; \
    mkdir -p /opt/curl-cli; \
    cp /usr/bin/curl /opt/curl-cli/curl; \
    ldd /usr/bin/curl 2>/dev/null \
        | sed -n 's/.*=> \(\/[^ ]*\).*/\1/p; s/^\s*\(\/[^ ]*\) (0x[0-9a-f]*).*/\1/p' \
        | sort -u \
        | while read -r lib; do cp -L "$lib" /opt/curl-cli/ 2>/dev/null || true; done; \
    ls -1 /opt/curl-cli


# 自检装的就是刚编出的那一个 wheel：用 --no-index 是有意的——不给索引参与的机会，
# 确保验证的就是这个产物本身。与 runtime 的消费方式（extra-index）无关。
# armv6 这一步同样要把 QEMU 定到 arm1176：wheel 已按真实指令集打过 armv6l 标签，而 pip
# 在默认 QEMU 下自称 armv7l，会判定「没有可安装的版本」——自检失败恰恰说明标签生效了。
# 注释必须写在 RUN 之前：Docker 把续行拼成一行，行内 # 会把后面的命令整段注释掉，
# 自检步骤必须整条独立，否则整段会被静默跳过。
# 自编库的版本在这里落盘，compliance.py 从 /wheels/component-versions 读，不再靠
# QD_LIB_VERSIONS 人工补。写这些名字还有第二个作用：出现在这个文件里的组件就是
# 「我们自己编的」，用来区分「借用 apk 出处的自编 curl」和「apk 原装库」。
RUN set -eux; \
    mkdir -p /wheels; \
    printf '%s\n' \
        "curl=${CURL_VERSION}" \
        "ngtcp2=${NGTCP2_VERSION}" \
        "nghttp3=${NGHTTP3_VERSION}" \
        "cryptography=${CRYPTOGRAPHY_VERSION}" > /wheels/component-versions; \
    cat /wheels/component-versions; \
    python3 /usr/local/bin/pack_wheel.py --emit-index --compliance --out-dir /wheels; \
    cd /wheels; \
    sha256sum ./*.whl > SHA256SUMS; \
    ls -l; \
    cat SHA256SUMS; \
    apk add --no-cache py3-cffi; \
    if [ "${TARGETVARIANT}" = "v6" ]; then export _PYTHON_HOST_PLATFORM=linux-armv6l; fi; \
    python3 -m pip install --no-cache-dir --break-system-packages \
        --no-index --find-links /wheels "pycurl==${PYCURL_VERSION}"; \
    python3 -m pip install --no-cache-dir --break-system-packages \
        --no-index --find-links /wheels --no-deps "cryptography==${CRYPTOGRAPHY_VERSION}"; \
    python3 -c "import pycurl; assert pycurl.version_info()[4] & pycurl.CURL_VERSION_HTTP3"; \
    python3 -c "from cryptography.hazmat.primitives.asymmetric import rsa, padding; from cryptography.hazmat.primitives import hashes; k=rsa.generate_private_key(public_exponent=65537, key_size=2048); m=b'qd'; c=k.public_key().encrypt(m, padding.OAEP(mgf=padding.MGF1(hashes.SHA1()), algorithm=hashes.SHA1(), label=None)); assert k.decrypt(c, padding.OAEP(mgf=padding.MGF1(hashes.SHA1()), algorithm=hashes.SHA1(), label=None)) == m"

########################################################################
# wheelhouse 出口（CI 用 --output type=local 或按 digest 推送）
########################################################################
FROM scratch AS wheel

COPY --from=build /wheels/ /wheels/

########################################################################
# 编译产物（两段式构建的第一段导出物）
#
# 除 wheel 外还带上 curl 命令行二进制：runtime 阶段要用它，不然 runtime 只能回头
# 依赖 build stage，跨 runner 就断了。
#
#   docker buildx build --target artifacts --output type=local,dest=dist .
########################################################################
FROM scratch AS artifacts

COPY --from=build /wheels/ /wheels/
COPY --from=build /opt/curl-cli/ /opt/curl-cli/

########################################################################
# 外部 wheel 载体（两段式构建的接缝）
#
# wheel 的构建与 runtime 的组装要能分在不同 runner 上：wheel 在原生 arm64 runner 上
# 编（armv6 那次 2 分钟，QEMU 下要 32 分钟），runtime 组装在 x86_64 上做——因为
# arm64 runner 走内核 compat 模式时 Python 自报 linux-aarch64，uv 在那种环境下装
# armv7l 的 wheel 会挂死（实测 A/B 两组都超时，pip 能过但慢一步）。
#
# 用法：
#   1) docker buildx build --target wheel --output type=local,dest=dist .
#   2) docker buildx build --target runtime --build-context wheelsrc=dist .
# 单步 docker build 会因为没有 wheelsrc 而失败（/w 为空），这是有意的：宁可报错，
# 也不要静默构建出一个没有 pycurl 的镜像。
########################################################################
FROM scratch AS wheelsrc

########################################################################
# 从产物构造 wheelhouse 镜像（两段式的第二段，不需要重新编译）
#
#   docker buildx build --target wheel-from-artifacts \
#     --build-context wheelsrc=dist .
########################################################################
FROM scratch AS wheel-from-artifacts

COPY --from=wheelsrc /wheels /wheels

########################################################################
# 运行时出口：只有解释器 + wheelhouse 里的 pycurl，没有编译工具、没有 OCR
#
# 不用 COPY --from=build /wheels + RUN rm -rf：COPY 与 RUN 是两层，删掉的字节仍留在下层。
# bind mount 只在这条 RUN 里存在，装完随 layer 一起消失，镜像里没有 /wheels。
########################################################################
FROM ${BASE_IMAGE} AS runtime

# Docker 自动提供的目标平台参数。不能用 uname -m 判断：buildkit 的 RUN 里 uname 返回的
# 是构建环境的内核架构（armv6 构建实测返回 aarch64），不是 --platform 指定的那个。
ARG TARGETARCH
ARG TARGETVARIANT
ARG PYCURL_VERSION=7.49.0
ARG APK_MIRROR=""
ARG PIP_MIRROR=""

LABEL maintainer="a76yyyy <q981331502@163.com>"
LABEL org.opencontainers.image.source=https://github.com/qd-today/pycurl-docker

RUN if [ -n "${APK_MIRROR}" ]; then \
        sed -i "s|https://dl-cdn.alpinelinux.org|${APK_MIRROR%/}|g" /etc/apk/repositories; \
    fi \
 && cat /etc/apk/repositories

# 清单写错会在这里构建失败，不会等到上层才发现。
#
# uv 只用来装 wheel：它是 27 MiB 的独立二进制，装完必须删掉，否则白占镜像体积
# （实测 dev 镜像里 uv 一个就占 27 MB）。删除必须和安装发生在同一个 RUN 里——
# 分成两层的话，删掉的字节仍留在下层，镜像不会变小。
#
# --extra-index-url 指向 wheelhouse 的 PEP 503 索引，--index-url 保底走 PyPI：
# 本地有同名包一定优先（实测过）。--no-cache：否则解压副本会留在镜像层里。
# 统一用 uv：runtime 组装在 x86_64 上跑（见 wheelsrc 那段说明）。
#
# armv6 这一层要把 QEMU 的 CPU 模型定到 arm1176：wheel 的标签已经是按真实指令集打过的
# musllinux_1_2_armv6l，而 QEMU 默认模拟「能模拟的全部特性」，uv 会自称 armv7l 并拒装
# 这个 wheel（回落到 PyPI 的 sdist，缺 curl-config 直接失败）。QEMU_CPU 只对 RUN 内新起的
# 进程生效，所以必须写在 uv 之前。
RUN --mount=type=bind,from=wheelsrc,source=wheels,target=/w \
    set -eux; \
    if [ "${TARGETVARIANT}" = "v6" ]; then export QEMU_CPU=arm1176; fi; \
    apk add --no-cache $(cat /w/system-packages.txt) uv; \
    uv pip install --system --break-system-packages --no-cache --no-compile-bytecode \
        --index-url "${PIP_MIRROR:-https://pypi.org/simple}" \
        --extra-index-url file:///w/simple \
        "pycurl==${PYCURL_VERSION}"; \
    uv pip check --system; \
    python3 -c "import pycurl; print(pycurl.version)"; \
    apk del uv


# curl 命令行：二进制与它的私有库放在一起，用包装脚本限定 LD_LIBRARY_PATH 的作用域，
# 免得污染镜像里其他进程的库解析。
# --chmod 是必须的：--output type=local 导出产物时会丢可执行位，再通过
# --build-context 拷回来就没有执行权限了（冒烟时报 "can't execute: Permission denied"）。
# 目录里还有 curl 的私有 .so，一并给 755 无害。
COPY --chmod=0755 --from=wheelsrc /opt/curl-cli /opt/curl-cli
RUN set -eux; \
    printf '#!/bin/sh\nexec env LD_LIBRARY_PATH=/opt/curl-cli /opt/curl-cli/curl "$@"\n' \
        > /usr/local/bin/curl; \
    chmod +x /usr/local/bin/curl; \
    curl --version | head -1

CMD ["python3", "-c", "import pycurl; print(pycurl.version)"]
