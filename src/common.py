# -*- coding: utf-8 -*-
"""
阿里云 CDT 流量守护 - 公共工具库
================================
把「配置加载 / 日志 / 通知 / 阿里云接口封装」这些三个脚本都要用的东西收到一起，
避免像参考项目那样每个文件复制一份，改一处要改三处。
"""
import os
import re
import sys
import json
import math
import time
import logging
import tempfile
from logging.handlers import TimedRotatingFileHandler

# ----------------------------------------------------------------------------
# 目录与常量
# ----------------------------------------------------------------------------
BASE_DIR = os.environ.get('CDT_GUARD_DIR', '/opt/cdt-guard')
CONFIG_FILE = os.path.join(BASE_DIR, 'config.json')
STATE_FILE = os.path.join(BASE_DIR, 'state.json')
LOCK_FILE = os.path.join(BASE_DIR, 'guard.lock')
# 流量历史台账：巡检每轮追加一条，供周报统计使用
HISTORY_FILE = os.path.join(BASE_DIR, 'traffic_history.json')
# 台账最多保留多少天（超过自动裁掉，防止文件无限增长）
HISTORY_KEEP_DAYS = 60

# 通知冷却：同一事件 1 小时内不重复发送
NOTIFY_COOLDOWN = 3600
# 流量超标提醒：24 小时只发一次
OVERLIMIT_COOLDOWN = 86400
# 账单超支 / 余额过低：6 小时只发一次（避免每小时都骚扰）
MONEY_COOLDOWN = 21600
# 免费额度进度提醒：同一档位（80% / 95%）在 24 小时内只发一次
QUOTA_COOLDOWN = 86400

# 免费额度进度提醒的触发档位（百分比）
QUOTA_WARN_LEVELS = (80, 95)

# 余额过低默认阈值（账户货币单位，可在 config.json 里按实例覆盖）
DEFAULT_BALANCE_LIMIT = 10.0
# 本月账单超支默认阈值（0 表示不启用账单告警）
DEFAULT_BILL_LIMIT = 0.0

# 时区（阿里云接口返回的时间按此时区解析；默认东八区）
TIMEZONE_OFFSET_HOURS = 8


# ----------------------------------------------------------------------------
# 日志
# ----------------------------------------------------------------------------
def build_logger(name, log_file, stream=False):
    """返回一个按天切割、保留 7 天的日志器。控制台输出用于交互式排障。"""
    logger = logging.getLogger(name)
    logger.setLevel(logging.INFO)
    if logger.handlers:
        return logger

    fmt = logging.Formatter('%(asctime)s - %(levelname)s - %(message)s')
    file_handler = TimedRotatingFileHandler(
        log_file, when='D', interval=1, backupCount=7, encoding='utf-8'
    )
    file_handler.setFormatter(fmt)
    logger.addHandler(file_handler)

    if stream:
        console = logging.StreamHandler(sys.stdout)
        console.setFormatter(fmt)
        logger.addHandler(console)
    return logger


# ----------------------------------------------------------------------------
# 配置
# ----------------------------------------------------------------------------
def load_config(logger=None):
    """读取配置文件；不存在时给出人话提示并退出，而不是抛一堆堆栈。"""
    if not os.path.exists(CONFIG_FILE):
        msg = ('找不到配置文件 %s\n'
               '原因：监控尚未初始化。\n'
               '解决：重新运行 install.sh 完成初始化。' % CONFIG_FILE)
        if logger:
            logger.error(msg)
        else:
            print('[错误] ' + msg)
        sys.exit(1)
    with open(CONFIG_FILE, 'r', encoding='utf-8') as fp:
        return json.load(fp)


def _atomic_write_json(path, data, indent=2, mode=0o600):
    """以独占私有权限原子写入 JSON 文件，避免并发冲突、权限竞争窗口及半截文件。"""
    payload = json.dumps(data, ensure_ascii=False, indent=indent) + '\n'
    parent = os.path.dirname(os.path.abspath(path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(
        prefix='.' + os.path.basename(path) + '.',
        suffix='.tmp',
        dir=parent or '.',
    )
    try:
        try:
            os.chmod(tmp_path, mode)
        except OSError:
            pass
        with os.fdopen(fd, 'wb') as fp:
            fp.write(payload.encode('utf-8'))
            fp.flush()
            try:
                os.fsync(fp.fileno())
            except OSError:
                pass
        os.replace(tmp_path, path)
        try:
            os.chmod(path, mode)
        except OSError:
            pass
    except Exception:
        try:
            if os.path.exists(tmp_path):
                os.unlink(tmp_path)
        except OSError:
            pass
        raise


def save_config(config):
    """保存配置，并以 0600 权限原子落盘（内含密钥信息）。"""
    _atomic_write_json(CONFIG_FILE, config, indent=4, mode=0o600)


# ----------------------------------------------------------------------------
# 状态缓存（通知冷却 / 失败计数）
# ----------------------------------------------------------------------------
def load_state():
    if os.path.exists(STATE_FILE):
        try:
            with open(STATE_FILE, 'r', encoding='utf-8') as fp:
                return json.load(fp)
        except Exception:
            pass
    return {}


def save_state(state, logger=None):
    try:
        _atomic_write_json(STATE_FILE, state, indent=2, mode=0o600)
    except Exception as error:
        if logger:
            logger.error('保存状态文件失败: %s', redact(error))


def event_allowed(state, key, event, cooldown=NOTIFY_COOLDOWN):
    """判断某个事件是否已过冷却期，可以再次通知。"""
    last = state.get(key, {}).get(event, 0)
    return (time.time() - last) >= cooldown


def mark_event(state, key, event):
    state.setdefault(key, {})[event] = time.time()


def bump_counter(state, key, counter, step=1):
    info = state.setdefault(key, {})
    info[counter] = info.get(counter, 0) + step
    return info[counter]


def clear_counter(state, key, counter):
    state.setdefault(key, {}).pop(counter, None)


# ----------------------------------------------------------------------------
# 流量历史台账（周报数据源）
# ----------------------------------------------------------------------------
def append_traffic_history(instance_id, name, traffic_gb, logger=None):
    """记录一次流量快照，供周报统计使用。

    设计取舍：
        每次巡检（5 分钟）都追加一条会让文件膨胀得很快（一天 288 条 × 台数）。
        所以同一台机器**同一天只保留最新一条**，粒度按天 —— 周报看的是
        每日用量趋势，5 分钟级精度既没必要也浪费磁盘。

    文件格式：一个 JSON 数组，每项形如
        {"instance_id": "...", "name": "...", "date": "2026-10-10",
         "time": "14:35", "traffic_gb": 0.14}
    """
    if traffic_gb is None:
        return
    try:
        val = float(traffic_gb)
    except (TypeError, ValueError):
        return
    if not math.isfinite(val) or val < 0:
        return
    now = now_local()
    day = now.strftime('%Y-%m-%d')
    record = {
        'instance_id': instance_id,
        'name': name,
        'date': day,
        'time': now.strftime('%H:%M'),
        'traffic_gb': round(val, 4),
    }

    history = []
    if os.path.exists(HISTORY_FILE):
        try:
            with open(HISTORY_FILE, 'r', encoding='utf-8') as fp:
                history = json.load(fp)
            if not isinstance(history, list):
                history = []
        except Exception:
            history = []

    # 同一天同一台机器只留最新一条
    history = [item for item in history
               if not (item.get('instance_id') == instance_id
                       and item.get('date') == day)]
    history.append(record)

    # 裁掉过老的记录，防止文件无限增长
    import datetime
    cutoff = (now - datetime.timedelta(days=HISTORY_KEEP_DAYS)).strftime('%Y-%m-%d')
    history = [item for item in history if str(item.get('date', '')) >= cutoff]
    history.sort(key=lambda item: (str(item.get('date', '')), str(item.get('time', ''))))

    try:
        _atomic_write_json(HISTORY_FILE, history, indent=2, mode=0o600)
    except Exception as error:
        if logger:
            logger.error('写入流量台账失败: %s', redact(error))


# ----------------------------------------------------------------------------
# 文本安全处理
# ----------------------------------------------------------------------------
def sanitize(text):
    """实例名 / 报错信息里的特殊字符会让 Telegram 解析整条消息失败，统一清洗。"""
    text = str(text)
    for ch in ('_', '*', '`', '[', ']'):
        text = text.replace(ch, ' ')
    return text.strip()


_SECRET_KEYS = (
    'accesskeyid', 'accesskeysecret', 'access_token', 'clientsecret',
    'app_secret', 'appsecret', 'bot_token', 'signaturenonce', 'signature',
    'securitytoken', 'ststoken', 'authorization', 'credential',
)

# 电报接口路径里的机器人令牌：https://api.telegram.org/bot<数字>:<密钥>/... 或 /bot<数字>:<密钥>
_RE_TG_BOT_URL = re.compile(r'((?:https?://[^/\s]*)?/bot)\d+:[A-Za-z0-9_-]+')
# 常见请求头里的令牌值：Bearer <令牌> / QQBot <令牌>
_RE_AUTH_SCHEME = re.compile(r'(?i)\b(Bearer|QQBot)\s+[^\s,"\'\}\]]+')
# 键值形式的敏感凭据（支持查询串、请求头、JSON、字典，不跨字段匹配）
_RE_SECRET_KV = re.compile(
    r'(?i)(["\']?(?:' + '|'.join(_SECRET_KEYS)
    + r')["\']?\s*[:=]\s*)(["\']?)([^&\s,"\'\}\]\r\n]+)(\2)'
)
# 阿里云明文访问密钥编号（保留 6 位打码如 LTAI5t**** 不受影响）
_RE_ALIYUN_AK = re.compile(r'\bLTAI[A-Za-z0-9]{10,}\b')


def redact(text):
    """日志与外部报错里不能出现密钥，全量正则遮蔽后再输出。"""
    text = str(text)
    text = _RE_TG_BOT_URL.sub(r'\1[已隐藏]', text)
    text = _RE_AUTH_SCHEME.sub(r'\1 [已隐藏]', text)
    text = _RE_SECRET_KV.sub(r'\1\2[已隐藏]\4', text)
    text = _RE_ALIYUN_AK.sub('[已隐藏AK]', text)
    return text


# ----------------------------------------------------------------------------
# 时区
# ----------------------------------------------------------------------------
def now_local():
    """返回东八区的当前时间（阿里云控制台按东八区展示）。

    用 timezone-aware 写法而不是 datetime.utcnow()——
    后者在 Python 3.12 起已标记弃用，会在日志里刷一堆警告。
    """
    import datetime
    utc_now = datetime.datetime.now(datetime.timezone.utc)
    return (utc_now + datetime.timedelta(hours=TIMEZONE_OFFSET_HOURS)).replace(tzinfo=None)


def current_billing_cycle():
    """返回当前账期，形如 2026-10。"""
    return now_local().strftime('%Y-%m')
