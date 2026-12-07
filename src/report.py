# -*- coding: utf-8 -*-
"""
阿里云 CDT 流量守护 - 每日报表
============================
每天早上 9 点发送，逐台汇总：状态 / 公网 IP / 规格 / 流量占用 / 本月账单 / 账户余额。
同一账号下多台实例的余额只查一次，避免重复请求浪费额度。
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import common
import aliyun_api
import account_summary
from notifier import send_report

LOG = common.build_logger('cdt_report', os.path.join(common.BASE_DIR, 'report.log'), stream=True)


def _traffic_line(traffic_gb, quota):
    if traffic_gb < 0:
        return '查询失败', 0.0
    percent = (traffic_gb / quota * 100) if quota > 0 else 0.0
    return '%.2f GB (阈值的 %.1f%%)' % (traffic_gb, percent), percent


def _free_quota_line(traffic_gb, region):
    """生成「免费额度」提示行 —— 让老大清楚距离开始收费还有多少。"""
    if traffic_gb < 0:
        return None, ''
    free_gb = aliyun_api.get_free_quota_gb(region)
    area = '非中国内地' if aliyun_api.is_overseas_region(region) else '中国内地'
    remain = free_gb - traffic_gb
    if remain >= 0:
        tip = '免费额度剩 %.2f GB' % remain
        return '  免费额度: %.0f GB/月（%s）→ %s' % (free_gb, area, tip), 'ok'
    return ('  免费额度: %.0f GB/月（%s）→ 已超出 %.2f GB，超出部分开始计费'
            % (free_gb, area, -remain)), 'over'


def _money(amount, currency, default_symbol='$'):
    if amount is None or amount < 0:
        return '查询失败'
    symbol = {'CNY': '\u00a5', 'USD': '$'}.get(currency, default_symbol)
    return '%s%.2f' % (symbol, amount)


_STATUS_CN = {
    'Running': '运行中',
    'Stopped': '已停止',
    'Starting': '启动中',
    'Stopping': '停止中',
    'NotFound': '未找到实例',
    'QueryFailed': '查询失败',
    'Unknown': '未知',
}


def _query_traffic_cached(ak, sk, region, cdt_endpoint, traffic_cache):
    """查询指定地域所属额度池流量，同账号复用分池缓存，减少重复请求。"""
    default_gb = getattr(aliyun_api, '_DEFAULT_GET_CDT_TRAFFIC_GB', None)
    default_pools = getattr(aliyun_api, '_DEFAULT_GET_CDT_TRAFFIC_POOLS', None)
    if (default_gb is not None
            and aliyun_api.get_cdt_traffic_gb is not default_gb
            and aliyun_api.get_cdt_traffic_pools is default_pools):
        if cdt_endpoint:
            return aliyun_api.get_cdt_traffic_gb(ak, sk, region, cdt_endpoint=cdt_endpoint)
        return aliyun_api.get_cdt_traffic_gb(ak, sk, region)

    cache_key = (ak, cdt_endpoint)
    if cache_key not in traffic_cache:
        traffic_cache[cache_key] = aliyun_api.get_cdt_traffic_pools(
            ak, sk, cdt_endpoint=cdt_endpoint)
    pools = traffic_cache[cache_key]
    return pools['overseas'] if aliyun_api.is_overseas_region(region) else pools['mainland']


def build_report(config):
    users = config.get('users', [])
    lines = ['[阿里云 CDT 流量守护 - 每日报表]', '日期: %s' % common.now_local().strftime('%Y-%m-%d'), '']

    if not users:
        lines.append('当前没有配置任何机器。')
        return '\n'.join(lines)

    balance_cache = {}
    traffic_cache = {}

    for user in users:
        name = (user.get('name') or '').strip() or user.get('instance_id', '未命名')
        instance_id = (user.get('instance_id') or '').strip()
        region = (user.get('region') or '').strip()
        resource_group = (user.get('resgroup') or '').strip()
        bill_endpoint = (user.get('bill_endpoint') or '').strip()
        cdt_endpoint = (user.get('cdt_endpoint') or '').strip()
        quota = float(user.get('traffic_limit', 180))

        if user.get('paused'):
            lines.append('• %s\n  监控: 已暂停' % common.sanitize(name))
            lines.append('')
            continue

        ak = (user.get('ak') or '').strip()
        sk = (user.get('sk') or '').strip()

        # 1. 流量（同账号复用分池缓存）
        try:
            traffic_gb = _query_traffic_cached(ak, sk, region, cdt_endpoint, traffic_cache)
        except Exception as error:
            LOG.warning('[%s] 流量查询失败: %s', name, common.redact(error))
            traffic_gb = -1

        # 2. 实例详情
        try:
            detail = aliyun_api.get_instance_detail(ak, sk, region, instance_id, resource_group)
        except Exception as error:
            LOG.warning('[%s] 实例详情查询失败: %s', name, common.redact(error))
            detail = {'status': 'QueryFailed', 'ip': '查询失败', 'spec': '查询失败'}

        # 3. 本月账单
        try:
            bill_amount, bill_currency = aliyun_api.get_instance_bill(
                ak, sk, region, instance_id, bill_endpoint)
        except Exception as error:
            LOG.warning('[%s] 账单查询失败: %s', name, common.redact(error))
            bill_amount, bill_currency = -1, ''

        # 4. 账户余额（同 AK + 端点复用缓存）
        bal_key = (ak, bill_endpoint)
        if bal_key not in balance_cache:
            try:
                balance_cache[bal_key] = aliyun_api.get_account_balance(
                    ak, sk, region, bill_endpoint)
            except Exception as error:
                LOG.warning('[%s] 余额查询失败: %s', name, common.redact(error))
                balance_cache[bal_key] = (None, None)
        balance_amount, balance_currency = balance_cache[bal_key]

        traffic_str, percent = _traffic_line(traffic_gb, quota)

        if traffic_gb < 0:
            verdict = '流量查询异常'
        elif traffic_gb >= quota:
            verdict = '流量已超标，已止损'
        elif percent >= 80:
            verdict = '流量接近阈值，注意'
        else:
            verdict = '正常'

        raw_status = detail.get('status', 'Unknown')
        status_cn = _STATUS_CN.get(raw_status, raw_status or '未知')
        spec_display = detail.get('spec') or '未知'
        if spec_display == 'N/A':
            spec_display = '查询失败'
        ip_display = detail.get('ip') or '未知'
        if ip_display == 'N/A':
            ip_display = '查询失败'

        lines.append('• %s (%s)' % (common.sanitize(name), spec_display))
        lines.append('  状态: %s' % status_cn)
        lines.append('  公网IP: %s' % ip_display)
        lines.append('  流量: %s / 阈值 %.0fGB' % (traffic_str, quota))
        free_line, free_state = _free_quota_line(traffic_gb, region)
        if free_line:
            lines.append(free_line)
        lines.append('  本月账单: %s' % _money(bill_amount, bill_currency, user.get('currency', '$')))
        lines.append('  账户余额: %s' % _money(balance_amount, balance_currency, user.get('currency', '$')))
        lines.append('  评价: %s' % verdict)
        lines.append('')

    # 说明：本版装在被监控的机器自己身上，机器关机后脚本也停了，无法自动开机。
    lines.append('提示: 流量达到阈值会自动关机止损（关机后需手动开机，')
    lines.append('      或用 Cloudflare 版实现自动复活）。')

    # 按账号汇总：多账号或同账号下存在多台机器共享额度时附带总账
    groups = account_summary.group_by_account(users)
    if len(groups) >= 2 or any(len(members) >= 2 for _, members in groups):
        lines.append('')
        lines.append('-' * 30)
        lines.append('')
        lines.append(account_summary.build_summary_text(config, LOG))

    return '\n'.join(lines)


def main():
    config = common.load_config(LOG)
    message = build_report(config)
    LOG.info('报表内容:\n%s', message)
    send_report(config, message, LOG)


if __name__ == '__main__':
    main()
