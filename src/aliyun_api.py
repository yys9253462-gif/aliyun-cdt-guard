# -*- coding: utf-8 -*-
"""
阿里云 CDT 流量守护 - 阿里云接口封装
===================================
把 SDK 的调用、重试、IPv4 强制、SNI 补丁这些脏活统一收拢到这里。
业务脚本只调用几个语义化函数，不直接碰 SDK。
"""
import json
import socket
import time
import warnings

warnings.filterwarnings('ignore')

# ---------------------------------------------------------------------------
# 环境级补丁：必须在导入 SDK 之前完成
# ---------------------------------------------------------------------------
# 补丁 1：部分海外节点 IPv6 路由黑洞，强制只走 IPv4，避免请求永久挂起
_original_getaddrinfo = socket.getaddrinfo


def _getaddrinfo_ipv4_only(host, port, family=0, type=0, proto=0, flags=0):
    results = _original_getaddrinfo(host, port, family, type, proto, flags)
    ipv4 = [item for item in results if item[0] == socket.AF_INET]
    return ipv4 if ipv4 else results


socket.getaddrinfo = _getaddrinfo_ipv4_only

_SDK_IMPORT_ERROR = None
try:
    from aliyunsdkcore.client import AcsClient                                                  # noqa: E402
    from aliyunsdkcore.request import CommonRequest                                             # noqa: E402
    from aliyunsdkecs.request.v20140526.StartInstanceRequest import StartInstanceRequest        # noqa: E402
    from aliyunsdkecs.request.v20140526.StopInstanceRequest import StopInstanceRequest          # noqa: E402
    from aliyunsdkecs.request.v20140526.RebootInstanceRequest import RebootInstanceRequest      # noqa: E402
    from aliyunsdkecs.request.v20140526.DescribeInstancesRequest import DescribeInstancesRequest  # noqa: E402
except ImportError as _sdk_err:
    # 允许在未安装阿里云开发套件的离线环境中导入纯计算函数（如免费额度与地域判断）
    _SDK_IMPORT_ERROR = _sdk_err
    AcsClient = None
    CommonRequest = None
    StartInstanceRequest = None
    StopInstanceRequest = None
    RebootInstanceRequest = None
    DescribeInstancesRequest = None

# 补丁 2：Python 3.12 下 urllib3 会丢失 SNI，导致部分节点 TLS 握手被拒
try:
    from aliyunsdkcore.vendored.requests.packages.urllib3.util import ssl_
    ssl_.HAS_SNI = True
except Exception:
    pass

from common import redact  # noqa: E402

# 云数据传输（CDT）流量接口固定走杭州接入点，某些海外地域直连会卡死
CDT_ENDPOINT = 'cdt.aliyuncs.com'
CDT_VERSION = '2021-08-13'
CDT_REGION = 'cn-hangzhou'
CDT_PAGE_SIZE = 100
CDT_MAX_PAGES = 20

# 财务接口双端点（国内站 / 国际站）
BSS_ENDPOINTS = ('business.aliyuncs.com', 'business.ap-southeast-1.aliyuncs.com')
BSS_VERSION = '2017-12-14'

CONNECT_TIMEOUT_MS = 5000
READ_TIMEOUT_MS = 15000
RETRY_TIMES = 3
RETRY_DELAY = 2


class ApiError(Exception):
    """业务层可读的接口错误，保留原因供日志与告警展示。"""


def _ensure_sdk():
    """真正发起阿里云网络请求前检查开发套件是否已安装。"""
    if AcsClient is None or CommonRequest is None:
        raise ApiError(
            '未安装阿里云开发套件（aliyun-python-sdk-core / aliyun-python-sdk-ecs）：%s'
            % (_SDK_IMPORT_ERROR or '缺少依赖')
        )


def _ecs_endpoint(region):
    """构造云服务器（ECS）地域专属接入点，避免新开地域落回全局节点报错。"""
    rid = (region or '').strip()
    return ('ecs.%s.aliyuncs.com' % rid) if rid else ''


def _apply_ecs_endpoint(request, region):
    """为云服务器请求对象显式绑定地域专属端点。"""
    endpoint = _ecs_endpoint(region)
    if endpoint and hasattr(request, 'set_endpoint'):
        request.set_endpoint(endpoint)


def _parse_json(raw, action):
    """安全解析接口响应 JSON，畸形响应统一转为 ApiError。"""
    try:
        text = raw.decode('utf-8') if isinstance(raw, (bytes, bytearray)) else str(raw)
        data = json.loads(text)
    except Exception as error:
        raise ApiError('%s 响应解析失败: %s' % (action, redact(error)))
    if not isinstance(data, dict):
        raise ApiError('%s 响应结构异常（非对象）' % action)
    return data


def build_client(ak, sk, region):
    _ensure_sdk()
    return AcsClient(ak, sk, region)


def _do(client, request, retries=RETRY_TIMES):
    """统一重试：只对瞬态错误重试，业务错误直接抛出。"""
    last_error = None
    for attempt in range(1, retries + 1):
        try:
            return client.do_action_with_exception(request)
        except Exception as error:
            last_error = error
            if not _is_transient(error) or attempt >= retries:
                break
            time.sleep(RETRY_DELAY)
    raise ApiError(redact(last_error))


_TRANSIENT_MARKERS = (
    'connecttimeout', 'connect timeout', 'readtimeout', 'read timed out',
    'remote disconnected', 'remotedisconnected', 'ssl', 'max retries exceeded',
    'maxretryerror', 'connection aborted', 'connection reset', 'connection refused',
    'broken pipe', 'incomplete read', 'newconnectionerror', 'timed out',
    'throttling', 'serviceunavailable', 'service unavailable',
    'internalerror', 'internal error', 'requesttimeout',
    'http status 500', 'http status 502', 'http status 503', 'http status 504',
)


def _is_transient(error):
    """识别被 SDK 层层包装过的网络类错误。"""
    pending, seen = [error], set()
    while pending:
        current = pending.pop()
        if not isinstance(current, BaseException) or id(current) in seen:
            continue
        seen.add(id(current))
        if isinstance(current, (ConnectionError, TimeoutError)):
            return True
        if any(marker in str(current).lower() for marker in _TRANSIENT_MARKERS):
            return True
        for attr in ('__cause__', '__context__', 'reason', 'original_error'):
            cause = getattr(current, attr, None)
            if isinstance(cause, BaseException):
                pending.append(cause)
    return False


def _common_request(domain, version, action, params=None):
    _ensure_sdk()
    request = CommonRequest()
    request.set_domain(domain)
    request.set_version(version)
    request.set_action_name(action)
    request.set_method('POST')
    request.set_protocol_type('https')
    request.set_connect_timeout(CONNECT_TIMEOUT_MS)
    request.set_read_timeout(READ_TIMEOUT_MS)
    for key, value in (params or {}).items():
        request.add_query_param(key, value)
    return request


# ---------------------------------------------------------------------------
# 业务接口
# ---------------------------------------------------------------------------
def _fetch_cdt_traffic_raw(ak, sk, cdt_endpoint=''):
    """分页拉全当月云数据传输（CDT）明细并按额度池拆分字节数。

    说明：
        1) 单页最多 100 条并自动翻页，避免明细超出一页时静默低估流量；
        2) 每条明细按 BusinessRegionId 归入中国内地（20GB 池）或非中国内地（200GB 池）；
        3) 缺失地域字段的明细同时计入两个池子（总字节仅计一次），宁可早关绝不漏关。
    """
    endpoint = (cdt_endpoint or '').strip() or CDT_ENDPOINT
    client = build_client(ak, sk, CDT_REGION)

    total_bytes = 0
    mainland_bytes = 0
    overseas_bytes = 0
    tier_max_bytes = 0

    for page_num in range(1, CDT_MAX_PAGES + 1):
        params = {
            'PageSize': str(CDT_PAGE_SIZE),
            'PageNumber': str(page_num),
        }
        request = _common_request(endpoint, CDT_VERSION, 'ListCdtInternetTraffic', params)
        raw = _do(client, request)
        data = _parse_json(raw, '查询云数据传输流量')
        details = data.get('TrafficDetails') or []

        for item in details:
            traffic = item.get('Traffic') or 0
            total_bytes += traffic
            rid = (item.get('BusinessRegionId') or '').strip()
            if not rid:
                mainland_bytes += traffic
                overseas_bytes += traffic
            elif is_overseas_region(rid):
                overseas_bytes += traffic
            else:
                mainland_bytes += traffic

            for tier in item.get('TrafficTierDetails') or []:
                highest = tier.get('HighestTraffic') or 0
                if highest > tier_max_bytes:
                    tier_max_bytes = highest

        if len(details) < CDT_PAGE_SIZE:
            break

    return {
        'total_bytes': total_bytes,
        'mainland_bytes': mainland_bytes,
        'overseas_bytes': overseas_bytes,
        'tier_max_bytes': tier_max_bytes,
    }


def get_cdt_traffic_pools(ak, sk, cdt_endpoint=''):
    """查询当月云数据传输分池用量，返回 {total, mainland, overseas}（单位 GiB）。"""
    raw = _fetch_cdt_traffic_raw(ak, sk, cdt_endpoint=cdt_endpoint)
    gib = float(1024 ** 3)
    return {
        'total': raw['total_bytes'] / gib,
        'mainland': raw['mainland_bytes'] / gib,
        'overseas': raw['overseas_bytes'] / gib,
    }


def get_cdt_traffic_gb(ak, sk, region=None, cdt_endpoint=''):
    """查询当月云数据传输公网出流量，单位 GiB。查不到时抛 ApiError。

    传入具体地域时返回该地域所在额度池的用量（中国内地看 20GB 池，非中国内地看 200GB 池），
    避免同账号下非内地流量把内地机器误关止损；未传地域时返回账号合计用量。
    """
    pools = get_cdt_traffic_pools(ak, sk, cdt_endpoint=cdt_endpoint)
    rid = (region or '').strip()
    if not rid:
        return pools['total']
    return pools['overseas'] if is_overseas_region(rid) else pools['mainland']


# CDT 免费额度（按账号统一计算，各产品共享）：
#   中国内地地域 20 GB/月 + 非中国内地地域 200 GB/月 = 合计 220 GB/月
# 注意：这是「免费」额度，不是计费阶梯上界。超出后进入付费阶梯。
# 接口返回的 HighestTraffic（10TiB）是**第一档计费阶梯的上界**，与免费无关，
# 切勿拿它当免费额度 —— 那会严重高估可用量。
FREE_QUOTA_MAINLAND_GB = 20.0
FREE_QUOTA_OVERSEAS_GB = 200.0

# 亚太大区前缀（非中国内地）
_OVERSEAS_PREFIXES = ('ap-', 'us-', 'eu-', 'me-', 'na-', 'sa-', 'cn-hongkong')


def is_overseas_region(region):
    """判断地域是否属于「非中国内地」（影响免费额度是 200GB 还是 20GB）。

    中国内地地域形如 cn-hangzhou / cn-shanghai；
    而中国香港是 cn-hongkong —— 它属于非内地，享 200GB。
    """
    rid = (region or '').strip().lower()
    if not rid:
        return False
    if rid == 'cn-hongkong':
        return True
    for prefix in _OVERSEAS_PREFIXES:
        if rid.startswith(prefix):
            return True
    return False


def get_free_quota_gb(region):
    """按地域返回该账号在本月的 CDT 免费额度（GB）。"""
    return FREE_QUOTA_OVERSEAS_GB if is_overseas_region(region) else FREE_QUOTA_MAINLAND_GB


def get_cdt_traffic_detail(ak, sk, region='cn-hangzhou', cdt_endpoint=''):
    """查询云数据传输流量明细，返回结构化信息（按地域所属额度池判定是否进入付费区）。

    返回 dict：
        traffic_gb   当前地域所在额度池本月已用流量（GiB）
        free_gb      免费额度（GB）
        tier_max_gb  第一档阶梯上界（GiB，仅供了解计费结构，不是免费量）
        over_free    是否已超出免费额度（超出即开始计费）
    """
    raw = _fetch_cdt_traffic_raw(ak, sk, cdt_endpoint=cdt_endpoint)
    gib = float(1024 ** 3)
    pool_bytes = raw['overseas_bytes'] if is_overseas_region(region) else raw['mainland_bytes']
    traffic_gb = pool_bytes / gib
    free_gb = get_free_quota_gb(region)
    return {
        'traffic_gb': traffic_gb,
        'free_gb': free_gb,
        'tier_max_gb': raw['tier_max_bytes'] / gib,
        'over_free': traffic_gb >= free_gb,
    }


def get_instance_status(ak, sk, region, instance_id, resource_group=''):
    """查询实例状态，返回 Running / Stopped / Starting 等；找不到实例返回 None。"""
    client = build_client(ak, sk, region)
    request = DescribeInstancesRequest()
    _apply_ecs_endpoint(request, region)
    request.set_protocol_type('https')
    request.set_connect_timeout(CONNECT_TIMEOUT_MS)
    request.set_read_timeout(READ_TIMEOUT_MS)
    request.set_InstanceIds(json.dumps([instance_id]))
    if resource_group:
        request.set_ResourceGroupId(resource_group)
    raw = _do(client, request)
    data = _parse_json(raw, '查询实例状态')
    instances = (data.get('Instances') or {}).get('Instance') or []
    if not instances:
        return None
    return instances[0].get('Status')


def describe_regions(ak, sk):
    """查询账号可见的全部地域 ID 列表。

    走 ECS 的 DescribeRegions 接口，**动态获取而非硬编码**，
    这样阿里云将来新开地域（例如东南亚陆续新增的节点）会自动覆盖到。
    """
    client = build_client(ak, sk, 'cn-hangzhou')
    request = _common_request('ecs.aliyuncs.com', '2014-05-26',
                              'DescribeRegions')
    request.set_connect_timeout(CONNECT_TIMEOUT_MS)
    request.set_read_timeout(READ_TIMEOUT_MS)
    raw = _do(client, request)
    data = _parse_json(raw, '查询地域列表')
    regions = (data.get('Regions') or {}).get('Region') or []
    result = []
    for item in regions:
        rid = item.get('RegionId', '')
        if rid:
            result.append(rid)
    return sorted(set(result))


def list_instances(ak, sk, region):
    """列出指定地域下的全部实例（自动翻页拉全，用于安装向导让用户直接挑选）。

    返回 [{instance_id, instance_name, status}, ...]；无实例返回空列表。
    """
    client = build_client(ak, sk, region)
    result = []
    page_size = 100
    for page_num in range(1, 101):
        request = DescribeInstancesRequest()
        _apply_ecs_endpoint(request, region)
        request.set_protocol_type('https')
        request.set_connect_timeout(CONNECT_TIMEOUT_MS)
        request.set_read_timeout(READ_TIMEOUT_MS)
        request.set_PageSize(page_size)
        if hasattr(request, 'set_PageNumber'):
            request.set_PageNumber(page_num)
        raw = _do(client, request)
        data = _parse_json(raw, '列出实例')
        instances = (data.get('Instances') or {}).get('Instance') or []
        for inst in instances:
            result.append({
                'instance_id': inst.get('InstanceId', ''),
                'instance_name': inst.get('InstanceName', '') or '',
                'status': inst.get('Status', ''),
            })
        total_count = int(data.get('TotalCount') or 0)
        if len(instances) < page_size or (total_count > 0 and len(result) >= total_count):
            break
    return result


def get_instance_detail(ak, sk, region, instance_id, resource_group=''):
    """查询实例详情（状态 / 公网 IP / 规格），用于日报。

    严格区分「接口查询失败（QueryFailed）」与「实例确实不存在（NotFound）」，
    绝不把网络或权限错误谎报为实例已删除。
    """
    client = build_client(ak, sk, region)
    request = DescribeInstancesRequest()
    _apply_ecs_endpoint(request, region)
    request.set_protocol_type('https')
    request.set_connect_timeout(CONNECT_TIMEOUT_MS)
    request.set_read_timeout(READ_TIMEOUT_MS)
    request.set_InstanceIds(json.dumps([instance_id]))
    if resource_group:
        request.set_ResourceGroupId(resource_group)
    try:
        raw = _do(client, request)
        data = _parse_json(raw, '查询实例详情')
    except ApiError:
        return {'status': 'QueryFailed', 'ip': '查询失败', 'spec': '查询失败'}

    instances = (data.get('Instances') or {}).get('Instance') or []
    if not instances:
        return {'status': 'NotFound', 'ip': '无', 'spec': '无'}

    inst = instances[0]
    public_ips = (inst.get('PublicIpAddress') or {}).get('IpAddress') or []
    eip = (inst.get('EipAddress') or {}).get('IpAddress') or ''
    ip = eip or (public_ips[0] if public_ips else '无公网IP')

    cpu = inst.get('Cpu', 0)
    mem_mb = inst.get('Memory', 0)
    mem = '%d' % (mem_mb / 1024) if mem_mb and mem_mb % 1024 == 0 else '%.1f' % (mem_mb / 1024.0)

    return {
        'status': inst.get('Status', 'Unknown'),
        'ip': ip,
        'spec': '%sC%sG' % (cpu, mem),
    }


def start_instance(ak, sk, region, instance_id):
    client = build_client(ak, sk, region)
    request = StartInstanceRequest()
    _apply_ecs_endpoint(request, region)
    request.set_protocol_type('https')
    request.set_connect_timeout(CONNECT_TIMEOUT_MS)
    request.set_read_timeout(READ_TIMEOUT_MS)
    request.set_InstanceId(instance_id)
    return _do(client, request, retries=1)


def stop_instance(ak, sk, region, instance_id):
    """关机属于核心止损动作，遇到瞬态网络抖动或流控时自动重试一次。"""
    client = build_client(ak, sk, region)
    request = StopInstanceRequest()
    _apply_ecs_endpoint(request, region)
    request.set_protocol_type('https')
    request.set_connect_timeout(CONNECT_TIMEOUT_MS)
    request.set_read_timeout(READ_TIMEOUT_MS)
    request.set_InstanceId(instance_id)
    return _do(client, request, retries=2)


def reboot_instance(ak, sk, region, instance_id):
    client = build_client(ak, sk, region)
    request = RebootInstanceRequest()
    _apply_ecs_endpoint(request, region)
    request.set_protocol_type('https')
    request.set_connect_timeout(CONNECT_TIMEOUT_MS)
    request.set_read_timeout(READ_TIMEOUT_MS)
    request.set_InstanceId(instance_id)
    return _do(client, request, retries=1)


def get_account_balance(ak, sk, region, bill_endpoint=''):
    """查询账户可用余额，返回 (金额, 货币代码)；失败返回 (None, None)。"""
    endpoints = [bill_endpoint.strip()] if (bill_endpoint or '').strip() else []
    for endpoint in BSS_ENDPOINTS:
        if endpoint not in endpoints:
            endpoints.append(endpoint)

    client = build_client(ak, sk, region)
    for endpoint in endpoints:
        try:
            request = _common_request(endpoint, BSS_VERSION, 'QueryAccountBalance')
            raw = _do(client, request, retries=1)
            data = _parse_json(raw, '查询账户余额')
            if not data.get('Success'):
                continue
            info = data.get('Data') or {}
            raw_amount = info.get('AvailableAmount')
            if raw_amount is None:
                continue
            amount = float(str(raw_amount).replace(',', ''))
            return amount, info.get('Currency') or ''
        except Exception:
            continue
    return None, None


def _extract_bill_items(data):
    """兼容账单明细 Items 为列表或 {Item: [...]} 两种响应结构。"""
    items = (data.get('Data') or {}).get('Items')
    if isinstance(items, dict):
        items = items.get('Item')
    return items if isinstance(items, list) else []


def get_instance_bill(ak, sk, region, instance_id, bill_endpoint=''):
    """查询该实例本月账单金额，返回 (金额, 货币代码)；失败返回 (-1, '')。"""
    client = build_client(ak, sk, region)
    cycle = _billing_cycle()
    custom_ep = (bill_endpoint or '').strip()

    # 1) 优先按配置端点查询实例级账单明细，再回退默认端点
    detail_endpoints = [custom_ep] if custom_ep else []
    for endpoint in BSS_ENDPOINTS:
        if endpoint not in detail_endpoints:
            detail_endpoints.append(endpoint)

    params = {'BillingCycle': cycle, 'InstanceID': instance_id}
    for endpoint in detail_endpoints:
        try:
            request = _common_request(endpoint, BSS_VERSION, 'DescribeInstanceBill', params)
            raw = _do(client, request, retries=1)
            data = _parse_json(raw, '查询实例账单')
            if data.get('Success'):
                items = _extract_bill_items(data)
                amount = sum(float(item.get('PretaxAmount', 0) or 0) for item in items)
                currency = items[0].get('Currency', '') if items else ''
                return amount, currency
        except Exception:
            continue

    # 2) 回退到账单总览（国际站或受限账号兼容），严格检查 Success 防止把报错谎报为 0 元
    overview_endpoints = []
    if custom_ep:
        overview_endpoints.append(custom_ep)
    for endpoint in ('business.ap-southeast-1.aliyuncs.com', 'business.aliyuncs.com'):
        if endpoint not in overview_endpoints:
            overview_endpoints.append(endpoint)

    params2 = {'BillingCycle': cycle}
    for endpoint in overview_endpoints:
        try:
            request2 = _common_request(endpoint, BSS_VERSION, 'QueryBillOverview', params2)
            raw2 = _do(client, request2, retries=1)
            data2 = _parse_json(raw2, '查询账单总览')
            if not data2.get('Success'):
                continue
            items2 = _extract_bill_items(data2)
            amount = sum(float(item.get('PretaxAmount', 0) or 0) for item in items2)
            currency = items2[0].get('Currency', '') if items2 else ''
            return amount, currency
        except Exception:
            continue
    return -1, ''


def _billing_cycle():
    from common import current_billing_cycle
    return current_billing_cycle()


# 保存默认函数引用，供上游模块判断测试是否打了单函数桩以保持向后兼容
_DEFAULT_GET_CDT_TRAFFIC_GB = get_cdt_traffic_gb
_DEFAULT_GET_CDT_TRAFFIC_POOLS = get_cdt_traffic_pools
