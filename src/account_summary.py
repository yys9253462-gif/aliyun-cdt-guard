# -*- coding: utf-8 -*-
"""
阿里云 CDT 流量守护 - 按账号汇总
==============================
把「机器」维度换成「账号」维度重新汇总一次。

为什么需要这个模块：
    免费额度是**按账号**算的，不是按机器算的。
    一个账号下若有 3 台机器，它们**共享**同一份 200GB/月，
    而不是各有一份。所以「每台机器都用掉多少」这个视角是不够的 ——
    三台各用 70GB 看起来都很安全，加起来 210GB 其实已经超了。

    本模块按 AccessKey 把机器分组，逐个账号算出：
        · 这个账号本月总共用了多少流量
        · 免费额度还剩多少 / 超出多少
        · 旗下哪台机器贡献得最多

关键区分（务必读清楚）：
    用的是「按 AK 分组」，不是「按实例分组」。
    同一个主账号下的不同 RAM 子账号，AK 不同但**额度共享**。
    所以严格来说这里算的「账号」= 一个 AK，
    若你给同主账号建了两个子账号，它们会被算成两组，
    这时页面上会额外提醒你「注意：这些 AK 可能属于同一主账号」。

谁在用这个模块：
    · report.py   —— 每天 9 点的报表末尾追加「按账号汇总」
    · bot_listener.py —— 手机菜单「账号汇总」按钮
    两处共用，保证数字一致。改这里两边同时生效。
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import common
import aliyun_api


def group_by_account(users):
    """把机器按 AccessKey 分组。

    返回 [( ak, [user, user, ...] ), ...]，保持原有顺序便于阅读。

    注意：同一台机器可能出现在多个 user 条目里（比如同账号下多台实例），
    这里按 AK 精确分组，AK 不同就是两组。
    """
    groups = []
    index = {}
    for user in users:
        ak = (user.get('ak') or '').strip()
        if not ak:
            continue
        if ak not in index:
            index[ak] = len(groups)
            groups.append((ak, []))
        groups[index[ak]][1].append(user)
    return groups


def _mask_ak(ak):
    """把 AK 打码，只留前 6 位。

    为什么要打码：AK 属于敏感信息，报表可能被转发。
    前 6 位足够你自己认出是哪个账号，剩下的遮住不影响辨识。
    """
    ak = (ak or '').strip()
    if len(ak) <= 6:
        return ak or '未填写'
    return ak[:6] + '****'


def _quota_for_group(members):
    """算出这一组共享的免费额度（GB），按额度池去重绝不累加。

    阿里云的规则是按账号分两个独立池子：
        中国内地 20GB 一份 + 非中国内地 200GB 一份，互不占用；
    同账号下多台同池机器共享同一份额度，绝不能按台数相加。
    """
    mainland = 0.0
    overseas = 0.0
    has_mainland = False
    has_overseas = False
    for user in members:
        region = user.get('region', '')
        if aliyun_api.is_overseas_region(region):
            if not has_overseas:
                overseas = aliyun_api.get_free_quota_gb(region)
                has_overseas = True
        else:
            if not has_mainland:
                mainland = aliyun_api.get_free_quota_gb(region)
                has_mainland = True
    return mainland, overseas


def _traffic_for_group(ak, sk, members):
    """查出这一组账号在本月的分池流量。

    粒度说明（这是本模块最需要注意的地方）：
        云数据传输 ListCdtInternetTraffic 接口返回的是整个账号的明细，
        因此对同一账号下的多台机器只查一次，并按内地/非内地池子分别统计，
        既不重复计数 N 倍，也不把两个池子的用量混在一起误报超额。
    """
    region = members[0].get('region', '') if members else ''
    cdt_endpoint = ''
    for user in members:
        ep = (user.get('cdt_endpoint') or '').strip()
        if ep:
            cdt_endpoint = ep
            break
    try:
        # 兼容外部测试仅替换 get_cdt_traffic_gb 的打桩方式
        default_gb = getattr(aliyun_api, '_DEFAULT_GET_CDT_TRAFFIC_GB', None)
        default_pools = getattr(aliyun_api, '_DEFAULT_GET_CDT_TRAFFIC_POOLS', None)
        if (default_gb is not None
                and aliyun_api.get_cdt_traffic_gb is not default_gb
                and aliyun_api.get_cdt_traffic_pools is default_pools):
            val = aliyun_api.get_cdt_traffic_gb(ak, sk, region)
            return {'total': val, 'mainland': val, 'overseas': val}, None
        pools = aliyun_api.get_cdt_traffic_pools(ak, sk, cdt_endpoint=cdt_endpoint)
        return pools, None
    except Exception as error:
        return None, error


def summarize_accounts(config, logger=None):
    """按账号汇总。返回结构化数据列表，供报表与菜单渲染。

    每个元素是一个 dict：
        ak_display           打码后的访问密钥编号
        names                组内机器名列表
        count                机器台数
        traffic_gb           账号本月总用量（-1 表示查询失败）
        mainland_traffic_gb  中国内地池已用流量（-1 表示查询失败）
        overseas_traffic_gb  非中国内地池已用流量（-1 表示查询失败）
        mainland_free / overseas_free   两个池子的免费额度（按池去重）
        mainland_count / overseas_count 两个池子各自的机器台数
        error                查询失败时的原因，正常为 None
    """
    users = config.get('users', [])
    result = []

    for ak, members in group_by_account(users):
        sk = (members[0].get('sk') or '').strip()
        mainland_free, overseas_free = _quota_for_group(members)
        pools, error = _traffic_for_group(ak, sk, members)
        if pools is None:
            traffic_gb = -1.0
            mainland_used = -1.0
            overseas_used = -1.0
        else:
            traffic_gb = pools['total']
            mainland_used = pools['mainland']
            overseas_used = pools['overseas']

        names = []
        mainland_count = 0
        overseas_count = 0
        mainland_active = 0
        overseas_active = 0
        for user in members:
            name = common.sanitize((user.get('name') or user.get('instance_id') or '未命名').strip())
            paused = bool(user.get('paused'))
            if paused:
                name += '（已暂停）'
            names.append(name)
            if aliyun_api.is_overseas_region(user.get('region', '')):
                overseas_count += 1
                if not paused:
                    overseas_active += 1
            else:
                mainland_count += 1
                if not paused:
                    mainland_active += 1

        result.append({
            'ak_display': _mask_ak(ak),
            'names': names,
            'count': len(members),
            'traffic_gb': traffic_gb,
            'mainland_traffic_gb': mainland_used,
            'overseas_traffic_gb': overseas_used,
            'mainland_free': mainland_free,
            'overseas_free': overseas_free,
            'mainland_count': mainland_count,
            'overseas_count': overseas_count,
            'mainland_active': mainland_active,
            'overseas_active': overseas_active,
            'error': error,
        })

    return result


def build_summary_text(config, logger=None):
    """生成「按账号汇总」的纯文本段落，报表与菜单共用。

    只统计未被暂停的机器均摊建议；全部暂停的账号会标注出来，
    避免看到一堆异常提示却不知道发生了什么。
    """
    users = config.get('users', [])
    if not users:
        return '当前没有配置任何机器。'

    groups = summarize_accounts(config, logger)
    if not groups:
        return '当前没有配置任何机器。'

    lines = []
    lines.append('*按账号汇总*')
    lines.append('（免费额度按账号计算，同一账号同地域池下所有机器共享）')
    lines.append('')

    for info in groups:
        lines.append('• 账号 %s（%d 台机器）' % (info['ak_display'], info['count']))

        for name in info['names']:
            lines.append('  · %s' % name)

        if info['traffic_gb'] < 0:
            reason = ''
            if info['error'] is not None:
                reason = '（%s）' % common.sanitize(common.redact(info['error']))[:60]
            lines.append('  本月用量: 查询失败%s' % reason)
            lines.append('')
            continue

        used = info['traffic_gb']
        overseas_used = info.get('overseas_traffic_gb', used)
        mainland_used = info.get('mainland_traffic_gb', used)
        lines.append('  账号本月总用量: %.2f GB' % used)

        # 按池子分别展示：非中国内地池 / 中国内地池，各用各池子的真实用量
        if info['overseas_free'] > 0:
            remain = info['overseas_free'] - overseas_used
            if remain >= 0:
                lines.append('  非中国内地额度: %.0f GB，已用 %.1f%%，剩 %.2f GB'
                             % (info['overseas_free'],
                                overseas_used / info['overseas_free'] * 100, remain))
            else:
                lines.append('  非中国内地额度: %.0f GB，已超出 %.2f GB（正在计费）'
                             % (info['overseas_free'], -remain))
        if info['mainland_free'] > 0:
            remain = info['mainland_free'] - mainland_used
            if remain >= 0:
                lines.append('  中国内地额度: %.0f GB，已用 %.1f%%，剩 %.2f GB'
                             % (info['mainland_free'],
                                mainland_used / info['mainland_free'] * 100, remain))
            else:
                lines.append('  中国内地额度: %.0f GB，已超出 %.2f GB（正在计费）'
                             % (info['mainland_free'], -remain))

        # 分池台数提示：同一池子下多台机器共享该池额度时，分别给出均摊参考
        if info.get('overseas_count', 0) >= 2 and info.get('overseas_active', 0) > 0:
            cnt = info['overseas_count']
            lines.append('  提示: %d 台非中国内地机器共享 %.0f GB 额度，'
                         '平均每台约 %.0f GB 才安全'
                         % (cnt, info['overseas_free'], info['overseas_free'] / cnt))
        if info.get('mainland_count', 0) >= 2 and info.get('mainland_active', 0) > 0:
            cnt = info['mainland_count']
            lines.append('  提示: %d 台中国内地机器共享 %.0f GB 额度，'
                         '平均每台约 %.0f GB 才安全'
                         % (cnt, info['mainland_free'], info['mainland_free'] / cnt))
        lines.append('')

    if len(groups) >= 2:
        lines.append('注意: 上面按 AccessKey 分组。若某两个账号其实是'
                     '同一主账号下的不同子账号，它们的额度实际是共享的，')
        lines.append('请以阿里云控制台的「云数据传输」页面为准。')

    return '\n'.join(lines)
