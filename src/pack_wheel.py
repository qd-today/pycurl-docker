#!/usr/bin/env python3
"""把源码编译出的 pycurl 变成「自包含 wheel」，并为 wheelhouse 生成 PEP 503 索引。

两个入口：

* ``--wheel-dir``（Dockerfile 的 build 阶段用）：吃 ``pip wheel`` 产出的
  ``pycurl-<ver>-cpXXX-cpXXX-linux_<arch>.whl``，交给 ``auditwheel repair``。它按
  ``DT_NEEDED`` 递归闭包把非 musl 的依赖（libcurl / libssl / libcrypto / ngtcp2 /
  nghttp3 …）改名收进 ``pycurl.libs/``，把每个 ELF 的 RPATH 设成
  ``$ORIGIN/../pycurl.libs``，并把标签从 ``linux_<arch>`` 改成
  ``musllinux_1_2_<arch>``。policy 不靠 ``--plat`` 硬编码：auditwheel 从 ELF 的
  interpreter 认出 musl。
* ``--emit-index``（收尾用）：为 ``--out-dir`` 里已有的 wheel 生成 PEP 503 索引
  ``simple/``，供 uv/pip 用 ``--extra-index-url file:///wheels/simple`` 消费。链接是
  相对路径（``../../<wheel>``），所以挂到任何目录都成立。

``--require-lib`` 是可重复的模式列表，断言修复后 ``pycurl.libs/`` 里确实收进了这些库。
wheel 只「能 import」不代表自包含：库可能仍从系统路径解析，换到干净镜像里才炸。这条
断言把「哪些库必须进 wheel」写成构建期契约（两条线各自的差异也在这里体现）。

``--expect-arch`` 是 armv6 的复核层。auditwheel 经仓库补丁后能自己产出
``musllinux_1_2_armv6l``，但它区分不了 armv6 与 armv7 的 ELF（同一 EM_ARM、同一 armhf
解释器名），所以「标签对」并不等于「机器码能在 ARM1176 上跑」。这里读每个 32 位 ARM ELF 的
``Tag_CPU_arch``，要求全部低于 v7 —— 标签由工具产出，指令集由断言兜底。
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

# ARM EABI 的 Tag_CPU_arch 取值中，v7 及以后（含 v7E-M / v8）的二进制无法在 ARMv6 上执行。
# 注意 6=v6、7=v6KZ、8=v6T2、9=v6K 都是 v6 家族：Alpine armhf 的 gcc 默认产出 v6KZ，
# 所以判据必须是「不低于 v7」，不能写成「等于 v6」。
ARM_ARCH_V7 = 10
ARM_ARCH_NAMES = {
    0: "Pre-v4", 1: "v4", 2: "v4T", 3: "v5T", 4: "v5TE", 5: "v5TEJ",
    6: "v6", 7: "v6KZ", 8: "v6T2", 9: "v6K", 10: "v7", 11: "v6-M",
    12: "v6S-M", 13: "v7E-M", 14: "v8",
}


def die(message: str) -> int:
    print(f"错误: {message}", file=sys.stderr)
    return 1


def repair(raw_wheel: Path, out_dir: Path) -> Path:
    """让 auditwheel 收集依赖、改名入 <pkg>.libs/、改 RPATH、重打标签。"""
    out_dir.mkdir(parents=True, exist_ok=True)
    before = {p.resolve() for p in out_dir.glob("*.whl")}
    subprocess.run(
        [
            sys.executable, "-m", "auditwheel", "repair",
            "--wheel-dir", str(out_dir),
            str(raw_wheel),
        ],
        check=True,
    )
    produced = sorted({p.resolve() for p in out_dir.glob("*.whl")} - before)
    if len(produced) != 1:
        raise SystemExit(f"错误: 期望 {out_dir} 里新增恰好 1 个 wheel, 实际 {produced}")
    return produced[0]


def bundled_libs(wheel: Path) -> list[tuple[str, int]]:
    with zipfile.ZipFile(wheel) as zf:
        return [
            (Path(info.filename).name, info.file_size)
            for info in zf.infolist()
            if ".libs/" in info.filename and ".so" in info.filename
        ]


def assert_self_contained(wheel: Path, patterns: list[str]) -> None:
    names = [name for name, _ in bundled_libs(wheel)]
    missing = [p for p in patterns if not any(fnmatch.fnmatch(n, p) for n in names)]
    if missing:
        raise SystemExit(
            f"错误: {wheel.name} 的 .libs/ 里缺少 {missing}（现有: {names}）—— "
            "依赖没被收进 wheel，换到干净镜像里会因找不到库而无法 import"
        )


def report(wheel: Path) -> None:
    print(f"\n产物: {wheel.name}")
    print(f"大小: {wheel.stat().st_size / 1024 / 1024:.1f} MiB")
    libs = sorted(bundled_libs(wheel), key=lambda e: -e[1])
    dist = wheel.name.split("-")[0]
    print(f"{dist}.libs/ 库数量: {len(libs)}")
    for name, size in libs:
        print(f"  {name:48s} {size / 1024 / 1024:8.2f} MiB")


def _uleb(data: bytes, i: int) -> tuple[int, int]:
    value = shift = 0
    while True:
        byte = data[i]
        i += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, i
        shift += 7


def arm_cpu_arch(data: bytes) -> int | None:
    """返回 32 位 ARM ELF 的 ``Tag_CPU_arch``；非 ARM32 ELF（如 aarch64）返回 ``None``。"""
    if data[:4] != b"\x7fELF" or data[4] != 1 or data[5] != 1:
        return None
    if struct.unpack_from("<H", data, 0x12)[0] != 40:  # EM_ARM
        return None
    shoff = struct.unpack_from("<I", data, 0x20)[0]
    shentsize = struct.unpack_from("<H", data, 0x2E)[0]
    shnum = struct.unpack_from("<H", data, 0x30)[0]
    shstrndx = struct.unpack_from("<H", data, 0x32)[0]
    if not shoff or not shentsize or not shnum or shstrndx >= shnum:
        return None
    sections = [struct.unpack_from("<IIIIII", data, shoff + n * shentsize) for n in range(shnum)]
    strtab = sections[shstrndx][4]
    raw = None
    for name_off, _, _, _, off, size in sections:
        end = data.index(b"\0", strtab + name_off)
        if data[strtab + name_off:end] == b".ARM.attributes":
            raw = data[off:off + size]
            break
    if raw is None:
        return None

    # 段布局：1 字节版本 'A'，随后若干个 (长度, 厂商名 NUL, 子段...)。
    # 子段内部先是一个作用域 tag（1 = Tag_File），再是长度，然后才是属性对。
    pos = 1
    while pos + 4 <= len(raw):
        sub_len = struct.unpack_from("<I", raw, pos)[0]
        if sub_len < 5:
            break
        sub = raw[pos + 4:pos + sub_len]
        vendor_end = sub.index(b"\0")
        if sub[:vendor_end] == b"aeabi":
            q = vendor_end + 1
            while q + 5 <= len(sub):
                _, q = _uleb(sub, q)  # 作用域 tag
                length = struct.unpack_from("<I", sub, q)[0]
                if length < 5:
                    break
                s, end = q + 4, min(q + length, len(sub))
                while s < end:
                    tag, s = _uleb(sub, s)
                    if tag in {4, 5, 32, 65, 67}:  # 值是 NUL 结尾字符串
                        s = sub.index(b"\0", s) + 1
                        continue
                    value, s = _uleb(sub, s)
                    if tag == 6:  # Tag_CPU_arch
                        return value
                q += length
        pos += sub_len
    return None


def assert_instruction_set(wheel: Path, arch: str) -> int:
    """断言 wheel 里的原生对象都跑得动在 ``arch`` 上；返回检查过的文件数。"""
    if arch != "armv6l":
        # 目前只有 armv6 需要这一步：它的上限不是「等于某值」，而是「低于 v7」。
        return 0
    checked = 0
    with zipfile.ZipFile(wheel) as zf:
        for info in zf.infolist():
            if ".so" not in Path(info.filename).name:
                continue
            arch = arm_cpu_arch(zf.read(info))
            if arch is None:
                continue  # 非 ARM32（纯 Python、aarch64 等），与本次断言无关
            checked += 1
            if arch >= ARM_ARCH_V7:
                raise SystemExit(
                    f"错误: {info.filename} 的 Tag_CPU_arch = {ARM_ARCH_NAMES.get(arch, arch)}，"
                    f"高于 {arch} 能执行的指令集"
                )
    if not checked:
        raise SystemExit(f"错误: {wheel.name} 里没有可检查的 32 位 ARM ELF，无法确认 {arch}")
    return checked


def assert_platform(wheel: Path, arch: str) -> None:
    """断言 wheel 的平台标签就是 ``arch`` 结尾，并复核其中的原生对象真能跑在该架构上。

    标签由 auditwheel 产出，这里只做复核：auditwheel 区分不了 armv6 与 armv7 的 ELF
    （同一个 EM_ARM、同一个 armhf 解释器名），能证明「真的是 v6」的只有 build attributes。
    """
    filename = wheel.name[: -len(".whl")]
    try:
        _, plat = filename.rsplit("-", 1)
    except ValueError:
        raise SystemExit(f"错误: 无法解析 wheel 文件名 {wheel.name}")
    if not plat.endswith(f"_{arch}"):
        raise SystemExit(
            f"错误: {wheel.name} 的平台标签不是 _{arch} —— 构建环境的 uname 没被定成目标架构？"
        )
    checked = assert_instruction_set(wheel, arch)
    print(f"平台标签与指令集: {plat} / {checked} 个 ARM32 对象不高于 {arch}")


def from_wheel_dir(
    src_dir: Path,
    out_dir: Path,
    expect_version: str,
    patterns: list[str],
    expect_arch: str = "",
) -> int:
    wheels = sorted(src_dir.glob("*.whl"))
    if len(wheels) != 1:
        return die(f"期望 {src_dir} 里恰好 1 个 wheel, 实际 {len(wheels)}: {wheels}")

    raw = wheels[0]
    # 中间产物必须落在 out_dir 之外：CI 用 --output type=local 把整个目录取走，
    # 原始 wheel（linux_<arch> 标签）混进去会让下游的 *.whl 装错文件
    staging = Path(tempfile.mkdtemp(prefix="pycurlraw-"))
    try:
        shutil.copy2(raw, staging / raw.name)
        wheel = repair(staging / raw.name, out_dir)
    finally:
        shutil.rmtree(staging, ignore_errors=True)

    if "musllinux" not in wheel.name:
        return die(f"{wheel.name} 的标签不是 musllinux —— auditwheel 没认出 musl 环境？")
    if expect_version and f"-{expect_version}-" not in wheel.name:
        return die(f"{wheel.name} 的版本不是 {expect_version}")

    assert_self_contained(wheel, patterns)
    if expect_arch:
        assert_platform(wheel, expect_arch)
    report(wheel)
    return 0


def emit_index(root: Path) -> int:
    """为 root 下的 wheel 生成 PEP 503 索引，写入 root/simple/。

    链接用相对路径 ``../../<wheel>#sha256=...``，所以索引与 wheel 的相对位置固定
    （simple/<name> -> 上两级），但整个目录可以被挂载到任意路径。
    重复执行会重建 simple/，不会残留上一次的项目目录。
    """
    wheels = sorted(root.glob("*.whl"))
    if not wheels:
        return die(f"{root} 下没有 .whl，无法生成索引")

    simple = root / "simple"
    if simple.exists():
        shutil.rmtree(simple)

    projects: dict[str, list[Path]] = {}
    for wheel in wheels:
        # wheel 文件名首段是 distribution（PEP 427 要求其中的 - 已经换成 _）
        projects.setdefault(wheel.name.split("-")[0].lower(), []).append(wheel)

    for name, files in sorted(projects.items()):
        page = simple / name
        page.mkdir(parents=True)
        links = "\n".join(
            f'    <a href="../../{w.name}#sha256={hashlib.sha256(w.read_bytes()).hexdigest()}">{w.name}</a><br/>'
            for w in files
        )
        (page / "index.html").write_text(
            f'<!DOCTYPE html>\n<html>\n  <head><meta charset="utf-8"/><title>{name}</title></head>\n'
            f"  <body>\n{links}\n  </body>\n</html>\n",
            encoding="utf-8",
        )

    links = "\n".join(f'    <a href="{n}/">{n}</a><br/>' for n in sorted(projects))
    (simple / "index.html").write_text(
        "<!DOCTYPE html>\n<html>\n  <head><meta charset=\"utf-8\"/><title>Simple index</title></head>\n"
        f"  <body>\n{links}\n  </body>\n</html>\n",
        encoding="utf-8",
    )

    print(f"索引: {simple}（{len(projects)} 个项目 / {len(wheels)} 个 wheel）", flush=True)
    for name, files in sorted(projects.items()):
        print(f"  {name}: {len(files)}", flush=True)
    return 0


def run_compliance(out_dir: Path, deny: list[str], allow_unknown: bool = False) -> None:
    """收尾的合规层：deny 断言 + NOTICE / SOURCE-OFFER / SBOM / 许可证全文。

    单独抽成函数是为了让「拦截」和「文书」都发生在 --emit-index 之前——两者都在
    wheelhouse 目录上工作，但语义不同：前者是构建门禁，后者是分发时要随附的材料。
    """
    import compliance

    compliance.run(out_dir, deny=deny or None, allow_unknown=allow_unknown)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--wheel-dir", help="含 pip wheel 产物（linux_<arch>）的目录")
    ap.add_argument(
        "--emit-index",
        action="store_true",
        help="只为 --out-dir 里已有的 wheel 生成 PEP 503 索引（simple/），不打包",
    )
    ap.add_argument(
        "--compliance",
        action="store_true",
        help="配合 --emit-index：做 deny 断言并生成 NOTICE / SOURCE-OFFER / SBOM / 许可证全文",
    )
    ap.add_argument(
        "--deny-lib",
        action="append",
        default=[],
        metavar="GLOB",
        help="禁止随包分发的库（可重复）；默认用 compliance.DEFAULT_DENY",
    )
    ap.add_argument(
        "--allow-unknown",
        action="store_true",
        help="允许许可证无法识别的随包库（默认拦下，合规门禁里 unknown 等于未评估）",
    )
    ap.add_argument("--out-dir", required=True, help="wheel 输出目录；--emit-index 时为索引所在目录")
    ap.add_argument(
        "--require-lib",
        action="append",
        default=[],
        metavar="GLOB",
        help="断言 pycurl.libs/ 里存在匹配该模式的库（可重复）",
    )
    ap.add_argument(
        "--expect-version",
        default="",
        help="断言产出的版本，防止 PYCURL_VERSION 与 wheel 名不一致",
    )
    ap.add_argument(
        "--expect-arch",
        default="",
        metavar="ARCH",
        help="断言产物的平台标签以该架构结尾（如 armv6l），并复核包内 ARM32 ELF 的指令集；"
             "armv6 构建靠它兜住「标签对但机器码是 v7」",
    )
    args = ap.parse_args()

    if bool(args.wheel_dir) == bool(args.emit_index):
        return die("--wheel-dir / --emit-index 必须且只能给一个")

    out_dir = Path(args.out_dir).resolve()
    if args.emit_index:
        if args.compliance:
            run_compliance(out_dir, args.deny_lib, args.allow_unknown)
        return emit_index(out_dir)
    return from_wheel_dir(
        Path(args.wheel_dir).resolve(), out_dir, args.expect_version, args.require_lib, args.expect_arch
    )


if __name__ == "__main__":
    sys.exit(main())
