#!/bin/sh
# ==============================================================================
# 阿里云 CDT 流量守护 - 卸载脚本
# ==============================================================================
# 做什么：停止定时任务、停止机器人服务与残留进程、删除程序与配置。
# ==============================================================================

set -u

if [ -t 1 ]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; NC=''
fi
WORK_DIR="${CDT_GUARD_DIR:-/opt/cdt-guard}"

if [ "$WORK_DIR" = "/opt/cdt-guard" ] && [ "$(id -u)" -ne 0 ]; then
    printf '%b[错误]%b 请用 root 权限运行卸载脚本（输入 sudo -i 后再执行）。\n' "$RED" "$NC" >&2
    exit 1
fi

# 精确停止指定脚本路径的进程（先核验进程号文件，再校验 /proc 命令行，严禁模糊强杀）
stop_script_process() {
    target="$1"
    pid_file=""
    for pid_file in "/run/cdt-bot.pid" "${WORK_DIR}/bot.pid"; do
        if [ -f "$pid_file" ]; then
            pid="$(tr -dc '0-9' < "$pid_file" 2>/dev/null || true)"
            if [ -n "$pid" ] && [ "$pid" != "$$" ] && [ "$pid" != "${PPID:-0}" ] && [ -r "/proc/${pid}/cmdline" ]; then
                cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
                case " $cmdline " in
                    *" ${target} "*) kill -TERM "$pid" 2>/dev/null || true ;;
                esac
            fi
        fi
    done
    for proc_dir in /proc/[0-9]*; do
        [ -r "${proc_dir}/cmdline" ] || continue
        pid="${proc_dir#/proc/}"
        [ "$pid" = "$$" ] || [ "$pid" = "${PPID:-0}" ] && continue
        cmdline="$(tr '\0' ' ' < "${proc_dir}/cmdline" 2>/dev/null || true)"
        case " $cmdline " in
            *" ${target} "*) kill -TERM "$pid" 2>/dev/null || true ;;
        esac
    done
}

printf '%b即将卸载 CDT 流量守护。%b\n' "$YELLOW" "$NC"
printf '将会删除：\n'
printf '  - 每 5 分钟的巡检定时任务\n'
printf '  - 每天 9:00 的报表定时任务\n'
printf '  - Telegram 机器人常驻服务\n'
printf '  - 程序目录 %s\n\n' "${WORK_DIR}"
printf '确认卸载吗？(y/n): '
if ! read -r answer; then
    printf '\n已取消。\n'
    exit 0
fi
if [ "$answer" != "y" ] && [ "$answer" != "Y" ]; then
    printf '已取消。\n'
    exit 0
fi

# 1. 清理定时任务
if command -v crontab >/dev/null 2>&1; then
    cron_tmp="$(mktemp 2>/dev/null || true)"
    if [ -n "$cron_tmp" ]; then
        if crontab -l >/dev/null 2>&1; then
            crontab -l 2>/dev/null | grep -v "cdt-guard" > "$cron_tmp" || true
            crontab "$cron_tmp" 2>/dev/null || true
        fi
        rm -f "$cron_tmp"
        printf '%b[完成]%b 定时任务已清除\n' "$GREEN" "$NC"
    fi
fi

# 2. 停止并移除机器人常驻服务
if command -v systemctl >/dev/null 2>&1 && [ -f /etc/systemd/system/cdt-bot.service ]; then
    systemctl stop cdt-bot 2>/dev/null || true
    systemctl disable cdt-bot 2>/dev/null || true
    rm -f /etc/systemd/system/cdt-bot.service
    systemctl daemon-reload 2>/dev/null || true
    printf '%b[完成]%b 机器人服务已移除（systemd）\n' "$GREEN" "$NC"
elif command -v rc-service >/dev/null 2>&1 && [ -f /etc/init.d/cdt-bot ]; then
    rc-service cdt-bot stop 2>/dev/null || true
    rc-update del cdt-bot default 2>/dev/null || true
    rm -f /etc/init.d/cdt-bot
    printf '%b[完成]%b 机器人服务已移除（OpenRC）\n' "$GREEN" "$NC"
fi

# 3. 精确停掉可能残留的本程序进程
stop_script_process "${WORK_DIR}/guard.py"
stop_script_process "${WORK_DIR}/report.py"
stop_script_process "${WORK_DIR}/bot_listener.py"

# 4. 删除程序目录
if [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
    printf '%b[完成]%b 程序目录已删除\n' "$GREEN" "$NC"
fi

printf '\n%b卸载完成。%b\n' "$GREEN" "$NC"
printf '提示：你的阿里云 RAM 子账号仍然存在，如需彻底清理，\n'
printf '      请登录阿里云控制台手动删除该 RAM 用户及其 AccessKey。\n'
