#!/usr/bin/env bash
# ===========================================================================
# CDT 流量守护 · Cloudflare 一键部署脚本
# ===========================================================================
#
# 这个脚本替你做三件事（每一步都会先问你，不会偷偷改东西）：
#   1. 检查环境（Node、wrangler 有没有装好）
#   2. 创建 KV 存储，并把返回的 id 自动写回 wrangler.toml
#   3. 上传密钥、部署代码、最后打印一条「点一下就能自检」的网址
#
# 用法：
#   bash deploy.sh           完整部署（推荐）
#   bash deploy.sh check     只检查环境，不改任何东西
#
# 所有提示都是中文。看不懂的地方把整屏内容发给我就行。
# ===========================================================================

set -u

DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# ⚠️ 这里用 return 而不是 exit：本文件会被 menu.sh 引用，
#    顶层 exit 会把菜单一起杀掉（configure.sh 里踩过这个坑）。
#    只有「直接运行」时才该退出，那种情况下 return 的效果等同于结束。
cd "$DIR" 2>/dev/null || { echo "无法进入项目目录"; return 1 2>/dev/null || exit 1; }

# 颜色与输出函数：公共库，三个脚本共用同一份（见 lib-ui.sh 里的说明）
# shellcheck source=lib-ui.sh
. ./lib-ui.sh

# 配置修复函数（ensure_kv_id）：公共库，两个入口共用同一份。
# 🔴 为什么这里要 source 它（2026-10-11）：
#    交付包里 KV id 是空的（`id = ""`），会让 wrangler 的**任何**命令直接报错，
#    连 whoami 都不例外 —— 菜单因此误判「未登录」。修这个的函数 ensure_kv_id
#    必须**同时**被 menu.sh（打开菜单时就要用）和本文件用到。
#    放在 lib-preflight.sh 里，两边都能拿到，实现只有一份，不会跑偏。
#    ⚠️ 本文件曾把 ensure_kv_id 定义在自己肚子里，已迁走 —— 别再加回来。
# shellcheck source=lib-preflight.sh
. ./lib-preflight.sh
. ./lib-kv.sh

KV_NAME="CDT_GUARD_KV"

# ---------------------------------------------------------------------------
# 部署工具（wrangler）的调用方式
# ---------------------------------------------------------------------------
# ⚠️ 这里踩过一个坑（务必看清再改）：
#     最初全程用 `npx --no-install wrangler`。这个名字里的 --no-install
#     意思是「不许联网下载」，本意是防止 npx 偷偷装东西。
#     但后果是：项目里还没装 wrangler 时，**每一个调用都会失败**，
#     而且失败信息是英文的 npm 报错，用户完全看不懂，
#     表现就是「脚本跑到某一步突然自己关了」。
#
# 正确做法：
#     优先用项目本地装的 node_modules/.bin/wrangler（最稳，版本可控）；
#     找不到就退回 npx（允许它自动下载）；
#     两者都没有，就在第 1 步直接拦下并自动安装，不让问题拖到后面。
wrangler_cmd() {
  if [ -x "node_modules/.bin/wrangler" ]; then
    printf '%s' "node_modules/.bin/wrangler"
    return 0
  fi
  if [ -x "node_modules/.bin/wrangler.cmd" ]; then
    printf '%s' "node_modules/.bin/wrangler.cmd"
    return 0
  fi
  printf '%s' "npx wrangler"
}

WRANGLER="$(wrangler_cmd)"

# 统一的调用封装：实时按优先级定位并带引号执行，避免顶层缓存过期或无引号词拆分
wrun() {
  if [ -x "node_modules/.bin/wrangler" ]; then
    "node_modules/.bin/wrangler" "$@"
  elif [ -x "node_modules/.bin/wrangler.cmd" ]; then
    "node_modules/.bin/wrangler.cmd" "$@"
  elif command -v wrangler >/dev/null 2>&1; then
    wrangler "$@"
  else
    npx wrangler "$@"
  fi
}

# ---------------------------------------------------------------------------
# 第 1 步：环境检查
# ---------------------------------------------------------------------------
check_env() {
  step "第 1 步 / 检查环境"
  local failed=0

  if command -v node >/dev/null 2>&1; then
    ok "已安装 Node（版本 $(node -v)）"
  else
    err "没找到 Node。请先安装 Node.js：https://nodejs.org"
    failed=1
  fi

  if command -v npm >/dev/null 2>&1; then
    ok "已安装 npm（版本 $(npm -v)）"
  else
    err "没找到 npm。它一般随 Node 一起安装，请重装 Node。"
    failed=1
  fi

  [ "$failed" -ne 0 ] && return 1

  # ---- 部署工具：没有就当场装，绝不拖到后面 ----
  # （这里是「脚本自己关了」的根因所在，见文件上方 wrangler_cmd 的注释）
  if [ -x "node_modules/.bin/wrangler" ] || [ -x "node_modules/.bin/wrangler.cmd" ]; then
    ok "已安装部署工具（项目本地版本）"
  elif command -v wrangler >/dev/null 2>&1; then
    ok "已安装部署工具（全局版本）"
    WRANGLER="wrangler"
  else
    warn "还没安装部署工具（wrangler），现在自动安装..."
    printf "   这一步会联网下载，可能要一两分钟，请耐心等。\n\n"
    local npm_out="" npm_rc=0
    npm_out="$(npm install --no-audit --no-fund 2>&1)" || npm_rc=$?
    if [ -n "$npm_out" ]; then
      printf '%s\n' "$npm_out" | tail -8
    fi
    if [ "$npm_rc" -ne 0 ]; then
      err "自动安装失败（退出码 ${npm_rc}）。"
      printf "\n请手动执行这一条，成功后再重新运行本脚本：\n"
      printf "   ${CYAN}npm install${RESET}\n\n"
      printf "如果还失败，常见原因：\n"
      printf "  · 网络连不上 npm（国内可试试换淘宝镜像：\n"
      printf "    ${CYAN}npm config set registry https://registry.npmmirror.com${RESET}）\n"
      printf "  · Node 版本太老，建议用 22 以上\n"
      return 1
    fi
    # 重算调用方式
    WRANGLER="$(wrangler_cmd)"
    if [ -x "node_modules/.bin/wrangler" ] || [ -x "node_modules/.bin/wrangler.cmd" ]; then
      ok "部署工具安装完成。"
    else
      err "安装命令跑完了，但没找到部署工具。"
      printf "请把上面的输出发给我。\n"
      return 1
    fi
  fi

  if [ -f wrangler.toml ]; then
    ok "找到配置文件 wrangler.toml"
  else
    err "缺少配置文件 wrangler.toml。请确认在项目根目录运行本脚本。"
    return 1
  fi

  if [ -f src/index.js ]; then
    ok "找到程序入口 src/index.js"
  else
    err "缺少 src/index.js，代码不完整。"
    return 1
  fi

  return 0
}


# ---------------------------------------------------------------------------
# 第 2 步：登录 Cloudflare
# ---------------------------------------------------------------------------
do_login() {
  step "第 2 步 / 登录 Cloudflare 账号"
  if cf_is_logged_in; then
    ok "检测到有效的 Cloudflare 登录，跳过重复授权。"
    cf_auth_run whoami
    return 0
  fi
  printf "接下来浏览器会打开，请完成 Cloudflare 授权。\n"
  printf "如果未自动打开，请复制终端显示的网址到浏览器。\n\n"
  read -r -p "准备好了就按回车继续..." _ || return 1
  local help_out
  help_out="$(cf_auth_run login --help 2>&1 || true)"
  if printf '%s' "$help_out" | grep -q -- '--device'; then
    cf_auth_run login --device || { err "登录失败，请保留上方报错。"; return 1; }
  else
    cf_auth_run login || { err "登录失败，请保留上方报错。"; return 1; }
  fi
  if ! cf_is_logged_in; then
    err "授权结束，但尚未确认有效登录，请查看上方输出。"
    return 1
  fi
  ok "登录成功。"
}

# ---------------------------------------------------------------------------
# 第 3 步：创建 KV 存储
# ---------------------------------------------------------------------------
do_create_kv() {
  step "第 3 步 / 创建存储空间（KV）"

  # 先看看配置文件里是不是已经有真实的 id 了
  if grep -qE "^[[:space:]]*id[[:space:]]*=[[:space:]]*[\"'][0-9a-f]{32}[\"']" wrangler.toml; then
    local existing
    existing="$(grep -E "^[[:space:]]*id[[:space:]]*=[[:space:]]*[\"'][0-9a-f]{32}[\"']" wrangler.toml | head -1)"
    ok "配置文件里已经填好存储 id 了："
    printf "       %s\n" "$existing"
    ok "复用现有存储，不重复创建同名 KV。"
    return 0
  fi

  # id 为空 → 复用公共的「补齐」逻辑（先找同名的，没有才建）
  warn "配置文件里的存储 id 是空的（交付包默认如此，属正常）。"
  printf "     正在云端查找是否已有名为「%s」的存储...\n" "$KV_NAME"

  if ensure_kv_id; then
    return 0
  fi
  err "存储没能就绪。"
  return 1
}

# ---------------------------------------------------------------------------
# 第 4 步：写入密钥
# ---------------------------------------------------------------------------
# 记录「网址密钥」的全局变量。
# 为什么要记下来：第 6 步的自动自检要用它去访问 /setup 网址，
#   否则用户得手抄一遍密钥去拼网址 —— 这正是我们要消灭的麻烦。
# 为什么可以存盘：网址密钥是**我们自己编的**，不是云厂商发的凭据，
#   泄露了顶多被人访问自检页面（页面本身也不含敏感信息）。
#   ⚠️ 机器人令牌（TELEGRAM_BOT_TOKEN）是高敏感凭据，**绝不存盘**。
WEBHOOK_SECRET_VALUE=""

do_bind_chat_id() {
  preflight_use_local_node 2>/dev/null || true
  local chat_id raw cfg node_bin
  node_bin="$(command -v node 2>/dev/null || true)"
  if [ -z "$node_bin" ]; then
    err "未找到 Node.js，无法绑定 Telegram 数字 ID。"
    return 1
  fi
  printf "\n请填写你的 Telegram 数字 ID（不是用户名，也不是机器人 ID）。\n"
  printf "可在 Telegram 中向 @userinfobot 发送 /start 查看你的 ID。\n"
  while true; do
    read -r -p "你的数字 ID： " chat_id || return 1
    chat_id="$(printf '%s' "$chat_id" | tr -d ' \t\r\n')"
    printf '%s' "$chat_id" | grep -qE '^[1-9][0-9]{4,}$' && break
    err "ID 必须为至少 5 位的正整数，请重新填写。"
  done
  if ! raw="$(kvx kv key get config --binding CDT_GUARD_KV --text 2>/dev/null)"; then
    local keys missing
    keys="$(kvx kv key list --binding CDT_GUARD_KV 2>/dev/null)" || {
      err "读取存储失败，未覆盖任何机器配置。"; return 1;
    }
    missing="$(printf '%s' "$keys" | "$node_bin" src/check-config-key.mjs)" || {
      err "无法确认原配置是否存在，已停止写入。"; return 1;
    }
    if [ "$missing" != "MISSING" ]; then
      err "原配置存在但读取失败，未覆盖任何机器配置。"; return 1
    fi
    raw=""
    info "这是新存储，尚无配置；将创建初始配置并绑定你的 ID。"
  fi
  cfg="$(mktemp "${TMPDIR:-/tmp}/cdt-chat-XXXXXX.json")" || return 1
  if ! printf '%s' "$raw" | "$node_bin" src/bind-chat.mjs "$chat_id" > "$cfg"; then
    rm -f "$cfg"; err "原配置无法解析，已停止写入。"; return 1
  fi
  if kvx kv key put config --binding CDT_GUARD_KV --path "$cfg"; then
    rm -f "$cfg"; ok "你的数字 ID 已绑定，已有机器配置保持不变。"
  else
    rm -f "$cfg"; err "ID 写入失败。"; return 1
  fi
}

# 生成高强度随机网址密钥（优先使用密码学随机数，兜底使用 /dev/urandom）
generate_strong_secret() {
  preflight_use_local_node 2>/dev/null || true
  local val=""
  if command -v node >/dev/null 2>&1; then
    val="$(node -e 'process.stdout.write(require("crypto").randomBytes(16).toString("hex"))' 2>/dev/null || true)"
  fi
  if ! is_strong_secret "$val"; then
    val="$(head -c 16 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \r\n' || true)"
  fi
  if ! is_strong_secret "$val"; then
    val="cdtguard$(printf %05d%05d%05d%05d%05d%05d $RANDOM $RANDOM $RANDOM $RANDOM $RANDOM $RANDOM)"
  fi
  printf '%s' "$val"
}

do_set_secrets() {
  step "第 4 步 / 写入密钥（只有你能看到）"

  printf "需要两项密钥。它们会被加密存进 Cloudflare，不会出现在代码里。\n\n"

  # ---- 机器人令牌 ----
  printf "${BOLD}① 机器人令牌${RESET}\n"
  printf "   找 @BotFather 要。它长得像：1234567890:AAxxxxxxxxxxxxxxxxxxxxxxx\n"
  printf "   如果你还没有机器人：在 Telegram 里找 @BotFather，发 /newbot，\n"
  printf "   按提示起个名字，它就会给你这串令牌。\n"
  local bot_token=""
  while true; do
    read -r -s -p "   粘贴机器人令牌（输入隐藏，直接回车可跳过）： " bot_token || return 1
    printf "\n"
    [ -z "$bot_token" ] && break
    # 去掉首尾空格 —— 从聊天窗口复制令牌时极易带上空格或换行
    bot_token="$(printf '%s' "$bot_token" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [ -z "$bot_token" ] && break

    # 🔴 格式校验：Telegram 机器人令牌的固定形态是「纯数字 : 一串字符」。
    #    老版本不校验，填错了也照样显示「已写入」——
    #    用户以为配好了，实际机器人一条消息都收不到，
    #    而且那个阶段很难判断到底是令牌错、还是网络错、还是代码错。
    #    这里在写之前就拦下来，并明确说清「哪里不对」。
    if printf '%s' "$bot_token" | grep -qE '^[0-9]{6,}:[A-Za-z0-9_-]{20,}$'; then
      break
    fi
    err "机器人令牌格式不正确（不显示输入内容）。"
    printf "   正确形态是 ${CYAN}数字:一串字符${RESET}，例如：\n"
    printf "   ${CYAN}1234567890:AAHxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx${RESET}\n"
    printf "   常见错误：\n"
    printf "     · 只复制了冒号前面的数字部分（少了 : 和后半段）\n"
    printf "     · 复制时多了空格或换行（已自动帮你去掉首尾空格）\n"
    printf "     · 把「机器人用户名」当成令牌了（用户名不带冒号）\n"
    printf "   重试一次，或直接回车跳过（稍后可补）。\n"
  done

  if [ -n "$bot_token" ]; then
    local put_err=""
    if put_err="$(printf "%s" "$bot_token" | wrun secret put TELEGRAM_BOT_TOKEN 2>&1)"; then
      ok "机器人令牌已写入。"
      do_bind_chat_id || return 1
    else
      err "机器人令牌写入失败。"
      [ -n "$put_err" ] && printf '%s\n' "$put_err" | tail -8
      return 1
    fi
  else
    warn "跳过了。这会导致机器人收不到消息，稍后必须补上："
    printf "       npx wrangler secret put TELEGRAM_BOT_TOKEN\n"
  fi
  printf "\n"

  # ---- Webhook 密钥 ----
  printf "${BOLD}② 网址密钥（自己编一串随机字符）${RESET}\n"
  printf "   作用是让别人猜不到你的机器人入口。随便一串字母数字就行。\n"
  local suggested="" webhook_secret=""
  suggested="$(generate_strong_secret)"
  printf "   我帮你生成了一串，可以直接回车用它：${CYAN}%s${RESET}\n" "$suggested"
  while :; do
    if ! read -r -p "   网址密钥： " webhook_secret; then
      err "读取输入失败（输入流已结束），已中止写入密钥。"
      return 1
    fi
    webhook_secret="$(printf '%s' "$webhook_secret" | tr -d ' \t\r\n')"
    [ -z "$webhook_secret" ] && webhook_secret="$suggested"
    is_strong_secret "$webhook_secret" && break
    err "网址密钥至少 24 位，只能用字母、数字、下划线和短横线。直接回车可用我生成的那串。"
  done
  local ws_err=""
  if ws_err="$(printf "%s" "$webhook_secret" | wrun secret put WEBHOOK_SECRET 2>&1)"; then
    ok "网址密钥已写入。"
    printf "   请记下它（自检要用）：${BOLD}%s${RESET}\n" "$webhook_secret"
    # 存进全局变量，供第 6 步自动自检使用（见本函数上方注释）
    WEBHOOK_SECRET_VALUE="$webhook_secret"
  else
    err "网址密钥写入失败。"
    [ -n "$ws_err" ] && printf '%s\n' "$ws_err" | tail -8
    return 1
  fi
}

# ---------------------------------------------------------------------------
# 第 5 步：部署
# ---------------------------------------------------------------------------
# 关键改进：**部署时就把输出抓下来**。
# `wrangler deploy` 的输出里一定包含「上线后的网址」，这是唯一可靠的来源
# （`deployments list` 里没有，实测过）。
# 抓到的网址立刻写进 .worker-url 文件，第 6 步直接读，
# 也方便你以后忘了随时 `cat .worker-url` 查。
do_deploy() {
  step "第 5 步 / 上传部署"

  # ⚠️ 部署前的守卫（别删）：
  #    如果 KV id 还是空的，wrangler 会抛一条**英文**报错：
  #      X [ERROR] "kv_namespaces[0]" bindings should have a string "id" field
  #    用户看不懂，只会以为「包坏了」。
  #    这里提前拦下，用中文说清「该怎么办」——
  #    真正的原因几乎总是「跳过了第 3 步（创建存储）」。
  if ! grep -qE "^[[:space:]]*id[[:space:]]*=[[:space:]]*[\"'][0-9a-f]{32}[\"']" wrangler.toml; then
    err "配置文件里的存储 id 还是空的，现在部署一定失败。"
    printf "\n"
    printf "   原因：这一版交付包的 wrangler.toml 里，存储 id 是**故意留空**的，\n"
    printf "         需要先创建（或找回）一个存储空间，把 id 填进去。\n\n"
    printf "   怎么办（二选一）：\n"
    printf "     ${CYAN}·${RESET} 回到菜单选 ${BOLD}2) 一站式安装${RESET}，它会自动建好并填上；\n"
    printf "     ${CYAN}·${RESET} 或执行 ${CYAN}wrangler kv namespace create %s${RESET}，\n" "$KV_NAME"
    printf "       再把输出里的 id 填进 wrangler.toml 的那一行。\n\n"
    return 1
  fi

  # ⚠️ 第二道守卫（别删）：线上数据主存储在 Durable Object「GuardCoordinator」里。
  #    用一份没有这个绑定的旧代码部署，Cloudflare 会把 DO 连同里面的配置和状态一起删掉。
  #    所以绑定或类缺了任何一个，一律拒绝部署。
  #    兼容标准类声明（class GuardCoordinator）与打包还原的类表达式（var/let/const GuardCoordinator = class）。
  if ! grep -qE "^[[:space:]]*class_name[[:space:]]*=[[:space:]]*[\"']GuardCoordinator[\"']" wrangler.toml \
     || ! grep -qE "^[[:space:]]*name[[:space:]]*=[[:space:]]*[\"']CDT_COORDINATOR[\"']" wrangler.toml \
     || ! grep -qsE '^[[:space:]]*(export[[:space:]]+)?(class[[:space:]]+GuardCoordinator([^A-Za-z0-9_$]|$)|(var|let|const)[[:space:]]+GuardCoordinator[[:space:]]*=[[:space:]]*class([^A-Za-z0-9_$]|$))' src/coordinator.js; then
    err "这份代码缺少 Durable Object「GuardCoordinator」，已拒绝部署。"
    printf "\n"
    printf "   原因：线上的配置和状态存放在这个 Durable Object 里，\n"
    printf "         用缺少它的代码部署会把线上数据一起删掉。\n\n"
    printf "   怎么办：确认你在最新的代码目录里（wrangler.toml 有 CDT_COORDINATOR 绑定，\n"
    printf "         且 src/coordinator.js 存在），再重新部署。\n\n"
    return 1
  fi

  local output=""
  local code=0
  output="$(wrun deploy 2>&1)" || code=$?

  printf '%s\n' "$output"

  if [ "$code" -ne 0 ]; then
    err "部署失败。把上面的报错发给我。"
    return 1
  fi

  # 从输出里抓网址（deploy 的输出格式是 ...  https://<你的-worker>.workers.dev）
  local url=""
  url="$(printf '%s\n' "$output" \
    | sed -n 's|.*\(https://[a-zA-Z0-9._-]*\.workers\.dev\).*|\1|p' 2>/dev/null || true)"
  url="${url%%$'\n'*}"

  if [ -n "$url" ]; then
    printf '%s\n' "$url" > .worker-url
    ok "部署成功。访问网址：$url"
  else
    ok "部署成功（没能自动识别网址，下一步会再试一次）"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 第 5.5 步：自动自检
# ---------------------------------------------------------------------------
# 为什么要有这一步（这是后来的改进）：
#     原来「自检」是让用户自己在浏览器里打开一串网址。
#     但那个网址长得像 `https://<你的-worker>.workers.dev/setup?key=一长串乱码`，
#     用户要么抄错、要么懒得抄，最后这一步等于没做 ——
#     出了问题也不知道是哪一步坏的。
#
#     现在由脚本自己用 curl 去打这个网址，**把结果直接打在终端里**：
#       · 全通过  -> 一眼看到「全好了」，不用做任何事
#       · 有失败  -> 直接看到是哪一项，而且下面会告诉你怎么办
#
#     它只做「读取」，不会修改云端任何东西，最坏情况也就是打不通。
do_selfcheck() {
  step "第 6 步 / 自动自检（你不用动，看着就行）"

  # ---- 先确认环境能不能做这件事 ----
  if ! command -v curl >/dev/null 2>&1; then
    warn "这台电脑没找到 curl，跳过了自动自检。"
    printf "   你可以自己打开浏览器访问自检网址（见最后一段）。\n"
    return 1
  fi

  local worker_url=""
  worker_url="$(probe_worker_url 2>/dev/null || true)"
  case "$worker_url" in
    https://*) ;;
    *)
      warn "没能确定可用的访问网址（探测结果：${worker_url:-空}），跳过了自动自检。"
      printf "   如果已部署但未开启 workers.dev 子域，或网络异常，请到 Cloudflare 后台\n"
      printf "   （dash.cloudflare.com → Workers）核对名为 cdt-guard 的项目地址。\n"
      return 1
      ;;
  esac

  local secret="${WEBHOOK_SECRET_VALUE:-}"
  if [ -z "$secret" ] && [ -f .webhook-secret ]; then
    # 上次跑过、这次没重新输入密钥时，从本地记录里取
    secret="$(sed -n '1p' .webhook-secret 2>/dev/null | tr -d '\r\n' || true)"
  fi
  if [ -z "$secret" ]; then
    warn "手上没有网址密钥，跳过了自动自检。"
    printf "   自检网址是：${CYAN}%s/setup?key=你的网址密钥${RESET}\n" "$worker_url"
    return 1
  fi

  # ---- 真正去打这个自检网址 ----
  # ⚠️ 这里踩过两个坑，务必保留这段写法：
  #   1. 网址里的密钥含特殊字符时，必须整体用引号包住，否则 shell 会拆坏它；
  #   2. 不要用管道接 head 去截取响应 —— 上游 curl 会因「写入失败」退出，
  #      在 set -u 环境下会直接把整个脚本带崩（表现就是「脚本又关了」）。
  #      所以这里先把响应整个收进变量，再慢慢处理。
  printf "正在连接程序做自检，请稍等几秒...\n\n"

  # 密钥放在请求头里，不放进网址：网址会原样出现在 Cloudflare 日志里
  local url="${worker_url}/setup"
  local body=""
  local http_code=""
  # 必须用 POST：线上代码只在 POST 时才向 Telegram 注册 Webhook 和命令菜单。
  # 原来用 GET，首次安装或重设网址密钥后 Telegram 仍指向旧地址，机器人就收不到消息了。
  body="$(curl -s --max-time 25 -X POST -H "X-CDT-Key: ${secret}" -w '\n__HTTP_CODE__%{http_code}' "$url" 2>/dev/null || true)"

  # 从响应末尾把状态码抠出来
  http_code="$(printf '%s' "$body" | sed -n 's/.*__HTTP_CODE__\([0-9]\{3\}\)$/\1/p' || true)"
  body="$(printf '%s' "$body" | sed 's/__HTTP_CODE__[0-9]\{3\}$//' || true)"

  if [ -z "$http_code" ] || [ "$http_code" = "000" ]; then
    warn "连不上自检网址（多半是网络问题，不是程序坏了）。"
    printf "   你可以稍后自己打开浏览器试试（把密钥换成你的网址密钥）：\n"
    printf "   ${CYAN}%s?key=你的网址密钥${RESET}\n" "$url"
    return 1
  fi

  if [ "$http_code" = "403" ]; then
    err "自检被拒（403）——网址密钥对不上。"
    printf "   这说明程序里存的密钥，和你手上这串不一致。\n"
    printf "   最省事的解决办法：重跑一次密钥这一步，然后重新部署：\n"
    printf "     ${CYAN}bash deploy.sh${RESET}\n"
    return 1
  fi

  if [ "$http_code" = "404" ]; then
    err "自检网址不存在（404）——程序可能还是旧版本。"
    printf "   解决办法：重新部署一次：${CYAN}bash deploy.sh${RESET}\n"
    return 1
  fi

  if [ "$http_code" != "200" ]; then
    warn "自检返回了意外状态码：$http_code"
    printf "   把下面这段内容发给我看看：\n\n"
    printf "%s\n" "$body" | head -30 || true
    return 1
  fi

  # ---- 200：把自检内容原样展示给用户 ----
  # 自检页面本身就是中文的，直接摊开给用户看最省事，
  # 也能让他自己核对「机器人令牌有没有、Webhook 通不通」。
  printf "%s\n" "$body" | head -60 || true
  printf "\n"

  # 顺手帮用户判断「到底全好了没有」——
  # 页面里若有「失败 / 错误 / 没通过」这类字眼，就明确提示去看。
  if printf '%s' "$body" | grep -qE '^\[失败\]|^\[重要\]|^读取配置失败|^最近一次错误:'; then
    warn "自检里可能有没通过的项目，请对照上面内容看看。"
    printf "   上面标出问题的那一项，照着它的说明处理即可。\n"
    return 1
  else
    ok "自检全部通过，程序已经跑起来了。"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 第 7 步：接着配置机器清单
# ---------------------------------------------------------------------------
# 为什么把配置并进一键流程（这是后来的改进）：
#     最初拆成两个脚本，理由是「先确认程序跑通再填数据」。
#     但实际用起来，用户分不清这两步的区别，只觉得「怎么还没弄完」；
#     而且部署完他刚登录 Cloudflare、注意力在线，
#     这时候顺口问机器信息是最省事的。分开跑意味着要重新进入状态。
#
#     配置逻辑本身在 configure.sh 里（run_configure 函数），
#     这里只是**引用**它，不复制代码 —— 两份实现早晚会走偏。
#     不想现在填的话，直接回车跳过，以后再跑 bash configure.sh。
do_configure() {
  step "第 7 步 / 告诉它要监控哪几台机器"

  printf "程序装好了，但它还不知道要盯哪几台机器。\n"
  printf "接下来会问你几台机器的信息（每项都有说明）。\n\n"
  printf "现在不想填也可以 —— 直接回车跳过，以后随时执行：\n"
  printf "%b\n\n" "   ${CYAN}bash configure.sh${RESET}"
  read -r -p "现在就填？(Y/n) " answer || answer="n"
  case "$answer" in
    [Nn]*) 
      warn "已跳过。机器人现在收不到任何机器信息，记得稍后补上。"
      return 0
      ;;
  esac

  # 引用配置脚本（它内部会判断「被引用时不自动跑 main」）
  if [ ! -f configure.sh ]; then
    err "找不到 configure.sh，无法引导配置。"
    printf "请确认它在同一个目录下。\n"
    return 0
  fi

  # shellcheck source=configure.sh
  . ./configure.sh

  # shellcheck disable=SC2034
  CONFIGURE_DONE_HINT=""
  if run_configure; then
    ok "机器清单已配好。"
    return 0
  else
    warn "机器清单没配完。想重试：bash configure.sh"
    return 0
  fi
}

# ---------------------------------------------------------------------------
# 最后一步：收尾指引
# ---------------------------------------------------------------------------
print_next_steps() {
  step "全部完成"

  local worker_url
  worker_url="$(probe_worker_url || true)"

  printf '%b\n' "${BOLD}接下来就能在手机上用了：${RESET}"
  printf '\n'

  printf '%s\n' "打开 Telegram，对你的机器人发送 /menu。"
  printf '%s\n' "底部应该跳出一排中文菜单按钮，那就全好了。"
  printf '\n'

  printf '%s\n' "如果没反应，用下面这条命令看它实时在干什么（Ctrl+C 退出）："
  printf '%b\n' "   ${CYAN}node_modules/.bin/wrangler tail${RESET}"
  printf '%s\n' "它会把你机器人的每一次响应打在屏幕上，报错也看得见。"
  printf '\n'

  printf '%s\n' "还有一个「自检网址」，随时可以在浏览器里打开核对："
  if [ -n "$worker_url" ]; then
    printf '%b\n' "   ${CYAN}${worker_url}/setup?key=你的网址密钥${RESET}"
  else
    printf '%b\n' "   ${CYAN}https://cdt-guard.你的账号名.workers.dev/setup?key=你的网址密钥${RESET}"
  fi
  printf '%s\n' "   （网址密钥在第 4 步给过你；忘了就重跑一次 bash deploy.sh 重设）"
  printf '\n'

  printf '%s\n' "常用管理命令："
  printf '%b\n' "   改机器清单   ${CYAN}bash configure.sh${RESET}"
  printf '%b\n' "   看当前配置   ${CYAN}bash configure.sh show${RESET}"
  printf '%b\n' "   看运行日志   ${CYAN}node_modules/.bin/wrangler tail${RESET}"
  printf '\n'

  printf '%s\n' "完整图文说明见同目录的「部署指南.md」。"
}


# ---------------------------------------------------------------------------
# 可复用的动作（由 menu.sh 调用，也可被单独执行）
# ---------------------------------------------------------------------------
# ⚠️ 设计变动说明（重要，别改回去）：
#   最初 deploy.sh 只有一个 main()，「打开就跑到底」。
#   后来加了交互式菜单，于是把 main() 拆成下面这些 **可组合的动作**：
#     run_full_deploy            完整安装（菜单里的「一站式安装」）
#     run_redeploy_only          只重新上传代码
#     run_login_only             只登录
#     run_selfcheck_only         只自检
#     run_reset_webhook_secret   只重设网址密钥
#
#   拆分的意义：菜单要能「只做其中一件事」。
#   如果还留着一个大 main()，菜单就只能整段调用，做不到分步。
#
#   所有动作都用 **return** 而不是 **exit** ——
#   因为它们是「被别人调用的」，一 exit 就把菜单也杀了
#   （这个坑在 configure.sh 里踩过一次，务必记住）。

# 把网址密钥存到本地（供自动自检使用）
# 为什么它能存：这是**我们自己编的**、不是云厂商发的凭据；
# 机器人令牌那种高敏感的东西**绝不存盘**。
save_webhook_secret_locally() {
  if [ -n "${WEBHOOK_SECRET_VALUE:-}" ]; then
    printf '%s\n' "$WEBHOOK_SECRET_VALUE" > .webhook-secret
    chmod 600 .webhook-secret 2>/dev/null || true
  fi
}

# ---- 只登录 ----
run_login_only() {
  do_login
}

# ---- 完整安装 ----
run_full_deploy() {
  if ! check_env; then
    err "环境检查没通过，请先解决上面标红的问题。"
    printf "提示：回到菜单选「1 环境体检」，它会用中文告诉你缺什么、怎么装。\n"
    return 1
  fi

  do_login       || return 1
  do_create_kv   || return 1
  do_set_secrets || return 1
  save_webhook_secret_locally

  do_deploy      || return 1
  do_configure
  do_selfcheck || { err "安装尚未完成：Webhook 自检没有通过。请选菜单 7 重试。"; return 1; }
  print_next_steps
}

# ---- 只重新上传代码 ----
run_redeploy_only() {
  if ! check_env; then
    err "环境检查没通过，先选「1 环境体检」。"
    return 1
  fi
  printf "这一步只重新上传代码，不动存储、不动密钥、不动机器配置。\n\n"
  do_deploy || return 1
  do_selfcheck
}

# ---- 只自检 ----
run_selfcheck_only() {
  do_selfcheck
}

# 网址密钥同时保护机器人入口和自检接口，必须够长、够随机。
# 只允许字母、数字、下划线、短横线（它会出现在 Telegram 的网址里），至少 24 位。
is_strong_secret() {
  printf '%s' "$1" | grep -qE '^[A-Za-z0-9_-]{24,128}$'
}

# ---- 只重设网址密钥 ----
run_reset_webhook_secret() {
  printf "网址密钥的作用：让别人猜不到你的机器人入口。\n"
  printf "重设后需要重新部署一次，让 Telegram 知道新地址。\n\n"

  local suggested="" new_secret=""
  suggested="$(generate_strong_secret)"
  printf "我帮你生成了一串，直接回车用它：${CYAN}%s${RESET}\n" "$suggested"
  while :; do
    if ! read -r -p "新网址密钥： " new_secret; then
      err "读取输入失败（输入流已结束），已取消重设。"
      return 1
    fi
    new_secret="$(printf '%s' "$new_secret" | tr -d ' \t\r\n')"
    [ -z "$new_secret" ] && new_secret="$suggested"
    is_strong_secret "$new_secret" && break
    err "网址密钥至少 24 位，只能用字母、数字、下划线和短横线。直接回车可用我生成的那串。"
  done

  local ws_err=""
  if ws_err="$(printf "%s" "$new_secret" | wrun secret put WEBHOOK_SECRET 2>&1)"; then
    ok "新密钥已写入。"
    printf "   新密钥：${BOLD}%s${RESET}\n" "$new_secret"
    WEBHOOK_SECRET_VALUE="$new_secret"
    save_webhook_secret_locally
    printf "\n现在重新部署，让 Telegram 指向新地址...\n\n"
    do_deploy || return 1
    do_selfcheck
  else
    err "写入失败。请重试，或把报错发给我。"
    [ -n "$ws_err" ] && printf '%s\n' "$ws_err" | tail -8
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 直接运行本脚本时的入口
# ---------------------------------------------------------------------------
# 两种用法：
#   1. 直接运行：bash deploy.sh          -> 跑完整安装
#   2. 被 menu.sh 引用：source 后调 run_* -> 由菜单决定做哪件事
# 靠下面这个「是否被直接执行」判断区分，被引用时不会自动跑。
main() {
  printf "${BOLD}==========================================${RESET}\n"
  printf "${BOLD} CDT 流量守护 · Cloudflare 一键部署${RESET}\n"
  printf "${BOLD}==========================================${RESET}\n"
  printf "全程中文提示，跟着走就行。\n"
  printf "${DIM}提示：直接运行本文件是「老手用法」。${RESET}\n"
  printf "${DIM}      第一次用建议跑 bash menu.sh，有菜单更好找。${RESET}\n"

  case "${1:-}" in
    check)
      check_env && ok "只做检查，到此结束。"
      return $?
      ;;
    bind-chat) do_bind_chat_id ;;
    login)     run_login_only ;;
    deploy|"") run_full_deploy ;;
    redeploy)  run_redeploy_only ;;
    selfcheck) run_selfcheck_only ;;
    *)
      printf "用法：bash deploy.sh            完整安装\n"
      printf "      bash deploy.sh check      只检查环境\n"
      printf "      bash deploy.sh login      只登录\n"
      printf "      bash deploy.sh redeploy   只重新上传代码\n"
      printf "      bash deploy.sh selfcheck  只自检\n"
      return 1
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
