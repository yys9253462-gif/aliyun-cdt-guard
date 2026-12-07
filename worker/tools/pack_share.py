#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成不包含本机部署状态与作者私有发布工具的可分享 ZIP。

用法：python tools/pack_share.py 输出.zip
安全保障：
  1. 绝不打包 tools/ 目录（防止把私有博客发布脚本、文章草稿及站点元数据发给陌生人）；
  2. 复用 pack_release.py 的脱敏规则、source 库依赖校验、敏感信息泄漏扫描与行尾/编码硬检；
  3. ZIP 中所有 .sh 脚本显式写入 POSIX 0o100755 可执行位，.sha256 校验文件固定 LF 行尾。
"""
import hashlib
import io
from pathlib import Path
import sys
import zipfile

# 引入同目录下的 pack_release 模块以复用唯一权威脱敏与自检规则
TOOLS_DIR = Path(__file__).resolve().parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import pack_release  # noqa: E402

ROOT = TOOLS_DIR.parent
FILES = list(pack_release.INCLUDE_FILES)
# 只打公开运行与测试目录，严禁包含开发/发布专用的 tools 目录
PUBLIC_DIRS = list(pack_release.INCLUDE_DIRS)


def build(destination):
    # 1. 依赖完整性自检：所有被 source 的本地库必须都在打包清单中
    lib_problems, _ = pack_release.check_sourced_libs(FILES)
    if lib_problems:
        raise SystemExit(
            "[错误] 以下库文件被脚本引用但不在打包清单中：" + ", ".join(lib_problems)
        )

    files = [ROOT / name for name in FILES]
    for directory in PUBLIC_DIRS:
        files += [
            p for p in (ROOT / directory).rglob("*")
            if p.is_file() and "__pycache__" not in p.parts and p.suffix != ".pyc"
        ]

    entries = {}
    leaks = []
    format_issues = []
    for path in sorted(files):
        rel = path.relative_to(ROOT).as_posix()
        raw = path.read_bytes()
        if path.suffix in (".bat", ".cmd"):
            raw = raw.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
        else:
            raw, _hits = pack_release.scrub_bytes(rel, raw)
        leaks.extend(pack_release.scan_leaks(rel, raw))
        format_issues.extend(pack_release.check_line_endings_and_encoding(rel, raw))
        entries["cdt-guard-worker/" + rel] = raw

    # 部署指南里引用的 RAM 最小权限策略在仓库根目录 docs/ 下，一并放进包里
    for repo_rel, pkg_rel in pack_release.EXTRA_REPO_FILES:
        policy = ROOT.parent / repo_rel
        if policy.is_file():
            raw = policy.read_bytes()
            leaks.extend(pack_release.scan_leaks(pkg_rel, raw))
            entries["cdt-guard-worker/" + pkg_rel] = raw

    if leaks:
        msg = "\n".join("   - " + x for x in sorted(set(leaks)))
        raise SystemExit("[严重] 分享包检测到敏感信息残留，已拒绝生成：\n" + msg)
    if format_issues:
        msg = "\n".join("   - " + x for x in sorted(set(format_issues)))
        raise SystemExit("[严重] 分享包存在行尾或编码不合规文件，已拒绝生成：\n" + msg)

    # 先写入内存缓冲并逐条目校验，全部通过后再落盘
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name, raw in entries.items():
            info = zipfile.ZipInfo(name)
            info.create_system = 3
            info.external_attr = (0o100755 if name.endswith(".sh") else 0o100644) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, raw)

    zip_bytes = buf.getvalue()
    with zipfile.ZipFile(io.BytesIO(zip_bytes)) as z:
        assert z.testzip() is None
        assert set(z.namelist()) == set(entries)
        for name, raw in entries.items():
            assert z.read(name) == raw
            if name.endswith(".sh"):
                mode = (z.getinfo(name).external_attr >> 16) & 0o777
                assert (mode & 0o111) != 0, f"缺少可执行位：{name}"

    destination = Path(destination).resolve()
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_bytes(zip_bytes)

    sha = hashlib.sha256(zip_bytes).hexdigest()
    # 校验文件必须使用纯 LF，避免在 Linux 上执行 sha256sum -c 时因行尾 \r 报找不到文件
    sha_path = destination.with_suffix(destination.suffix + ".sha256")
    sha_path.write_bytes((sha + "  " + destination.name + "\n").encode("utf-8"))
    print(f"分享包校验通过：共 {len(entries)} 个文件，SHA256 {sha}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("用法：python tools/pack_share.py 输出.zip")
    build(sys.argv[1])
