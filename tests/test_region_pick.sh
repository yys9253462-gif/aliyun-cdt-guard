#!/usr/bin/env bash
# 测试地域自动选择的解析逻辑与根目录脚本安全约束（不依赖真实阿里云）
# 做法：把 install.sh 里的 auto_pick_instance 抽出，喂给它预制的 JSON 输出
# 说明：抽函数用「花括号配平」而非正则，避免被函数体内的缩进 } 截断

set -u
cd "$(dirname "$0")/.." || exit 1

PY="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
if [ -z "$PY" ]; then
    echo "[失败] 未找到可用的 python3 或 python 解释器。" >&2
    exit 1
fi

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/fakepy"

# ------------------------------------------------ 构建假的运行环境

# 假 python：忽略参数，回放 3 台实例（含菲律宾）
cat > "$WORK/bin/replay" << 'PYBIN'
#!/usr/bin/env bash
cat << 'JSON'
{"region":"ap-southeast-6","region_name":"菲律宾(马尼拉) ap-southeast-6","instance_id":"i-ph123456","name":"马尼拉节点","status":"Running"}
{"region":"cn-hongkong","region_name":"中国香港 cn-hongkong","instance_id":"i-hk7890","name":"","status":"Stopped"}
{"region":"ap-southeast-1","region_name":"新加坡 ap-southeast-1","instance_id":"i-sg5555","name":"新加坡机","status":"Running"}
JSON
PYBIN
chmod +x "$WORK/bin/replay"

# 假的 python3：探测调用放行，其余转发给回放器
cat > "$WORK/fakepy/python3" << PYBIN
#!/usr/bin/env bash
if [ "\$1" = "-c" ]; then exit 0; fi
exec "$WORK/bin/replay" "\$@"
PYBIN
chmod +x "$WORK/fakepy/python3"

printf 'placeholder' > "$WORK/list_instances.py"

# ------------------------------------------------ 抽取被测函数（花括号配平）

if ! "$PY" - "$WORK" << 'EXTRACT'
import sys
work = sys.argv[1]
src = open('install.sh', encoding='utf-8').read()


def grab(name):
    """从源码里抓取一个 shell 函数，用花括号配平确定结束位置。"""
    start = src.find('\n%s() {' % name)
    if start < 0:
        raise SystemExit('找不到函数：%s' % name)
    i = src.find('{', start)
    depth = 0
    for j in range(i, len(src)):
        c = src[j]
        if c == '{':
            depth += 1
        elif c == '}':
            depth -= 1
            if depth == 0:
                return src[start + 1:j + 1]
    raise SystemExit('函数未闭合：%s' % name)


names = ['ask', 'find_working_python', 'auto_pick_instance']
body = '\n'.join(grab(n) for n in names)
header = (
    'set -u\n'
    'WORK_DIR="%s"\n'
    'VENV_DIR="${WORK_DIR}/venv"\n'
    "CYAN=''; GREEN=''; YELLOW=''; NC=''\n"
    'info(){ echo "[完成] $1"; }\n'
    'warn(){ echo "[注意] $1"; }\n'
) % work
with open(work + '/funcs.sh', 'w', encoding='utf-8', newline='\n') as fp:
    fp.write(header + body + '\n')
print('已抽取函数：' + '、'.join(names))
EXTRACT
then
    echo "[失败] 函数抽取失败，终止测试（避免后续空输出假通过）。" >&2
    exit 1
fi

if [ ! -s "$WORK/funcs.sh" ]; then
    echo "[失败] 未生成抽取脚本 funcs.sh。" >&2
    exit 1
fi

# ------------------------------------------------ 断言工具

PASS=0
FAIL=0

run_case() {
    local label="$1" choice="$2" expect_region="$3" expect_id="$4"
    echo ""
    echo "===== $label ====="
    local stdout_file="$WORK/stdout.txt" stderr_file="$WORK/stderr.txt"
    PATH="$WORK/fakepy:$PATH" bash -c '
        source "$1"
        printf "%s\n" "$2" | auto_pick_instance AK SK
    ' _ "$WORK/funcs.sh" "$choice" >"$stdout_file" 2>"$stderr_file"
    sed 's/^/    [提示] /' "$stderr_file"
    sed 's/^/    [结果] /' "$stdout_file"

    # 按 install.sh 真实调用契约校验：stdout 第 1 行必为地域、第 2 行必为实例 ID；
    # 退回手动时 stdout 必须严格为空（不能混入交互列表）。
    local got_region got_id line_count
    got_region="$(sed -n '1p' "$stdout_file")"
    got_id="$(sed -n '2p' "$stdout_file")"
    line_count="$(wc -l < "$stdout_file" | tr -d ' ')"
    if [ "$expect_region" = "NONE" ]; then
        if [ ! -s "$stdout_file" ]; then
            echo "    [通过] 已正确退回手动填写（标准输出严格为空）"; PASS=$((PASS+1))
        else
            echo "    [失败] 应退回手动，但标准输出非空：region=${got_region} id=${got_id}"; FAIL=$((FAIL+1))
        fi
    elif [ "$line_count" -eq 2 ] && [ "$got_region" = "$expect_region" ] && [ "$got_id" = "$expect_id" ]; then
        echo "    [通过] 解析正确：$got_region / $got_id"; PASS=$((PASS+1))
    else
        echo "    [失败] 期望 2 行 ($expect_region / $expect_id)，实际 ${line_count} 行 ($got_region / $got_id)"
        FAIL=$((FAIL+1))
    fi
}

run_case "场景 1：选第 1 台（菲律宾）" "1" "ap-southeast-6" "i-ph123456"
run_case "场景 2：选第 2 台（香港）" "2" "cn-hongkong" "i-hk7890"
run_case "场景 3：选第 3 台（新加坡）" "3" "ap-southeast-1" "i-sg5555"
run_case "场景 4：选 0（改为手动）" "0" "NONE" ""
run_case "场景 5：输入超范围编号 9" "9" "NONE" ""

# ------------------------------------------------ 根目录脚本安全回归

echo ""
echo "===== 根目录脚本安全回归 ====="

# 1. 语法检查
if bash -n install.sh && sh -n uninstall.sh && sh -n alpine-rescue.sh; then
    echo "    [通过] 根目录脚本语法检查全部通过"; PASS=$((PASS+1))
else
    echo "    [失败] 根目录脚本存在语法错误"; FAIL=$((FAIL+1))
fi

# 2. 严禁模糊强杀命令 pkill -f
if grep -nE '(^|[[:space:];|&])pkill[[:space:]]+-f' install.sh uninstall.sh >/dev/null 2>&1; then
    echo "    [失败] install.sh 或 uninstall.sh 仍包含禁区命令 pkill -f"; FAIL=$((FAIL+1))
else
    echo "    [通过] install.sh 与 uninstall.sh 已彻底移除 pkill -f"; PASS=$((PASS+1))
fi

# 3. alpine-rescue.sh 禁止默认弱密码，未传密码必须拒绝退出
if grep -q 'yiwan123' alpine-rescue.sh; then
    echo "    [失败] alpine-rescue.sh 仍残留硬编码弱口令"; FAIL=$((FAIL+1))
elif ROOT_PASSWORD="" sh alpine-rescue.sh >/dev/null 2>&1; then
    echo "    [失败] alpine-rescue.sh 未传密码时竟然没有拒绝退出"; FAIL=$((FAIL+1))
else
    echo "    [通过] alpine-rescue.sh 拒绝空密码且无硬编码弱口令"; PASS=$((PASS+1))
fi

# 4. alpine-rescue.sh 必须支持 chroot 写入目标硬盘密码，绝不静默吞错
if grep -q 'chroot /mnt chpasswd' alpine-rescue.sh; then
    echo "    [通过] alpine-rescue.sh 支持 chroot 写入目标硬盘密码"; PASS=$((PASS+1))
else
    echo "    [失败] alpine-rescue.sh 缺少 chroot 密码写入兜底"; FAIL=$((FAIL+1))
fi

echo ""
echo "=============================================="
echo "通过 ${PASS} 项，失败 ${FAIL} 项"
if [ "$FAIL" -eq 0 ]; then
    echo "=== 地域自动选择与根目录脚本回归测试全部通过 ==="
    exit 0
fi
exit 1
