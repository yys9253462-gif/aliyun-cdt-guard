#!/usr/bin/env bash
# ===========================================================================
# CDT 流量守护 · 环境体检（preflight）
# ===========================================================================
#
# 为什么单独开这个文件：
#   最初的版本把「检查环境」写在部署脚本里，一上来就要求 Node 装好，
#   没装就丢一句英文网址。对完全没接触过命令行的新手，这一步就卡死了 ——
#   他不知道自己缺什么、也不知道该装哪个版本、更不知道怎么验证装好了。
#
#   这个文件专门负责「用中文说清楚缺什么、怎么装、装完怎么验证」，
#   而且**逐项给分平台的命令**，而不是丢一个网址让他自己找。
#
# 被 menu.sh / deploy.sh 引用（source）。所有函数返回 0/1，不 exit。
# ===========================================================================

# ---------------------------------------------------------------------------
# 平台识别
# ---------------------------------------------------------------------------
# 输出：windows / macos / linux
detect_platform() {
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) printf 'windows' ;;
    Darwin)               printf 'macos'   ;;
    Linux)                printf 'linux'   ;;
    *)                    printf 'unknown' ;;
  esac
}

# 中文平台名（给用户看的）
platform_name() {
  case "$(detect_platform)" in
    windows) printf 'Windows' ;;
    macos)   printf 'macOS'   ;;
    linux)   printf 'Linux'   ;;
    *)       printf '不认识的操作系统' ;;
  esac
}

# ---------------------------------------------------------------------------
# Node.js 自动安装（让完全没环境的小白也能一路走通）
# ---------------------------------------------------------------------------
# 设计取舍：
#   上一版只打印安装命令让用户自己跑 —— 对不懂命令行的人是死路。
#   这一版**先尝试自动装**：能自动就自动；自动不了才退回给指引。
#   自动装用的是「官方渠道 + 用户级目录」，不碰系统目录、不要 sudo，
#   装完不影响系统里已有的任何东西（万一用户已经有别的 Node）。
#
# 重要：装到 ~/.cdt-guard-node 下（用户目录），然后把 bin 目录加进
# PATH。这样既不需要管理员权限，也便于卸载（删一个目录就行）。

# 我们自己的 Node 安装位置
CDT_NODE_DIR="${CDT_NODE_DIR:-$HOME/.cdt-guard-node}"

# 把自动装的 Node 纳入 PATH（如果装过）
#
# 🔴 关键教训（踩了两次，务必记住）：
#   Windows 的 Node 包，可执行文件**在根目录**（node.exe / npm.cmd），
#   而 npm.cmd 内部会去 `%~dp0node_modules\npm\...` 找自己 ——
#   也就是说 **npm.cmd 必须和 node_modules 待在同一个目录才工作**。
#
#   我一开始想「把 node.exe 复制到 bin/ 统一路径」，结果：
#   · node 能跑（复制过来的是完整 exe）
#   · 但 npm 挂了（bin/ 下没有 node_modules）
#   ⇒ **不能拆散它们**。
#
#   正确做法：直接把 Node 的**根目录**加进 PATH。
#   Windows 上根目录里有 node.exe 和 npm.cmd，都能直接用。
preflight_use_local_node() {
  if [ -x "$CDT_NODE_DIR/node.exe" ]; then
    # Windows：根目录就是可执行目录
    export PATH="$CDT_NODE_DIR:$PATH"
    return 0
  fi
  if [ -x "$CDT_NODE_DIR/bin/node" ]; then
    # Linux / macOS：可执行文件在 bin/
    export PATH="$CDT_NODE_DIR/bin:$PATH"
    return 0
  fi
  return 1
}

# 当前生效的 Node 可执行目录（给需要绝对路径的地方用）
local_node_bindir() {
  if [ -x "$CDT_NODE_DIR/node.exe" ]; then
    printf '%s' "$CDT_NODE_DIR"
  elif [ -x "$CDT_NODE_DIR/bin/node" ]; then
    printf '%s' "$CDT_NODE_DIR/bin"
  fi
}

# 从 nodejs.org 拉最新 LTS 的版本号
# 输出：如 v22.11.0；失败输出空串
#
# 为什么用 python3 解析而不是 grep/sed：
#   index.json 是一整行超长 JSON，靠正则抠「第一个 lts 不为 false 的版本」
#   极易抠错（字段顺序、转义都会坑）。用 JSON 解析器一行搞定。
#   没有 python3 就退回内置兜底版本，不影响主流程。
fetch_node_lts_version() {
  local v=""
  if command -v python3 >/dev/null 2>&1; then
    v="$(curl -fsSL --max-time 20 https://nodejs.org/dist/index.json 2>/dev/null \
        | python3 -c '
import sys, json
try:
    for item in json.load(sys.stdin):
        if item.get("lts"):
            print(item["version"])
            break
except Exception:
    pass
' 2>/dev/null || true)"
  fi
  printf '%s' "$v"
}


# 自动安装 Node（分平台）。返回 0=成功，1=失败（调用方退回指引）
#
# 🔴 踩过的两个坑（重写时务必保持修好状态）：
#   坑 1 —— 两个平台的包结构不同：
#          Linux/macOS 解压后是 node-vX-<os>/bin/node（可执行文件在 bin 子目录）
#          Windows     解压后是 node-vX-win-x64/node.exe（可执行文件就在根目录）
#          一开始按 bin/ 统一处理，Windows 上就找不到 —— 而且更糟的是
#          「找不到」被系统里已有的 node 掩盖了，验证居然"通过"。
#   坑 2 —— `cp -R "$tmpdir"/node-*/ "$CDT_NODE_DIR"/` 在有些 shell 下
#          会把整个目录搬进去（变成 .../node-vX-win-x64/node.exe），
#          而不是把目录**里的内容**铺开。必须用 `"$src"/.` 明确表示「内容」。
auto_install_node() {
  local plat ver pkg url tmpdir arch src

  plat="$(detect_platform)"

  printf '\n%b\n' "${BOLD}准备自动安装 Node.js（装在你的用户目录下，不影响系统里已有版本）${RESET}"

  if ! command -v curl >/dev/null 2>&1; then
    printf '  %b 没有 curl，无法自动下载。请看下面的手动安装方式。\n' "${YELLOW}[跳过]${RESET}"
    return 1
  fi

  # 版本号：优先问官方接口，问不到就用一个已知稳定的兜底版本
  ver="$(fetch_node_lts_version)"
  if [ -z "$ver" ]; then
    ver="v22.11.0"
    printf '  %b 取官方最新版号失败，改用内置稳定版 %s\n' "${YELLOW}[提示]${RESET}" "$ver"
  fi
  printf '  将安装版本：%s\n' "$ver"

  # 架构
  arch="$(uname -m)"
  case "$plat" in
    linux)
      case "$arch" in
        x86_64|amd64)  pkg="node-${ver}-linux-x64.tar.xz" ;;
        aarch64|arm64) pkg="node-${ver}-linux-arm64.tar.xz" ;;
        *) printf '  %b 不认识的架构 %s，请看下面的手动安装方式。\n' "${YELLOW}[跳过]${RESET}" "$arch"; return 1 ;;
      esac
      ;;
    macos)
      case "$arch" in
        x86_64) pkg="node-${ver}-darwin-x64.tar.gz" ;;
        arm64)  pkg="node-${ver}-darwin-arm64.tar.gz" ;;
        *) printf '  %b 不认识的架构 %s\n' "${YELLOW}[跳过]${RESET}" "$arch"; return 1 ;;
      esac
      ;;
    windows)
      case "$arch" in
        x86_64|amd64) pkg="node-${ver}-win-x64.zip" ;;
        *) printf '  %b 不认识的架构 %s\n' "${YELLOW}[跳过]${RESET}" "$arch"; return 1 ;;
      esac
      ;;
    *)
      printf '  %b 不支持的系统，请看下面的手动安装方式。\n' "${YELLOW}[跳过]${RESET}"
      return 1
      ;;
  esac

  tmpdir="$(mktemp -d 2>/dev/null || mktemp -d -t cdtguard 2>/dev/null)"
  [ -z "$tmpdir" ] && tmpdir="/tmp/cdtguard-$$"
  mkdir -p "$tmpdir" 2>/dev/null || true

  # ---- 下载 ----
  url="https://nodejs.org/dist/${ver}/${pkg}"
  printf '  正在下载 %s（约 30-40 兆，看网速可能要一两分钟）...\n' "$pkg"
  if ! curl -fL --max-time 600 -o "$tmpdir/$pkg" "$url"; then
    printf '  %b 下载失败 —— 可能是网络不通。\n' "${RED}[失败]${RESET}"
    rm -rf "$tmpdir" 2>/dev/null || true
    return 1
  fi

  # ---- 解压 ----
  printf '  正在解压 ...\n'
  local unpacked=""
  case "$plat" in
    linux)
      if command -v tar >/dev/null 2>&1 && tar -xJf "$tmpdir/$pkg" -C "$tmpdir" 2>/dev/null; then
        unpacked="ok"
      fi
      ;;
    macos)
      if command -v tar >/dev/null 2>&1 && tar -xzf "$tmpdir/$pkg" -C "$tmpdir" 2>/dev/null; then
        unpacked="ok"
      fi
      ;;
    windows)
      if command -v unzip >/dev/null 2>&1 && unzip -q "$tmpdir/$pkg" -d "$tmpdir" 2>/dev/null; then
        unpacked="ok"
      elif command -v python3 >/dev/null 2>&1 && \
           python3 -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$tmpdir/$pkg" "$tmpdir" 2>/dev/null; then
        unpacked="ok"
      elif command -v powershell.exe >/dev/null 2>&1; then
        local win_zip="$tmpdir/$pkg" win_dir="$tmpdir"
        if command -v cygpath >/dev/null 2>&1; then
          win_zip="$(cygpath -w "$tmpdir/$pkg")"
          win_dir="$(cygpath -w "$tmpdir")"
        fi
        if powershell.exe -NoProfile -Command "Expand-Archive -LiteralPath '$win_zip' -DestinationPath '$win_dir' -Force" >/dev/null 2>&1; then
          unpacked="ok"
        fi
      fi
      ;;
  esac

  if [ -z "$unpacked" ]; then
    printf '  %b 解压失败（可能缺少解压工具）。\n' "${RED}[失败]${RESET}"
    rm -rf "$tmpdir" 2>/dev/null || true
    return 1
  fi

  # ---- 定位解压出来的目录 ----
  src=""
  for d in "$tmpdir"/node-*/; do
    [ -d "$d" ] && src="$d" && break
  done
  if [ -z "$src" ]; then
    printf '  %b 解压后没找到 node 目录。\n' "${RED}[失败]${RESET}"
    rm -rf "$tmpdir" 2>/dev/null || true
    return 1
  fi

  # ---- 安装到用户目录 ----
  # 🔴 用 "$src"/. 表示「目录里的内容」，而不是目录本身 ——
  #    否则会多套一层 node-vX-xxx/，导致后面找不到可执行文件。
  mkdir -p "$CDT_NODE_DIR" 2>/dev/null || true
  if ! cp -R "$src"/. "$CDT_NODE_DIR"/ 2>/dev/null; then
    # cp -R .../. 在个别平台上不被支持，退回逐项拷贝
    rm -rf "$CDT_NODE_DIR" 2>/dev/null || true
    mkdir -p "$CDT_NODE_DIR" 2>/dev/null || true
    if ! ( cd "$src" && cp -R . "$CDT_NODE_DIR"/ ) 2>/dev/null; then
      printf '  %b 安装失败（写入 %s 出错）\n' "${RED}[失败]${RESET}" "$CDT_NODE_DIR"
      rm -rf "$tmpdir" 2>/dev/null || true
      return 1
    fi
  fi
  rm -rf "$tmpdir" 2>/dev/null || true

  # ---- 验证 ----
  # 🔴 必须验证「我们刚装的那个」，不能只 `command -v node` ——
  #    系统里可能本来就有 node，那样会让验证假通过（实测踩过）。
  #    注意 Windows 上可执行文件在根（node.exe），Linux/macOS 在 bin/（node）。
  preflight_use_local_node
  local bindir="" installed=""
  bindir="$(local_node_bindir)"
  if [ -n "$bindir" ]; then
    if [ -x "$bindir/node.exe" ]; then
      installed="$bindir/node.exe"
    else
      installed="$bindir/node"
    fi
  fi

  if [ -n "$installed" ] && "$installed" -v >/dev/null 2>&1; then
    printf '  %b Node 安装成功（%s）\n' "${GREEN}[成功]${RESET}" "$("$installed" -v)"
    printf '  安装位置：%s\n' "$CDT_NODE_DIR"

    # npm 一起验证 —— 它随 Node 自带，但 Windows 上必须和 node_modules 同目录
    #
    # ⚠️ Windows 的 npm 是 npm.cmd，Git Bash 的 command -v 有时认不出 .cmd，
    #    所以这里既看 PATH，也直接看安装目录里有没有 npm.cmd / npm。
    local npm_ok=0 npm_ver=""
    if command -v npm >/dev/null 2>&1; then
      npm_ok=1
      npm_ver="$(npm -v 2>/dev/null || true)"
    elif [ -f "$CDT_NODE_DIR/npm.cmd" ] || [ -f "$CDT_NODE_DIR/bin/npm" ]; then
      # 存在但 PATH 没认出来 —— 让用户知道它是可用的
      npm_ok=1
      npm_ver="（已随 Node 一起装好）"
    fi
    if [ "$npm_ok" -eq 1 ]; then
      printf '  %b npm 也可用 %s\n' "${GREEN}[成功]${RESET}" "$npm_ver"
    else
      printf '  %b npm 没找到 —— 稍后可重跑一次本菜单\n' "${YELLOW}[提示]${RESET}"
    fi

    printf '  %b 装的位置在这个终端里立刻生效；重开终端后若找不到，执行一次：\n' "${CYAN}[提示]${RESET}"
    printf '     export PATH="%s:$PATH"\n' "$bindir"
    return 0
  fi

  printf '  %b 装完了但还是找不到 node，请看下面的手动安装方式。\n' "${RED}[失败]${RESET}"
  return 1
}


# ---------------------------------------------------------------------------
# 逐项检查
# ---------------------------------------------------------------------------
# 每项返回 0=已就绪，1=缺失。**只报告，不安装** —— 安装由调用方决定。
preflight_node() {
  preflight_use_local_node 2>/dev/null || true
  command -v node >/dev/null 2>&1
}

# npm 检测要同时认三种形态（实测踩坑）：
#   · command -v npm             —— Linux / macOS 正常情况
#   · 装好的 npm.cmd（Windows）  —— Git Bash 的 command -v 有时认不出 .cmd
#   · 装好的 bin/npm
preflight_npm() {
  preflight_use_local_node 2>/dev/null || true
  if command -v npm >/dev/null 2>&1; then
    return 0
  fi
  local bindir=""
  bindir="$(local_node_bindir)"
  [ -n "$bindir" ] && [ -f "$CDT_NODE_DIR/npm.cmd" ] && return 0
  [ -n "$bindir" ] && [ -f "$bindir/npm" ] && return 0
  return 1
}

preflight_curl()  { command -v curl  >/dev/null 2>&1; }
preflight_wrangler() {
  [ -x "node_modules/.bin/wrangler" ] || [ -x "node_modules/.bin/wrangler.cmd" ] \
    || command -v wrangler >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# KV 远端/本地 兼容层
# ---------------------------------------------------------------------------
# 🔴 实现已抽到独立的 lib-kv.sh（menu.sh / configure.sh / deploy.sh 共用一份），
#    原因见那个文件的头部说明：**wrangler 4.x 把 KV 命令的默认作用域
#    从云端改成了本地**，不加 `--remote` 就会读到空存储，静默把「已配置」
#    误判成「还没配」。
#
#    这里只是把它引进来，本文件不重复实现。
if [ -f "./lib-kv.sh" ]; then
  # shellcheck source=lib-kv.sh
  . ./lib-kv.sh
fi

# Node 大版本号（取不到输出空串）
node_major() {
  local v=""
  v="$(node -v 2>/dev/null || true)"
  v="${v#v}"
  printf '%s' "${v%%.*}"
}

# ---------------------------------------------------------------------------
# 缺 Node 时，怎么装：逐平台给**可直接复制粘贴**的命令
# ---------------------------------------------------------------------------
# 设计要点：
#   · 不只给网址，要给「具体做什么」——新手要的是动作，不是链接。
#   · 每个平台都注明「装完怎么验证」，否则他装完还是不确定。
print_node_install_guide() {
  printf '\n'
  printf "%b\n" "${BOLD}你还没装 Node.js —— 它是这套程序运行的基础，必须先装。${RESET}"
  printf '\n'
  printf "根据你的系统，选一种装法：\n"

  case "$(detect_platform)" in
    windows)
      printf '\n%b\n' "${BOLD}【Windows】二选一${RESET}"
      printf '\n方案一（推荐，最省心）：\n'
      printf '  1. 打开 https://nodejs.org\n'
      printf '  2. 点绿色的 LTS 按钮下载（选 Windows Installer .msi）\n'
      printf '  3. 双击安装包，一路点「下一步」，不用改任何选项\n'
      printf '  4. %b\n' "${YELLOW}装完必须关掉当前这个终端窗口、重新打开一个${RESET}"
      printf '     （否则它认不出新装的 Node）\n'
      printf '\n方案二（如果你装了 winget，在终端里跑这一条）：\n'
      printf '  %b\n' "${CYAN}winget install OpenJS.NodeJS.LTS${RESET}"
      ;;
    macos)
      printf '\n%b\n' "${BOLD}【macOS】二选一${RESET}"
      printf '\n方案一（推荐，如果你装了 Homebrew）：\n'
      printf '  %b\n' "${CYAN}brew install node${RESET}"
      printf '\n方案二（没装 Homebrew）：\n'
      printf '  1. 打开 https://nodejs.org\n'
      printf '  2. 下载 macOS Installer (.pkg)\n'
      printf '  3. 双击按提示装完\n'
      ;;
    linux)
      printf '\n%b\n' "${BOLD}【Linux】按你的发行版选一条${RESET}"
      printf '\nUbuntu / Debian：\n'
      printf '  %b\n' "${CYAN}curl -fsSL https://deb.nodesource.com/setup_lts.x | sudo -E bash - && sudo apt install -y nodejs${RESET}"
      printf '\nCentOS / RHEL / Alma / Rocky：\n'
      printf '  %b\n' "${CYAN}curl -fsSL https://rpm.nodesource.com/setup_lts.x | sudo bash - && sudo yum install -y nodejs${RESET}"
      printf '\n任意发行版（用 nvm 管理器，最干净）：\n'
      printf '  %b\n' "${CYAN}curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash && nvm install --lts${RESET}"
      ;;
    *)
      printf '\n请到 https://nodejs.org 下载对应你系统的安装包。\n'
      ;;
  esac

  printf '\n%b\n' "${BOLD}装完怎么验证（重要）：${RESET}"
  printf '  在这个终端里敲：%b\n' "${CYAN}node -v${RESET}"
  printf '  能显示出类似 %b 的版本号，就说明装好了。\n' "v22.11.0"
  printf '  如果提示「找不到命令」，多半是没重开终端 —— 关掉重开再试。\n'
  printf '\n装好之后，回到这个菜单重新选一次就行。\n'
}

# ---------------------------------------------------------------------------
# 一键补齐环境：缺什么装什么，全程自动
# ---------------------------------------------------------------------------
# 返回 0=全部就绪，1=还有缺项（并已打印后续指引）
#
# 这是给「完全没环境的小白」的主入口 —— 他不该被要求先装这个再装那个，
# 脚本应该自己把能装的装上。
auto_setup_env() {
  printf '\n'
  printf '%b\n' "${BOLD}════ 一键补齐运行环境 ════${RESET}"
  printf '  脚本会自己下载安装缺的东西，你不用管。\n'

  # ---- Node ----
  if preflight_node; then
    printf '  %b Node.js 已在（%s），跳过\n' "${GREEN}[就绪]${RESET}" "$(node -v)"
  else
    printf '\n  Node.js 没装，现在自动装。\n'
    if auto_install_node; then
      :
    else
      printf '\n%b\n' "${YELLOW}自动安装没成功 —— 请按下面的方式手动装一次：${RESET}"
      print_node_install_guide
      return 1
    fi
  fi

  # ---- npm（随 Node 一起，应该已经有了）----
  if preflight_npm; then
    printf '  %b npm 已在（%s）\n' "${GREEN}[就绪]${RESET}" "$(npm -v)"
  else
    # 自动装的 Node 自带 npm；如果没有，说明路径没生效
    printf '  %b npm 没找到 —— 关掉终端重开一次，再跑一遍本菜单\n' "${RED}[缺失]${RESET}"
    return 1
  fi

  # ---- 部署工具（wrangler）：装到项目里 ----
  if preflight_wrangler; then
    printf '  %b 部署工具已在\n' "${GREEN}[就绪]${RESET}"
  else
    printf '\n  正在安装部署工具（首次会下载几十兆，稍等一两分钟）...\n'
    if npm install --no-audit --no-fund >/dev/null 2>&1; then
      printf '  %b 部署工具装好了\n' "${GREEN}[成功]${RESET}"
    else
      printf '  %b 部署工具没装上 —— 稍后在「一站式安装」里会自动重试\n' "${YELLOW}[待装]${RESET}"
      printf '     也可以手动跑一次：%b\n' "${CYAN}npm install${RESET}"
    fi
  fi

  # ---- 结论 ----
  printf '\n'
  if preflight_node && preflight_npm; then
    printf '%b\n' "${GREEN}${BOLD}环境已就绪，可以回去选「2 一站式安装」了。${RESET}"
    return 0
  fi
  printf '%b\n' "${YELLOW}${BOLD}还有项目没就绪，请按上面的说明处理后重来。${RESET}"
  return 1
}

# ---------------------------------------------------------------------------
# 一键体检：把「缺什么、怎么办」一次性讲清楚
# ---------------------------------------------------------------------------
# 返回值：0=全部就绪，1=有缺项（并已打印指引）
preflight_all() {
  local ready=1

  printf '\n%b\n' "${BOLD}环境体检${RESET}"
  printf '  你的系统：%s\n\n' "$(platform_name)"

  # ---- Node ----
  if preflight_node; then
    local major
    major="$(node_major)"
    if [ -n "$major" ] && [ "$major" -lt 22 ] 2>/dev/null; then
      printf '  %b Node.js 装了，但版本偏旧（%s）\n' "${YELLOW}[注意]${RESET}" "$(node -v)"
      printf '         建议 22 或以上（推荐使用当前 LTS 版本）。如果系统包管理器只能装到旧版，\n'
      printf '         用 nvm 装新版：%b\n' "${CYAN}https://github.com/nvm-sh/nvm${RESET}"
      ready=0
    else
      printf '  %b Node.js 已就绪（%s）\n' "${GREEN}[就绪]${RESET}" "$(node -v)"
    fi
  else
    printf '  %b Node.js %b没装%b —— 这是必须的\n' "${RED}[缺失]${RESET}" "${BOLD}" "${RESET}"
    printf '         %b（不用你操心：菜单里选「1」可以自动装）%b\n' "${CYAN}" "${RESET}"
    ready=0
  fi

  # ---- npm ----
  if preflight_npm; then
    printf '  %b npm 已就绪（%s）\n' "${GREEN}[就绪]${RESET}" "$(npm -v)"
  else
    if preflight_node; then
      printf '  %b npm 没找到 —— 它一般随 Node 一起装，建议重装 Node\n' "${RED}[缺失]${RESET}"
    else
      printf '  %b npm 没找到（先把 Node 装好，npm 会一起来）\n' "${RED}[缺失]${RESET}"
    fi
    ready=0
  fi

  # ---- 部署工具 ----
  if preflight_wrangler; then
    printf '  %b 部署工具已就绪\n' "${GREEN}[就绪]${RESET}"
  else
    if preflight_npm; then
      printf '  %b 部署工具没装 —— 不用担心，安装时会自动帮你装\n' "${YELLOW}[待装]${RESET}"
    else
      printf '  %b 部署工具没装（先装 Node/npm）\n' "${RED}[缺失]${RESET}"
    fi
    # 「待装」不算失败：安装流程会自动装它
  fi

  # ---- curl（可选，只影响自动自检）----
  if preflight_curl; then
    printf '  %b 网络工具已就绪（自动自检会用到）\n' "${GREEN}[就绪]${RESET}"
  else
    printf '  %b 没找到 curl —— 不影响安装，只是最后「自动自检」要你手动开浏览器\n' "${YELLOW}[可选]${RESET}"
  fi

  # ---- 项目文件是否齐全 ----
  printf '\n'
  if [ -f wrangler.toml ] && [ -f src/index.js ]; then
    printf '  %b 程序文件完整\n' "${GREEN}[就绪]${RESET}"
  else
    printf '  %b 程序文件不完整 —— 请确认在项目目录里运行（缺 wrangler.toml 或 src/index.js）\n' "${RED}[缺失]${RESET}"
    printf '         当前目录：%s\n' "$(pwd)"
    ready=0
  fi

  # ---- 结论 ----
  printf '\n'
  if [ "$ready" -eq 1 ]; then
    printf '%b\n' "${GREEN}${BOLD}体检通过，可以开始安装了。${RESET}"
    return 0
  fi

  printf '%b\n' "${YELLOW}${BOLD}有项目还没就绪。${RESET}"

  # 缺 Node 是最常见的 —— 直接问要不要自动装，而不是丢一堆命令让人自己选
  if ! preflight_node; then
    printf '\n%b\n' "${BOLD}Node.js 缺失。要现在自动安装吗？${RESET}"
    printf '  （装在你的用户目录下，不动系统里已有的东西，也不需要管理员密码）\n\n'
    local ans=""
    read -r -p "  输入 y 回车 = 自动装 / 直接回车 = 看手动安装方式： " ans || ans=""
    printf '\n'
    case "$ans" in
      y|Y|yes|YES)
        if auto_setup_env; then
          return 0
        fi
        return 1
        ;;
      *)
        print_node_install_guide
        ;;
    esac
  else
    printf '\n处理完上面的问题后，回到菜单重新选「环境体检」即可。\n'
  fi
  return 1
}

# ===========================================================================
# 配置修复：把 wrangler.toml 里留空的 KV 存储 id 补齐
# ===========================================================================
#
# 🔴 为什么这个函数放在 lib-preflight.sh，而不是留在 deploy.sh（2026-10-11）
#
#   交付包里的 wrangler.toml 把 KV 存储 id 写成 `id = ""`（脱敏，不泄露你的空间）。
#   但 wrangler **任何**命令启动时都会先解析这个文件，id 为空时**直接报错退出**
#   —— 连 `whoami`、`kv namespace list` 都不例外。实测原话：
#     X [ERROR] Processing wrangler.toml configuration:
#       - "kv_namespaces[0]" bindings should have a string "id" field but got
#         {"binding":"CDT_GUARD_KV","id":""}
#
#   后果（用户实测反馈）：「我已经登录了，为什么菜单还显示我未登录未部署？」
#   —— 因为菜单用 `wrangler whoami` 探测登录状态，而 whoami 被空 id 卡死了，
#      失败 → 被误判成「没登录」。用户会以为自己没登录，反复去点安装。
#
#   所以：**任何「探测状态」的地方，都必须先把配置修合法，再探测。**
#   而「探测状态」发生在菜单打开的那一瞬间（menu.sh），那时 deploy.sh
#   还**没有被 source**（它要到菜单第 263 行才按需载入）——
#   于是 ensure_kv_id 必须放在一个「两边都能拿到」的地方。
#
#   放在这里的原因：本文件已被 menu.sh 引用；deploy.sh 现在也会引用它
#   （见 deploy.sh 顶部）。**实现只有一份**，两个入口不会跑偏。
#
# 设计要点（都是踩出来的，别改动）：
#   · **自包含**：内部自带 wrangler 探测（kv_wrangler），不依赖外部变量，
#     这样单独 source 本文件也不会「函数找到了但一跑就报未定义」。
#   · **必须先注释掉 [[kv_namespaces]]、再查 id**：否则查 id 这件事本身
#     就被空 id 卡死（死锁）。注释符必须是标准 TOML 的 `#`。
#   · **list 的输出要先剥掉警告行**：wrangler 会把「检测到代理环境变量」
#     之类的提示**打到标准输出**，和 JSON 混在一起会让解析失败 ——
#     而「解析失败」会被误当成「云端没有同名存储」，于是误建重复空间。
#   · **写回用 python 不用 sed**：交付包是 CRLF 行尾，`sed -i` 会把整个文件
#     的行尾全吃成 LF，等于悄悄改了人家原文件。python 只换 id 那一行的值。
#   · **保持安静**：探测阶段（菜单每次重画都会跑）不能刷屏，因此成功路径
#     不打印「正在查找...」之类；只有出错才用 err 说明。
#
# 参数：$1 = quiet（可选）。传了 quiet 就只在失败时输出，成功不吭声。
# 返回：0 = 配置已合法（本来就合法，或刚刚修好）；非 0 = 没搞定。
# ---------------------------------------------------------------------------

# 探测可用的 wrangler 调用方式（自包含，不动全局变量）
kv_wrangler() {
  if [ -x "node_modules/.bin/wrangler" ]; then
    printf '%s' "node_modules/.bin/wrangler"
  elif [ -x "node_modules/.bin/wrangler.cmd" ]; then
    printf '%s' "node_modules/.bin/wrangler.cmd"
  elif command -v wrangler >/dev/null 2>&1; then
    printf '%s' "wrangler"
  else
    printf '%s' ""
  fi
}

ensure_kv_id() {
  local quiet="${1:-}"
  local cfg="wrangler.toml"
  local kv_name="CDT_GUARD_KV"

  # 配置已经合法（已有 32 位十六进制 id）→ 什么都不用做
  if grep -qE '^[[:space:]]*id[[:space:]]*=[[:space:]]*"[0-9a-f]{32}"' "$cfg" 2>/dev/null; then
    return 0
  fi

  [ -f "$cfg" ] || { [ -n "$quiet" ] || err "找不到配置文件 $cfg。"; return 1; }

  local WC
  WC="$(kv_wrangler)"
  if [ -z "$WC" ]; then
    [ -n "$quiet" ] || err "还没安装部署工具，暂时无法自动补全存储编号。"
    return 1
  fi

  local backup="${cfg}.bak-$(date +%Y%m%d%H%M%S)"

  # 1) 备份
  cp "$cfg" "$backup" || { err "无法备份配置文件，已中止。"; return 1; }

  # 2) 临时注释掉 [[kv_namespaces]] 段，让 wrangler 能启动
  #    优先用 python，无 python 时回退到 node，保留原文件行尾；失败则还原。
  preflight_use_local_node 2>/dev/null || true
  local tmpcfg="${cfg}.tmp-$$"
  local _PY="" _NODE=""
  if command -v python3 >/dev/null 2>&1; then
    _PY="python3"
  elif command -v python >/dev/null 2>&1; then
    _PY="python"
  fi
  _NODE="$(command -v node 2>/dev/null || true)"

  local commented_ok=0
  if [ -n "$_PY" ]; then
    if "$_PY" - "$cfg" "$tmpcfg" <<'PYEOF'
import re, sys
src, dst = sys.argv[1], sys.argv[2]
with open(src, "rb") as fh:
    s = fh.read().decode("utf-8")
# ⚠️ 必须用标准 TOML 注释符 `#`。踩坑：曾用自定义前缀 _CDTGUARD_OFF_，
#    wrangler 直接报 Invalid character, expected "=" —— TOML 只认 # 开头。
s = re.sub(r'^[ \t]*\[\[kv_namespaces\]\]', r'# CDT_GUARD_OFF [[kv_namespaces]]', s, flags=re.M)
s = re.sub(r'^[ \t]*binding[ \t]*=[ \t]*"CDT_GUARD_KV"', r'# CDT_GUARD_OFF binding = "CDT_GUARD_KV"', s, flags=re.M)
s = re.sub(r'^[ \t]*id[ \t]*=[ \t]*""', r'# CDT_GUARD_OFF id = ""', s, flags=re.M)
with open(dst, "wb") as fh:
    fh.write(s.encode("utf-8"))
PYEOF
    then
      commented_ok=1
    fi
  elif [ -n "$_NODE" ]; then
    if "$_NODE" -e '
      const fs = require("fs");
      const [src, dst] = process.argv.slice(1);
      let s = fs.readFileSync(src, "utf8");
      s = s.replace(/^[ \t]*\[\[kv_namespaces\]\]/gm, "# CDT_GUARD_OFF [[kv_namespaces]]");
      s = s.replace(/^[ \t]*binding[ \t]*=[ \t]*"CDT_GUARD_KV"/gm, "# CDT_GUARD_OFF binding = \"CDT_GUARD_KV\"");
      s = s.replace(/^[ \t]*id[ \t]*=[ \t]*""/gm, "# CDT_GUARD_OFF id = \"\"");
      fs.writeFileSync(dst, Buffer.from(s, "utf8"));
    ' "$cfg" "$tmpcfg"; then
      commented_ok=1
    fi
  fi
  if [ "$commented_ok" -ne 1 ]; then
    err "临时改写配置文件失败（需要 Python 或 Node.js），已中止。"
    rm -f "$tmpcfg" "$backup"
    return 1
  fi
  cp "$tmpcfg" "$cfg" 2>/dev/null || { mv -f "$tmpcfg" "$cfg" 2>/dev/null || cp "$tmpcfg" "$cfg"; }
  rm -f "$tmpcfg"

  # 3) 现在 wrangler 可用了，去云端查同名存储
  local listed rc found_id="" clean=""
  listed="$("$WC" kv namespace list 2>/dev/null)"
  rc=$?

  if [ $rc -ne 0 ] || [ -z "$listed" ]; then
    # ⚠️ 与「没有同名存储」严格区分：这多半是没登录 / 网络不通，
    #    绝不能往下走「新建」，否则会误报成「新建失败」把用户带偏。
    [ -n "$quiet" ] || err "查询云端存储列表失败（可能是还没登录，或网络不通）。"
    cp "$backup" "$cfg"; rm -f "$backup"
    return 1
  fi

  # 剥掉 wrangler 打到 stdout 的警告行（否则 JSON 解析失败 → 误判「没有」→ 误建）
  clean="$(printf '%s' "$listed" | sed -n '/^\[/,$p')"
  [ -z "$clean" ] && clean="$listed"

  # 🔴 重名 KV 陷阱（2026-10-11 新增，实测定位的隐患）：
  #
  #   Cloudflare 的 KV **允许同名**。用户若多次跑过安装（换目录跑、
  #   重装、或早期手工 create 过），云上会出现**多个** title 相同的
  #   CDT_GUARD_KV，每个 id 不同、**内容也不同**。
  #
  #   旧的取值逻辑是「找到第一个同名就 break」——顺序由云端返回决定，
  #   **不保证**挑中的是用户真正配过机器的那个。后果极隐蔽：
  #     · 「Worker 已部署」靠**访问网址**判断 → 正常显示已部署
  #     · 「监控配置」靠**读 KV** 判断   → 读到空的那个 → 显示「还没配机器」
  #   用户明明配好了机器，菜单却说没配，且**不报任何错**。
  #
  #   修法：把**所有**同名 id 都取出来。若多于一个，优先选**里面真的
  #   存有 config 数据**的那个；都没有就选第一个，但**明确警告**用户
  #   存在多个同名存储，避免他默默读到空的那个还以为是配置丢了。
  local all_ids=""
  if [ -n "$_PY" ]; then
    all_ids="$(printf '%s' "$clean" | "$_PY" - "$kv_name" <<'PYEOF' 2>/dev/null
import sys, json
target = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for item in (data or []):
    if item.get("title") == target:
        print(item.get("id", ""))
PYEOF
    )"
  elif [ -n "$_NODE" ]; then
    all_ids="$(printf '%s' "$clean" | "$_NODE" -e '
      const target = process.argv[1];
      let raw = "";
      process.stdin.on("data", c => raw += c).on("end", () => {
        try {
          const data = JSON.parse(raw);
          for (const item of (Array.isArray(data) ? data : [])) {
            if (item && item.title === target && item.id) console.log(item.id);
          }
        } catch (_e) {}
      });
    ' "$kv_name" 2>/dev/null)"
  else
    all_ids="$(printf '%s' "$clean" | tr -d ' \r\n' \
      | grep -oE "\"id\":\"[0-9a-f]{32}\",\"title\":\"$kv_name\"" \
      | grep -oE '[0-9a-f]{32}')"
  fi
  all_ids="$(printf '%s\n' "$all_ids" | grep -E '^[0-9a-f]{32}$' || true)"
  local id_count=0
  [ -n "$all_ids" ] && id_count="$(printf '%s\n' "$all_ids" | wc -l | tr -d ' ')"

  if [ "$id_count" -gt 1 ] 2>/dev/null; then
    # 多个同名：优先挑「里面确实存着 config」的那个（单次请求获取并校验，避免重复请求与管道截断）
    local probe_id probe_hit="" _hit=""
    while IFS= read -r probe_id; do
      [ -n "$probe_id" ] || continue
      # 走 kv_run（自动补 --remote）：否则 4.x 上读的是本地存储，永远读不到
      if _hit="$(kv_run "$WC" kv key get config --namespace-id "$probe_id" --text 2>/dev/null)"; then
        case "$_hit" in
          *\{*\}*) probe_hit="$probe_id"; break ;;
        esac
      fi
    done <<EOF
$all_ids
EOF
    if [ -n "$probe_hit" ]; then
      found_id="$probe_hit"
      [ -n "$quiet" ] || warn "发现 $id_count 个同名存储；已自动选用存有配置数据的那个：$found_id"
      [ -n "$quiet" ] || warn "建议清理多余的同名存储，避免以后又挑错（Cloudflare 后台 → 存储和数据库 → KV）。"
    else
      found_id="$(printf '%s\n' "$all_ids" | head -1)"
      [ -n "$quiet" ] || err "发现 $id_count 个同名存储「$kv_name」，但没有一个存有配置数据。"
      [ -n "$quiet" ] || err "已暂用第一个：$found_id"
      [ -n "$quiet" ] || err "如果你之前配过机器，配置可能在另一个同名存储里 —— 请到 Cloudflare 后台核对。"
    fi
  elif [ -n "$all_ids" ]; then
    found_id="$(printf '%s\n' "$all_ids" | head -1)"
  fi

  if [ -z "$found_id" ]; then
    local output
    if ! output="$("$WC" kv namespace create "$kv_name" 2>&1)"; then
      [ -n "$quiet" ] || printf '%s\n' "$output"
      [ -n "$quiet" ] || err "新建存储失败，已还原配置文件。"
      cp "$backup" "$cfg"; rm -f "$backup"
      return 1
    fi
    found_id="$(printf '%s' "$output" | grep -oE '[0-9a-f]{32}' | head -1)"
  elif [ "$id_count" -le 1 ] 2>/dev/null; then
    [ -n "$quiet" ] || ok "找到已有的同名存储，直接复用（不重复创建）：$found_id"
  fi

  if [ -z "$found_id" ]; then
    [ -n "$quiet" ] || err "没有拿到存储编号，已还原配置文件。"
    cp "$backup" "$cfg"; rm -f "$backup"
    return 1
  fi

  # 4) 从备份恢复结构，再把真实 id 填进去（只动 id 行的值，行尾不碰）
  cp "$backup" "$cfg" || return 1
  local written_ok=0
  if [ -n "$_PY" ]; then
    if "$_PY" - "$cfg" "$found_id" <<'PYEOF'
import re, sys
path, new_id = sys.argv[1], sys.argv[2]
with open(path, "rb") as fh:
    raw = fh.read()
text = raw.decode("utf-8")
# 恢复上次中断后残留的临时注释段
text = re.sub(r"(?m)^# CDT_GUARD_OFF ", "", text)
new_text, n = re.subn(r'^([ \t]*id[ \t]*=[ \t]*)"[^"]*"', lambda m: m.group(1) + '"' + new_id + '"',
                      text, count=1, flags=re.M)
if n == 0:
    sys.exit(1)
with open(path, "wb") as fh:
    fh.write(new_text.encode("utf-8"))
PYEOF
    then
      written_ok=1
    fi
  elif [ -n "$_NODE" ]; then
    if "$_NODE" -e '
      const fs = require("fs");
      const [path, newId] = process.argv.slice(1);
      let text = fs.readFileSync(path, "utf8");
      text = text.replace(/^# CDT_GUARD_OFF /gm, "");
      let replaced = false;
      const next = text.replace(/^([ \t]*id[ \t]*=[ \t]*)"[^"]*"/m, (_m, p1) => {
        replaced = true;
        return p1 + "\"" + newId + "\"";
      });
      if (!replaced) process.exit(1);
      fs.writeFileSync(path, Buffer.from(next, "utf8"));
    ' "$cfg" "$found_id"; then
      written_ok=1
    fi
  fi
  if [ "$written_ok" -eq 1 ]; then
    [ -n "$quiet" ] || ok "存储编号已写入配置文件：$found_id"
    return 0
  fi
  [ -n "$quiet" ] || err "写配置文件失败，已从备份恢复。"
  cp "$backup" "$cfg"; rm -f "$backup"
  return 1
}

# ===========================================================================
# 查询当前认证账号的 Worker 与真实 workers.dev 子域。
# 不复用旧账号缓存、不根据邮箱猜地址；2=未部署，1=无法确认。
# ===========================================================================
probe_worker_url() {
  # 始终以当前登录账号的线上接口结果为准，绝不信任其他账号遗留的本地缓存
  preflight_use_local_node 2>/dev/null || true
  local name="" account="" token_out="" rc=0 node_bin=""
  node_bin="$(command -v node 2>/dev/null || true)"
  [ -n "$node_bin" ] || return 1

  if [ -f wrangler.toml ]; then
    # 仅在进入第一个 [表头] 之前读取顶层 name 与 account_id，避免误读子表里的同名字段
    name="$(awk '/^[[:space:]]*\[/{exit} /^[[:space:]]*name[[:space:]]*=/{if (match($0, /"[^"]*"/)) {print substr($0, RSTART+1, RLENGTH-2); exit}}' wrangler.toml 2>/dev/null || true)"
    account="${CLOUDFLARE_ACCOUNT_ID:-$(awk '/^[[:space:]]*\[/{exit} /^[[:space:]]*account_id[[:space:]]*=/{if (match($0, /"[^"]*"/)) {print substr($0, RSTART+1, RLENGTH-2); exit}}' wrangler.toml 2>/dev/null || true)}"
  else
    account="${CLOUDFLARE_ACCOUNT_ID:-}"
  fi
  token_out="$(cf_auth_run auth token --json 2>/dev/null)" || return 1
  printf '%s' "$token_out" | NODE_USE_ENV_PROXY=1 "$node_bin" src/probe-worker.mjs "${name:-cdt-guard}" "$account"
  rc=$?
  return "$rc"
}

# 取当前登录邮箱（自包含，供上面探测用；menu.sh 自己那份叫 logged_in_email）
kv_wrangler_whoami() {
  local WC
  WC="$(kv_wrangler)"
  [ -n "$WC" ] || return 1
  "$WC" whoami 2>/dev/null
}

# Authentication must not depend on a deployed Worker or a KV namespace.
cf_auth_run() (
  local wc cfg rc
  wc="$(kv_wrangler)"
  [ -n "$wc" ] || return 127
  cfg="$(mktemp "${TMPDIR:-/tmp}/cdt-auth-XXXXXX.toml")" || return 1
  trap 'rm -f "$cfg"' EXIT
  printf 'name = "cdt-guard-auth"\ncompatibility_date = "2024-11-01"\n' > "$cfg"
  "$wc" --config "$cfg" "$@"
  rc=$?
  return "$rc"
)

cf_is_logged_in() {
  local out
  out="$(cf_auth_run whoami 2>/dev/null)" || return 1
  # Older Wrangler returns exit code 0 even when unauthenticated.
  printf '%s' "$out" | grep -qiE 'You are logged in|loggedIn[[:space:]]*"?[[:space:]]*:[[:space:]]*true'
}
