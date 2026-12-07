#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
打包发布：把 cdt-guard-worker 打成 tar.gz 交付包。

为什么不用 `tar czf`：
  Windows 上 Git Bash 的 tar 会丢可执行位 —— 解压到 Linux 后
  .sh 脚本没有 x 权限，直接跑会 Permission denied。
  这里用 Python 的 tarfile 手工构造条目，手动设置 mode，
  保证跨平台解压后权限是对的。

只做一件事：校验依赖与行尾 + 脱敏打包 + 泄漏/权限二次复检 + 算 SHA256。
用法：
  python tools/pack_release.py               # 输出到默认 交付物/ 目录
  python tools/pack_release.py 输出路径.tar.gz # 输出到指定路径
"""
import hashlib
import io
import os
import re
import sys
import tarfile

PROJ = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(os.path.dirname(PROJ), "交付物")
NAME = "cdt-guard-worker-20261011.tar.gz"
TOP = "cdt-guard-worker"

# 打进包里的内容（相对 worker 目录）。目录会递归。
INCLUDE_FILES = [
    "README.md",
    "分享版说明.md",
    "部署指南.md",
    "menu.sh",
    "安装.ps1",
    "启动.bat",
    "诊断监控配置.bat",
    "deploy.sh",
    "configure.sh",
    "diagnose-config.sh",
    "lib-ui.sh",
    "lib-kv.sh",
    "lib-preflight.sh",
    "wrangler.toml",
    "package.json",
    "package-lock.json",
    ".gitignore",
]
INCLUDE_DIRS = ["src", "tests"]

# 需要随交付包附带的仓库根级文档（相对仓库根目录 -> 包内相对路径）
EXTRA_REPO_FILES = [
    ("docs/ram-policy-ecs-minimal.json", "docs/ram-policy-ecs-minimal.json"),
]

# 哪些文件必须具备可执行权限位（0o755）
EXEC_FILES = {
    "menu.sh",
    "deploy.sh",
    "configure.sh",
    "diagnose-config.sh",
    "lib-ui.sh",
    "lib-kv.sh",
    "lib-preflight.sh",
    "tests/run-all.sh",
    "tests/test-scripts.sh",
    "tests/test-login.sh",
    "tests/test-deploy-guard.sh",
}

# ---------------------------------------------------------------------------
# 发布前脱敏：把「只有作者本机才该有的东西」替换成占位符
# ---------------------------------------------------------------------------
# 每条规则：(正则, 替换文本, 说明)
SCRUB_RULES = [
    # KV 命名空间 id 一律抹空 —— 一键脚本会自己创建并填好
    (r'^([ \t]*id[ \t]*=[ \t]*)"[^"]*"', r'\1""', "KV 命名空间 id"),
    # 作者的 Worker 网址 / 账号子域（子域里可能带点，字符类要含 .）
    (r'https://[A-Za-z0-9_.-]+\.workers\.dev', "https://<你的-worker>.workers.dev", "Worker 网址"),
]

# 这些模式一旦在包里出现，说明脱敏没生效，直接报错终止
LEAK_PATTERNS = [
    (r'\b[0-9a-f]{32}\b', "疑似 KV 命名空间 id（32 位十六进制）"),
    (r'https://[A-Za-z0-9_.-]+\.workers\.dev', "真实 Worker 网址"),
    (r'\bLTAI[0-9A-Za-z]{12,}\b', "疑似阿里云 AccessKey ID"),
    (r'\b[0-9]{8,12}:AA[A-Za-z0-9_-]{25,}\b', "疑似 Telegram 机器人令牌"),
    # 阿里云实例 ID：形如 i- 开头 + 至少 12 位小写字母数字（避开测试短串，拦截真实随机 ID）
    (r'\bi-[0-9a-z]{12,}\b', "疑似阿里云实例 ID（i- 开头）"),
]

# 允许出现的例外：说明文档 / 测试夹具里一眼就是假的占位符（不区分大小写）
LEAK_ALLOW_WORDS = [
    "fake", "example", "test", "your", "own", "dummy", "sample",
    "placeholder", "xxxx", "0000", "9999", "1234", "another",
    "account", "newacct", "brandnew", "deleted", "secret",
]
LEAK_ALLOW = [
    "https://<你的-worker>.workers.dev",
    "https://x.workers.dev",
    "https://demo.workers.dev",
    "https://cdt-guard.actual-not-email.workers.dev",
    "https://cdt-guard.xxx.workers.dev",
]

# 测试夹具里刻意造的假实例 ID（纯重复数字 / 顺子 / 循环），显式放行
LEAK_ALLOW_IDS = [
    "i-1111111111aaaaaaaa",
    "i-2222222222bbbbbbbb",
    "i-aaa1111111111111",
    "i-bbb2222222222222",
    "i-abcdefghijklmnop",
    "i-new1111111111111",
    "i-new2222222222222",
    "i-existing00000000001",
    "i-x1111111111111",
    "i-xxxxxxxxxxxxxxxx",
    "i-xyzxyzxyzxyzxyz",
    "i-1234567890abcdef",
]


def _looks_fake(hit):
    low = hit.lower()
    return any(w in low for w in LEAK_ALLOW_WORDS)


# 哪些文件做文本脱敏与泄漏扫描
SCRUB_EXT = (".toml", ".md", ".sh", ".mjs", ".js", ".py", ".ps1", ".json")

# 这些扩展名的文件必须保持 CRLF 换行且不经脱敏改写为 LF
CRLF_EXT = (".bat", ".cmd")

# 这些扩展名的文件必须严格为 LF（CR == 0）
LF_STRICT_EXT = (".sh", ".py")


def scrub_bytes(rel, data):
    """对文本文件做脱敏，返回 (新内容, 命中说明列表)。"""
    if rel.endswith(CRLF_EXT):
        return data, []
    if not rel.endswith(SCRUB_EXT):
        return data, []
    # 绝不改写 tests/ 下的自动化测试源码，防止把离线模拟 URL 改坏导致交付包内测试失败；
    # tests/ 若真的混入真实凭据或真实域名，由 scan_leaks 负责硬拦截报错。
    if rel.startswith("tests/"):
        return data, []
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return data, []
    hits = []
    out_lines = []
    for i, line in enumerate(text.split("\n")):
        # wrangler.toml 中如果存在作者本机的 account_id，直接移除整行（兼容行尾 \r）
        if rel == "wrangler.toml" and re.match(r'^[ \t]*account_id[ \t]*=', line):
            hits.append(f"{rel}:{i + 1} 抹掉 account_id")
            continue
        for pat, rep, desc in SCRUB_RULES:
            # 仅对非测试的 wrangler.toml 抹 id，对非白名单的真实 workers.dev 抹网址
            if desc == "KV 命名空间 id" and rel != "wrangler.toml":
                continue
            if desc == "Worker 网址":
                def _sub_url(m):
                    u = m.group(0)
                    if u in LEAK_ALLOW or _looks_fake(u):
                        return u
                    return rep
                new = re.sub(pat, _sub_url, line)
            else:
                new = re.sub(pat, rep, line)
            if new != line:
                hits.append(f"{rel}:{i + 1} 抹掉 {desc}")
                line = new
        out_lines.append(line)
    return "\n".join(out_lines).encode("utf-8"), hits


def scan_leaks(rel, data):
    """扫描是否残留敏感信息。"""
    if not (rel.endswith(SCRUB_EXT) or rel.endswith(CRLF_EXT)):
        return []
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return []
    found = []
    for pat, desc in LEAK_PATTERNS:
        for m in re.finditer(pat, text):
            hit = m.group(0)
            if any(a in hit or hit in a for a in LEAK_ALLOW):
                continue
            if hit in LEAK_ALLOW_IDS:
                continue
            if _looks_fake(hit):
                continue
            line_no = text[:m.start()].count("\n") + 1
            found.append(f"{rel}:{line_no} 残留 {desc}：{hit}")
    return found


def check_line_endings_and_encoding(rel, data):
    """校验跨平台脚本的行尾与编码纪律，返回违规说明列表。"""
    issues = []
    if rel.endswith(LF_STRICT_EXT):
        if b"\r" in data:
            issues.append(f"{rel} 含 CR 回车字节（.sh/.py 必须为纯 LF）")
        if data.startswith(b"\xef\xbb\xbf"):
            issues.append(f"{rel} 含 UTF-8 BOM（.sh/.py 必须无 BOM）")
    elif rel.endswith(CRLF_EXT):
        # 检查是否存在裸 LF（未以 \r\n 结尾）
        if b"\n" in data.replace(b"\r\n", b""):
            issues.append(f"{rel} 含裸 LF 换行（.bat/.cmd 必须严格 CRLF）")
        if any(b > 127 for b in data):
            issues.append(f"{rel} 含非 ASCII 字节（纯 ASCII 批处理垫片严禁含非 ASCII）")
    return issues


def add_file(tf, full, arcname, exec_names, scrub_log):
    # arcname 形如 "cdt-guard-worker/menu.sh"，比较时要去掉顶层目录前缀
    rel = arcname.split("/", 1)[1] if "/" in arcname else arcname
    mode = 0o755 if (rel in exec_names or full.endswith(".sh")) else 0o644
    with open(full, "rb") as fh:
        raw = fh.read()
    data, hits = scrub_bytes(rel, raw)
    scrub_log.extend(hits)
    ti = tarfile.TarInfo(arcname)
    ti.size = len(data)
    ti.mode = mode
    ti.mtime = int(os.path.getmtime(full))
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = "root"
    tf.addfile(ti, io.BytesIO(data))
    return data


def _add_dir_entry(tf, arcdir):
    di = tarfile.TarInfo(arcdir.rstrip("/") + "/")
    di.type = tarfile.DIRTYPE
    di.mode = 0o755
    di.mtime = 0
    di.uid = di.gid = 0
    di.uname = di.gname = "root"
    tf.addfile(di)


def check_sourced_libs(include_files=None):
    """扫描所有 .sh 里 `source`/`.` 引入的本地库，确认它们都在打包清单里。"""
    problems = []
    local_libs = set()
    # 兼容 `. ./lib-kv.sh`、`source ./lib-kv.sh` 及 `. "$(dirname ...)/lib-kv.sh"`
    pat = re.compile(r'^\s*(?:\.|source)\s+["\']?(?:\./|\$\([^)]+\)/)([A-Za-z0-9._-]+\.sh)["\']?')
    for root, dirs, files in os.walk(PROJ):
        dirs[:] = [x for x in dirs
                   if x not in ("node_modules", ".wrangler", "__pycache__", ".git")]
        for fn in files:
            if not fn.endswith(".sh"):
                continue
            full = os.path.join(root, fn)
            try:
                with open(full, encoding="utf-8", errors="replace") as fh:
                    for line in fh:
                        m = pat.match(line)
                        if m:
                            local_libs.add(m.group(1))
            except OSError:
                continue

    includes = set(INCLUDE_FILES if include_files is None else include_files)
    for lib in sorted(local_libs):
        if lib not in includes:
            problems.append(lib)
    return problems, sorted(local_libs)


def main():
    if len(sys.argv) > 2:
        print("用法：python tools/pack_release.py [输出文件路径.tar.gz]")
        return 2
    if len(sys.argv) == 2:
        out = os.path.abspath(sys.argv[1])
        os.makedirs(os.path.dirname(out), exist_ok=True)
    else:
        os.makedirs(OUT_DIR, exist_ok=True)
        out = os.path.join(OUT_DIR, NAME)

    # ---- 打包前的硬自检 1：被 source 的库必须都在清单里 ----
    lib_problems, _lib_all = check_sourced_libs()
    if lib_problems:
        print("[错误] 以下库文件被脚本 source，但不在 INCLUDE_FILES 里，打进去会漏：")
        for p in lib_problems:
            print("   -", p)
        print("   请把它们补进 INCLUDE_FILES（和 EXEC_FILES）后重试。")
        return 2

    missing = []
    scrub_log = []
    created_dirs = set()
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT) as tf:
        _add_dir_entry(tf, TOP)
        created_dirs.add(TOP)

        for rel in INCLUDE_FILES:
            full = os.path.join(PROJ, rel)
            if not os.path.exists(full):
                missing.append(rel)
                continue
            add_file(tf, full, TOP + "/" + rel, EXEC_FILES, scrub_log)

        for repo_rel, pkg_rel in EXTRA_REPO_FILES:
            full = os.path.join(os.path.dirname(PROJ), repo_rel)
            if not os.path.isfile(full):
                missing.append(repo_rel)
                continue
            parent_dir = TOP + "/" + os.path.dirname(pkg_rel)
            if parent_dir not in created_dirs:
                _add_dir_entry(tf, parent_dir)
                created_dirs.add(parent_dir)
            add_file(tf, full, TOP + "/" + pkg_rel, EXEC_FILES, scrub_log)

        for sub in INCLUDE_DIRS:
            base = os.path.join(PROJ, sub)
            if not os.path.isdir(base):
                missing.append(sub)
                continue
            sub_arc = TOP + "/" + sub
            if sub_arc not in created_dirs:
                _add_dir_entry(tf, sub_arc)
                created_dirs.add(sub_arc)
            for root, dirs, files in os.walk(base):
                dirs[:] = sorted(x for x in dirs if x != "__pycache__")
                for dname in dirs:
                    d_rel = os.path.relpath(os.path.join(root, dname), PROJ).replace(os.sep, "/")
                    d_arc = TOP + "/" + d_rel
                    if d_arc not in created_dirs:
                        _add_dir_entry(tf, d_arc)
                        created_dirs.add(d_arc)
                for fn in sorted(files):
                    if fn.endswith(".pyc"):
                        continue
                    full = os.path.join(root, fn)
                    rel = os.path.relpath(full, PROJ).replace(os.sep, "/")
                    add_file(tf, full, TOP + "/" + rel, EXEC_FILES, scrub_log)

    data = buf.getvalue()
    sha = hashlib.sha256(data).hexdigest()

    # ---- 二次自检：把整包解出来，复查脱敏、行尾、编码与可执行权限位 ----
    leaks = []
    format_issues = []
    entry_count = 0
    with tarfile.open(fileobj=io.BytesIO(data)) as tf:
        members = tf.getmembers()
        entry_count = len(members)
        for ti in members:
            if not ti.isfile():
                continue
            rel = ti.name.split("/", 1)[1] if "/" in ti.name else ti.name
            raw = tf.extractfile(ti).read()
            leaks.extend(scan_leaks(rel, raw))
            format_issues.extend(check_line_endings_and_encoding(rel, raw))
            if rel.endswith(".sh") and (ti.mode & 0o111) == 0:
                format_issues.append(f"{rel} 缺少可执行权限位（实际 mode={oct(ti.mode)}）")

    if missing:
        print("[警告] 以下内容不存在，没打进包：")
        for m in missing:
            print("   -", m)

    if scrub_log:
        print("[脱敏] 打包时抹掉了以下作者信息：")
        for h in sorted(set(scrub_log)):
            print("   -", h)

    print("打包校验结果")
    print("  文件：", out)
    print("  大小：", len(data), "字节")
    print("  校验：", sha)
    print("  条目数：", entry_count)

    if leaks:
        print("")
        print("[严重] 包里仍残留敏感信息，已终止（不写出文件）：")
        for x in sorted(set(leaks)):
            print("   -", x)
        print("  请修掉源头后重新打包。交付包没有更新。")
        return 2

    if format_issues:
        print("")
        print("[严重] 包内脚本行尾、编码或权限位不合规，已终止（不写出文件）：")
        for x in sorted(set(format_issues)):
            print("   -", x)
        return 2

    with open(out, "wb") as fh:
        fh.write(data)

    print("  泄漏与规范自检：通过（未发现敏感信息，行尾与可执行位均合规）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
