#!/usr/bin/env bash
# ===========================================================================
# KV 远端/本地 兼容层（wrangler 3.x / 4.x 通用）
# ===========================================================================
#
# 🔴 这个文件的由来（2026-10-11 用户实测定位的重大真凶）：
#
#   用户反馈：「我 cloudflare 已经配置了机器了，为什么还识别成没配」。
#   菜单状态栏显示「监控配置：还没配机器」，但云端 KV 里 config 明明有
#   一台机器（直接查得到）。
#
#   根因：**wrangler 4.x 把 KV 命令的默认作用域从「云端」改成了「本地」。**
#     · wrangler 3.x：`kv key get` 默认操作**云端**；要本地得显式 `--local`。
#     · wrangler 4.x：`kv key get` 默认操作**本地模拟存储**；要云端必须显式
#                      `--remote`（而且 `--local` 这个参数已被删除）。
#
#   项目里所有 KV 命令**都没写 --remote**，在 3.x 下是对的，
#   在 4.x 下就**全部打到了本地空存储**：读 config 得到「Value not found」，
#   于是菜单判定「还没配机器」。**不报错、不崩溃，静默错判** ——
#   这正是最危险的一类 bug。
#
#   更迷惑的是：「Worker 已部署」那一行**不受影响**（它靠访问网址判断，
#   不碰 KV），所以状态栏出现「已部署 + 还没配机器」这种自相矛盾的组合，
#   用户完全看不出是 wrangler 版本问题。
#
# 修法：所有 KV 的 **key 操作**统一走 kv_run，它会自动探测当前 wrangler
#       认不认 `--remote`：
#         · 认（4.x）  → 自动补上 --remote，确保操作云端
#         · 不认（3.x）→ 不加（3.x 默认就是云端）
#
# ⚠️ 注意：`kv namespace list` **不要**走 kv_run！
#    它没有「本地模拟版本」，不加 --remote 本来就对；加了反而报
#    「Unknown argument: remote」。所以只有 `kv key *` 系列才需要这层。
#
# 这个文件被 menu.sh / configure.sh / deploy.sh 共同引用，
# 保证「实现只有一份」，以后 wrangler 5.x 再改默认值，只改这里。
# ===========================================================================

# 探测当前 wrangler 是否需要显式 `--remote` 才能操作云端。
# 输出："set" = 需要加；"" = 不需要。
# 结论在当前进程内按实际可执行路径缓存（KV_REMOTE_PROBED / KV_REMOTE_CACHE_KEY），
# 避免反复启动子进程，同时在未安装 wrangler 或切换 wrangler 时不会误用旧缓存。
KV_REMOTE_FLAG=""
KV_REMOTE_PROBED=""
KV_REMOTE_CACHE_KEY=""

# 查找可用的 wrangler 命令路径
_kv_resolve_wrangler() {
  if declare -F kv_wrangler >/dev/null 2>&1; then
    kv_wrangler
  elif [ -x "node_modules/.bin/wrangler" ]; then
    printf '%s' "node_modules/.bin/wrangler"
  elif [ -x "node_modules/.bin/wrangler.cmd" ]; then
    printf '%s' "node_modules/.bin/wrangler.cmd"
  elif command -v wrangler >/dev/null 2>&1; then
    printf '%s' "wrangler"
  else
    printf '%s' ""
  fi
}

# 在当前 shell 中执行探测并写入缓存变量（不放进命令替换子 shell，确保缓存生效）
_kv_probe_remote() {
  local WC="${1:-}"
  if [ -z "$WC" ]; then
    WC="$(_kv_resolve_wrangler)"
  fi
  if [ -z "$WC" ]; then
    # 尚未找到 wrangler 时绝不写入缓存，防止稍后安装完 wrangler 4.x 后漏加 --remote
    KV_REMOTE_FLAG=""
    return 0
  fi

  local resolved=""
  resolved="$(command -v "$WC" 2>/dev/null || printf '%s' "$WC")"
  if [ "$KV_REMOTE_PROBED" = "1" ] && [ "$KV_REMOTE_CACHE_KEY" = "$resolved" ]; then
    return 0
  fi

  local help_out=""
  # 用 --help 探测（不产生网络请求、不读任何数据，最安全）
  help_out="$("$WC" kv key get --help 2>&1 || true)"
  if printf '%s' "$help_out" | grep -qE -- '--remote'; then
    KV_REMOTE_FLAG="set"
  else
    KV_REMOTE_FLAG=""
  fi
  KV_REMOTE_PROBED="1"
  KV_REMOTE_CACHE_KEY="$resolved"
}

kv_remote_flag() {
  _kv_probe_remote "${1:-}"
  printf '%s' "$KV_REMOTE_FLAG"
}

# 统一的 KV key 操作入口。
# 用法：kv_run <wrangler可执行文件> <kv 子命令...>
# 例：  kv_run "node_modules/.bin/wrangler" kv key get config --binding X --text
#
# 只给 **kv key *** 系列用（见文件头说明）。
kv_run() {
  local WC="$1"; shift
  _kv_probe_remote "$WC"

  # 调用方已经显式传了作用域参数时，不重复追加
  local arg has_scope=0
  for arg in "$@"; do
    case "$arg" in
      --remote|--local|--remote=*|--local=*) has_scope=1; break ;;
    esac
  done

  if [ "$has_scope" -eq 0 ] && [ "$KV_REMOTE_FLAG" = "set" ]; then
    "$WC" "$@" --remote
  else
    "$WC" "$@"
  fi
}

# 直接在当前目录跑（自动找 wrangler），省去调用方自己解析路径。
# 用法：kvx kv key get config --binding CDT_GUARD_KV --text
kvx() {
  local WC=""
  WC="$(_kv_resolve_wrangler)"
  if [ -z "$WC" ]; then
    return 127
  fi
  kv_run "$WC" "$@"
}

# 严格确认云端 KV 中 config 键是否真的不存在（区分「真未配置」与「网络/鉴权/读取失败」）。
# 仅当 `kv key list` 成功且 `src/check-config-key.mjs` 明确判定 MISSING 时返回 0；
# 其他任何情况（列表失败、缺少工具、解析异常、键已存在）一律返回 1，绝不把读取失败谎报为不存在。
kv_confirm_config_missing() {
  local node_bin="${1:-}"
  if [ -z "$node_bin" ]; then
    node_bin="$(command -v node 2>/dev/null || true)"
  fi
  [ -n "$node_bin" ] || return 1
  [ -f "src/check-config-key.mjs" ] || return 1

  local keys="" status=""
  keys="$(kvx kv key list --binding CDT_GUARD_KV 2>/dev/null)" || return 1
  status="$(printf '%s' "$keys" | "$node_bin" src/check-config-key.mjs 2>/dev/null)" || return 1
  [ "$status" = "MISSING" ]
}
