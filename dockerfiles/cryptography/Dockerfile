# syntax=docker/dockerfile:1.7
#
# cryptography：musllinux wheel 的独立构建线
#
# 为什么单独一个 Dockerfile、单独一个 CI job：
#   1) 它与 pycurl 没有共享产物，唯一的关系是「最后都放进同一个 wheelhouse」。写在
#      同一个 Dockerfile 里时，BuildKit 会把两条根 stage 并行执行，在 4 核 runner 上
#      互相抢 CPU——arm/v6 那次 crypto 阶段两小时没有推进，背景就是它与 curl /
#      ngtcp2 / pycurl 的编译并发。
#   2) 产物与线路无关：主线与 ja3 线用的是同一份 wheel，拆出来只编一次。
#   3) 能独立设超时与缓存 scope：s390x 上单是编译 maturin 就要 98 分钟，pycurl 侧
#      几分钟就好，绑在一个 job 里只能迁就最慢的那个。
#
# 出口只有一个：
#   artifacts —— /wheels/*.whl，由上层用 --build-context 传入 pycurl 的构建。
#                这里不生成索引、SHA256SUMS、NOTICE：合并后由 wheelhouse 统一算。
#
# 不复用 Alpine 的 py3-cryptography apk：它的 .so 动态链接系统 OpenSSL，wheel 不再
# 自包含；而且包内 WHEEL 标签是 linux_*（armv7/armhf 还误写成 armv8l），要额外改写
# 元数据才能用。这里与 pycurl 走同一条 auditwheel 收依赖的路径。
ARG ALPINE_VERSION=3.24
# loong64 没有官方 alpine 镜像，构建时传 --build-arg BASE_IMAGE=ghcr.io/loong64/alpine:3.24
ARG BASE_IMAGE=alpine:${ALPINE_VERSION}
# 版本与 pycurl 的 Dockerfile 必须一致：check_versions.py 会比对所有 Dockerfile 里
# 同名 ARG 的默认值
ARG CRYPTOGRAPHY_VERSION=50.0.2
ARG MATURIN_VERSION=1.14.1

########################################################################
# maturin：cryptography 的构建后端，先独立成 stage
#
# cryptography 50 要求 maturin>=1.14.1，而 Alpine 3.24 的 py3-maturin 只有 1.11.5，
# 所以必须从 PyPI 取。多数架构有 musllinux wheel，几秒装完；s390x / loong64 没有，
# 只能从 sdist 现编（s390x 实测 98 分钟）。
#
# 单独成 stage 的意义就在这里：这段慢可以独占缓存层与 job 超时，不会连累
# cryptography 本体，也不必每次重建。先试 wheel 再退源码，是为了让有 wheel 的架构
# 不必白编一遍 maturin。
########################################################################
FROM ${BASE_IMAGE} AS maturin-build

ARG APK_MIRROR=""
ARG PIP_MIRROR=""
ARG MATURIN_VERSION=1.14.1
ARG TARGETVARIANT

RUN if [ -n "${APK_MIRROR}" ]; then \
        sed -i "s|https://dl-cdn.alpinelinux.org|${APK_MIRROR%/}|g" /etc/apk/repositories; \
    fi \
 && cat /etc/apk/repositories

# build-base / rust / cargo 只在退回源码时才用得上，统一装上：apk 装 rust 约 5 秒，
# 比按条件分支再装一次更简单
RUN apk add --no-cache \
        build-base python3 py3-pip rust cargo

# armv6 必须在这里就声明目标平台，与下面 crypto-build 的声明保持一致：QEMU 默认
# CPU 报 armv7l，pip 会挑 `maturin-*-musllinux_1_1_armv7l.whl`；而安装那一步已经把
# 平台声明成 linux-armv6l，标签对不上，报的是「找不到 maturin」这种看不出因果的错。
# 声明之后取的是 maturin 专门发布的 `py3-none-linux_armv6l.whl`。
RUN set -eux; \
    if [ -n "${PIP_MIRROR}" ]; then export PIP_INDEX_URL="${PIP_MIRROR}"; fi; \
    if [ "${TARGETVARIANT}" = "v6" ]; then export _PYTHON_HOST_PLATFORM=linux-armv6l; fi; \
    mkdir -p /maturin; \
    python3 -m pip download --no-cache-dir --no-deps --only-binary=:all: \
        --dest /maturin "maturin==${MATURIN_VERSION}" \
    || python3 -m pip wheel --no-cache-dir --no-deps --no-binary maturin \
        --wheel-dir /maturin "maturin==${MATURIN_VERSION}"; \
    ls -l /maturin

########################################################################
# cryptography 本体
#
# --no-build-isolation 是这里的关键：maturin 已由上一个 stage 备好，pip 不必再去
# PyPI 解析构建依赖（在 s390x / loong64 上就是这一步最慢）。代价是构建期依赖要自己
# 备齐：maturin 负责 Rust 侧，py3-cffi 提供 _cffi_backend（cryptography 构建与运行
# 都要它），py3-setuptools 是 cryptography-cffi 的 build script 主动调用的——它用
# setuptools 算 Python 的 include 路径，缺了会在 cargo 阶段直接 fail（不是 pip 报错，
# 报错藏在 cargo build script 的 stderr 里），openssl-dev / pkgconf 供 Rust 侧探测
# OpenSSL。
########################################################################
FROM ${BASE_IMAGE} AS crypto-build

ARG APK_MIRROR=""
ARG PIP_MIRROR=""
ARG CRYPTOGRAPHY_VERSION=50.0.2
ARG MATURIN_VERSION=1.14.1
ARG AUDITWHEEL_VERSION=6.8.2
ARG TARGETVARIANT

RUN if [ -n "${APK_MIRROR}" ]; then \
        sed -i "s|https://dl-cdn.alpinelinux.org|${APK_MIRROR%/}|g" /etc/apk/repositories; \
    fi \
 && cat /etc/apk/repositories

RUN apk add --no-cache \
        build-base python3 python3-dev py3-pip py3-cffi py3-setuptools \
        openssl-dev libffi-dev pkgconf \
        rust cargo patchelf

COPY patches /patches
COPY src/pack_wheel.py src/compliance.py /usr/local/bin/
COPY src/licenses /usr/local/share/qdpack/licenses
COPY --from=maturin-build /maturin /maturin

# 与 pycurl 的 Dockerfile 同一条 armv6 补丁逻辑：官方 auditwheel 6.8.2 的
# Architecture 枚举里没有 armv6l，repair 在 armhf 上直接抛 ValueError。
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
# runner 的内核兼容模式里报 aarch64，两者都推不出 armv6l。因此显式声明 bdist_wheel 的
# 标签来源（_PYTHON_HOST_PLATFORM）与 auditwheel 的策略来源（AUDITWHEEL_ARCH），前者
# 必须写在 pip wheel 之前才生效——maturin 在构建时就定下标签。Cargo 侧同样显式指定
# 目标，让 rustc 按 armv6 生成代码；QEMU_CPU 管住构建期新起的进程（build script、
# 探测程序），使它们看到的是真实 CPU 而不是 QEMU 的默认模型。
#
# 这一层只做需要网络的事情：装 maturin、取 sdist、预取 cargo 依赖。
#
# 为什么不能直接用 `pip download --no-binary cryptography` 取 sdist：它为了解析依赖
# 同样要走 PEP 517 的 prepare_metadata，于是又调一次 `cargo metadata` 去更新 crates.io
# 索引——那不是编译，是下载阶段的元数据查询，没有任何超时。CI 上见过它卡在
# "Preparing metadata" 三小时不动，而真正的编译根本还没开始。
#
# 因此这里按 URL 直接取 tarball（从 PyPI 的 JSON 接口解析），完全不经过 PEP 517；
# 依赖预取交给 cargo fetch。
#
# cargo fetch 用「有限重试 + 硬超时」而不是调小 HTTP 超时：设过
# CARGO_HTTP_TIMEOUT / CARGO_HTTP_MULTIPLEXING=false 的那两次，反而在 Updating
# crates.io index 上停滞到超时；同一环境下不设这些变量时 3 秒就取完了全部依赖。
# 说明问题在链路的间歇性，不在客户端参数——外层 timeout 才能把停转换成可重试的失败。
RUN set -eux; \
    if [ -n "${PIP_MIRROR}" ]; then \
        pip_args="-i ${PIP_MIRROR}"; \
        export PIP_INDEX_URL="${PIP_MIRROR}"; \
    else pip_args=""; fi; \
    if [ "${TARGETVARIANT}" = "v6" ]; then \
        export _PYTHON_HOST_PLATFORM=linux-armv6l; \
        export AUDITWHEEL_ARCH=armv6l; \
        export CARGO_BUILD_TARGET=armv6-alpine-linux-musleabihf; \
    fi; \
    python3 -m pip install --no-cache-dir --break-system-packages --no-index \
        --find-links /maturin "maturin==${MATURIN_VERSION}"; \
    maturin --version; \
    mkdir -p /src; \
    python3 -c "import json, sys, urllib.request as u; v = sys.argv[1]; d = json.load(u.urlopen('https://pypi.org/pypi/cryptography/' + v + '/json', timeout=30)); url = [f['url'] for f in d['urls'] if f['packagetype'] == 'sdist'][0]; print('sdist:', url); u.urlretrieve(url, '/src/cryptography-' + v + '.tar.gz')" "${CRYPTOGRAPHY_VERSION}"; \
    tar -xzf "/src/cryptography-${CRYPTOGRAPHY_VERSION}.tar.gz" -C /src; \
    cd "/src/cryptography-${CRYPTOGRAPHY_VERSION}/src/rust"; \
    ok=0; \
    for i in 1 2 3; do \
        timeout 600 cargo fetch --locked && { ok=1; break; }; \
        echo "cargo fetch 第 $i 次未完成，重试"; sleep 15; \
    done; \
    [ "$ok" = "1" ] || { echo '::error::cargo fetch 连续三次失败或超时'; exit 1; }; \
    du -sh "${CARGO_HOME:-/root/.cargo}/registry"

# 正式构建强制离线：依赖已在上层取齐，CARGO_NET_OFFLINE 让任何网络访问立刻失败，
# 而不是把整次构建挂死在 metadata 阶段。日志里也因此不会再出现索引更新。
#
# 这里不再设 QEMU_CPU=arm1176：指令集由 CARGO_BUILD_TARGET 决定，产物由 pack_wheel.py
# 的 Tag_CPU_arch 断言复核；把 QEMU 压到 ARM1176 模型只会让编译慢一个数量级，且对产物
# 没有任何增益。
RUN set -eux; \
    arch_args=""; \
    [ "${TARGETVARIANT}" != "v6" ] || arch_args="--expect-arch armv6l"; \
    if [ "${TARGETVARIANT}" = "v6" ]; then \
        export _PYTHON_HOST_PLATFORM=linux-armv6l; \
        export AUDITWHEEL_ARCH=armv6l; \
        export CARGO_BUILD_TARGET=armv6-alpine-linux-musleabihf; \
    fi; \
    CARGO_NET_OFFLINE=true python3 -m pip wheel --no-cache-dir --no-build-isolation \
        --no-deps --wheel-dir /raw "/src/cryptography-${CRYPTOGRAPHY_VERSION}"; \
    python3 /usr/local/bin/pack_wheel.py \
        --wheel-dir /raw \
        --out-dir /wheels \
        --expect-version "${CRYPTOGRAPHY_VERSION}" \
        ${arch_args} \
        --require-lib 'libssl*.so.3*' \
        --require-lib 'libcrypto*.so.3*'

# 自检装的就是刚产出的那一个 wheel：--no-index 是有意的——不给索引参与的机会，
# 确保验证的就是这个产物本身。cryptography 的打开方式不止 import 一种，这里跑一次
# RSA 往返：PyMySQL 的 caching_sha2_password 走的正是 sha2_rsa_encrypt 那条路径，
# 只 import 不足以证明 apk 之外的原生库联接正常。
RUN set -eux; \
    if [ "${TARGETVARIANT}" = "v6" ]; then export _PYTHON_HOST_PLATFORM=linux-armv6l; fi; \
    python3 -m pip install --no-cache-dir --break-system-packages \
        --no-index --find-links /wheels --no-deps "cryptography==${CRYPTOGRAPHY_VERSION}"; \
    python3 -c "from cryptography.hazmat.primitives.asymmetric import rsa, padding; from cryptography.hazmat.primitives import hashes; k=rsa.generate_private_key(public_exponent=65537, key_size=2048); m=b'qd'; c=k.public_key().encrypt(m, padding.OAEP(mgf=padding.MGF1(hashes.SHA1()), algorithm=hashes.SHA1(), label=None)); assert k.decrypt(c, padding.OAEP(mgf=padding.MGF1(hashes.SHA1()), algorithm=hashes.SHA1(), label=None)) == m; print('RSA-OAEP OK')"

########################################################################
# 产物出口
#
#   docker buildx build --target artifacts --output type=local,dest=dist-crypto .
#
# 不带索引与校验和：这一步只负责「编译出正确的 wheel」，合并、索引、许可证都在
# wheelhouse 那边一次算清，避免两份索引互相覆盖。
########################################################################
FROM scratch AS artifacts

COPY --from=crypto-build /wheels/ /wheels/
