# syntax=docker/dockerfile:1.7
#
# wheelhouse：把各组件编出的 wheel 合并成一份可挂载的产物树
#
# 这个文件只做四件事：合并、生成 PEP 503 索引、算 SHA256SUMS、产出许可证与 SBOM。
# 不编译任何东西，也不认识 pycurl 与 cryptography 的构建细节。
#
# 之所以单独成文件：pycurl 与 cryptography 各自编自己的 wheel，谁都不该知道对方存在。
# 合并放在这里，pycurl 的 Dockerfile 就能保持与「没有 cryptography 这条线」时完全一致。
#
# 两个输入都是命名构建上下文：
#   --build-context pycurlwheels=<dist>        pycurl 的 artifacts 产物
#   --build-context cryptowheels=<dist-crypto> cryptography 的 artifacts 产物
#
# 出口：
#   wheelhouse —— FROM scratch，只有 /wheels，供上层 COPY --from / bind mount
ARG ALPINE_VERSION=3.24
# loong64 没有官方 alpine 镜像，构建时传 --build-arg BASE_IMAGE=ghcr.io/loong64/alpine:3.24
ARG BASE_IMAGE=alpine:${ALPINE_VERSION}
# 只用于往 component-versions 里写一行；版本号真源头在 dockerfiles/cryptography
ARG CRYPTOGRAPHY_VERSION=51.0.1

########################################################################
# 两个输入的空占位 stage
#
# 真实内容由 --build-context 覆盖。留占位不是为了能构建，而是为了报错可读：没有它，
# BuildKit 会把 pycurlwheels / cryptowheels 当镜像名去 registry 拉，报 "pull access
# denied"，与真实原因（少传上下文）无关；有它时会在 COPY 处报 "/wheels: not found"。
########################################################################
FROM scratch AS pycurlwheels
FROM scratch AS cryptowheels

########################################################################
# 合并与收尾
#
# 需要 python 才能跑 pack_wheel.py，所以先用基座镜像组装，最后再 COPY 到 scratch：
# wheelhouse 镜像本身不该带解释器（它是被挂载的产物，不是运行环境）。
########################################################################
FROM ${BASE_IMAGE} AS assemble

ARG CRYPTOGRAPHY_VERSION=51.0.1

# 只装解释器：pack_wheel.py 在这里只做索引与合规，不再碰 auditwheel / patchelf
RUN apk add --no-cache python3

COPY src/pack_wheel.py src/compliance.py /usr/local/bin/
COPY src/licenses /usr/local/share/qdpack/licenses
COPY system-packages.txt /wheels/system-packages.txt

# 两个来源的 wheel 落到同一个目录。先 pycurl 后 cryptography，顺序不影响索引——
# 索引由下一条 RUN 统一重算，不会沿用各自的旧索引。
COPY --from=pycurlwheels /wheels/ /wheels/
COPY --from=cryptowheels /wheels/ /wheels/

# component-versions 由 pycurl 侧写入 curl / ngtcp2 / nghttp3，这里只追加 cryptography：
# 谁编的谁负责写自己的版本，合并层不替任何一方猜。
RUN set -eux; \
    printf 'cryptography=%s\n' "${CRYPTOGRAPHY_VERSION}" >> /wheels/component-versions; \
    sort -o /wheels/component-versions /wheels/component-versions; \
    cat /wheels/component-versions

# 索引与校验和必须在合并之后重算：两侧各自的索引只覆盖自己的 wheel，直接沿用会让
# 上层拿到一份缺包的索引（并且 sha256 也少一行）。
RUN set -eux; \
    python3 /usr/local/bin/pack_wheel.py --emit-index --compliance --out-dir /wheels; \
    cd /wheels; \
    sha256sum ./*.whl > SHA256SUMS; \
    ls -l; \
    cat SHA256SUMS

FROM scratch AS wheelhouse

COPY --from=assemble /wheels /wheels
