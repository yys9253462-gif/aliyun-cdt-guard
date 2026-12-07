#!/usr/bin/env bash
# 部署守卫自检（不联网）：缺少 Durable Object 时必须拒绝部署
# ===========================================================================
# 线上数据主存储在 DO「GuardCoordinator」里。用缺少它的旧代码部署，
# Cloudflare 会把 DO 和里面的配置、状态一起删掉。这里钉死 do_deploy 的守卫。
set -u

DIR="$(cd "$(dirname "$0")/.." && pwd)"
pass=0
fail=0
ok()  { pass=$((pass + 1)); echo "  ✅ $1"; }
bad() { fail=$((fail + 1)); echo "  ❌ $1"; }

# 在临时目录里用假的 wrangler.toml / src 跑 do_deploy，wrun 打桩成「记录被调用」
run_case() {
  local toml="$1" with_src="$2" src_body="${3:-export class GuardCoordinator {}}"
  local tmp
  tmp="$(mktemp -d)"
  cp "$DIR"/deploy.sh "$DIR"/lib-*.sh "$tmp"/
  mkdir -p "$tmp/src"
  printf '%s\n' "$toml" > "$tmp/wrangler.toml"
  if [ "$with_src" = "yes" ]; then
    printf '%s\n' "$src_body" > "$tmp/src/coordinator.js"
  fi
  # deploy.sh 用 $0 定位自己的目录，所以要在临时目录里用 bash -c 加载它
  (
    cd "$tmp" || exit 99
    bash -c '. ./deploy.sh >/dev/null 2>&1
      wrun() { echo WRUN_CALLED > ./called; echo "https://x.workers.dev"; return 0; }
      do_deploy >/dev/null 2>&1'
  )
  local code=$?
  local called=no
  [ -f "$tmp/called" ] && called=yes
  rm -rf "$tmp"
  echo "$code $called"
}

# 直接使用仓库真实的 wrangler.toml（仅填入假 KV id）与真实 src/coordinator.js 验证，避免测试假绿
run_real_repo_case() {
  local tmp
  tmp="$(mktemp -d)"
  cp "$DIR"/deploy.sh "$DIR"/lib-*.sh "$tmp"/
  mkdir -p "$tmp/src"
  cp "$DIR/src/coordinator.js" "$tmp/src/coordinator.js"
  # 模拟第 3 步填好 KV id，同时保留原文件行尾（含 CRLF）
  sed -E 's|^([[:space:]]*id[[:space:]]*=[[:space:]]*)"[^"]*"|\1"0123456789abcdef0123456789abcdef"|' "$DIR/wrangler.toml" > "$tmp/wrangler.toml"
  (
    cd "$tmp" || exit 99
    bash -c '. ./deploy.sh >/dev/null 2>&1
      wrun() { echo WRUN_CALLED > ./called; echo "https://x.workers.dev"; return 0; }
      do_deploy >/dev/null 2>&1'
  )
  local code=$?
  local called=no
  [ -f "$tmp/called" ] && called=yes
  rm -rf "$tmp"
  echo "$code $called"
}

KV='id = "0123456789abcdef0123456789abcdef"'
DO='[[durable_objects.bindings]]
name = "CDT_COORDINATOR"
class_name = "GuardCoordinator"'

echo "--- 1. 缺少 DO 绑定：拒绝部署 ---"
read -r code called <<< "$(run_case "$KV" yes)"
[ "$code" != "0" ] && ok "返回失败（退出码 $code）" || bad "竟然返回成功"
[ "$called" = "no" ] && ok "没有调用 wrangler deploy" || bad "调用了 wrangler deploy"

echo "--- 2. 有绑定但缺 src/coordinator.js：拒绝部署 ---"
read -r code called <<< "$(run_case "$KV
$DO" no)"
[ "$code" != "0" ] && ok "返回失败（退出码 $code）" || bad "竟然返回成功"
[ "$called" = "no" ] && ok "没有调用 wrangler deploy" || bad "调用了 wrangler deploy"

echo "--- 3. 绑定与标准类声明都在：放行 ---"
read -r code called <<< "$(run_case "$KV
$DO" yes 'export class GuardCoordinator {}')"
[ "$called" = "yes" ] && ok "通过守卫并调用了 wrangler deploy" || bad "被误拦（退出码 $code）"

echo "--- 4. 打包还原风格的 var 类表达式：放行 ---"
read -r code called <<< "$(run_case "$KV
$DO" yes 'var GuardCoordinator = class {};')"
[ "$called" = "yes" ] && ok "打包还原类表达式通过守卫" || bad "打包还原类表达式被误拦（退出码 $code）"

echo "--- 5. 类被注释掉或类名不精确匹配：拒绝部署 ---"
read -r code called <<< "$(run_case "$KV
$DO" yes '// class GuardCoordinator {}')"
[ "$code" != "0" ] && [ "$called" = "no" ] && ok "注释掉的类被正确拦截" || bad "注释掉的类竟然放行（退出码 $code）"
read -r code called <<< "$(run_case "$KV
$DO" yes 'class GuardCoordinatorV2 {}')"
[ "$code" != "0" ] && [ "$called" = "no" ] && ok "同名变体类被正确拦截" || bad "同名变体类竟然放行（退出码 $code）"

echo "--- 6. 仓库真实 wrangler.toml 与 src/coordinator.js：放行 ---"
read -r code called <<< "$(run_real_repo_case)"
[ "$code" = "0" ] && [ "$called" = "yes" ] && ok "真实源码与配置通过守卫并放行部署" || bad "真实源码与配置被误拦（退出码 $code）"

echo "--- 7. 守卫不使用非标准 \\s 正则（兼容 macOS/BSD grep） ---"
if grep -nF '\s' "$DIR/deploy.sh" >/dev/null 2>&1; then
  bad "deploy.sh 仍残留 \\s 正则写法"
else
  ok "deploy.sh 未残留非标准 \\s 正则"
fi

echo ""
echo "部署守卫自检：通过 $pass 项，失败 $fail 项"
[ "$fail" -eq 0 ]
