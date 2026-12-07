# -*- coding: utf-8 -*-
"""
服务端核心源码审计回归测试套件
==============================
集中锁死本轮全面深度审计发现的全部真实缺陷，并在修复前做反向验证（修前报红、修后转绿）。
所有测试均为纯离线测试，全部使用明显假占位符，绝不访问外网或真实凭据。
"""
import http.server
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from unittest import mock

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC_DIR = os.path.join(REPO_ROOT, 'src')
sys.path.insert(0, SRC_DIR)

_TEST_DIR = tempfile.mkdtemp(prefix='cdt-audit-reg-')
os.environ['CDT_GUARD_DIR'] = _TEST_DIR


def _install_sdk_stubs():
    """安装阿里云开发套件离线模拟桩，记录每个请求设置的端点与参数。"""
    if 'aliyunsdkcore' in sys.modules:
        return
    modules = {}
    names = [
        'aliyunsdkcore', 'aliyunsdkcore.client', 'aliyunsdkcore.request',
        'aliyunsdkcore.vendored', 'aliyunsdkcore.vendored.requests',
        'aliyunsdkcore.vendored.requests.packages',
        'aliyunsdkcore.vendored.requests.packages.urllib3',
        'aliyunsdkcore.vendored.requests.packages.urllib3.util',
        'aliyunsdkcore.vendored.requests.packages.urllib3.util.ssl_',
        'aliyunsdkecs', 'aliyunsdkecs.request',
        'aliyunsdkecs.request.v20140526',
        'aliyunsdkecs.request.v20140526.StartInstanceRequest',
        'aliyunsdkecs.request.v20140526.StopInstanceRequest',
        'aliyunsdkecs.request.v20140526.RebootInstanceRequest',
        'aliyunsdkecs.request.v20140526.DescribeInstancesRequest',
    ]
    for name in names:
        modules[name] = types.ModuleType(name)

    class _RecordingRequest:
        def __init__(self, *a, **k):
            self.endpoint = None
            self.domain = None
            self.action = None
            self.version = None
            self.params = {}
            self.attrs = {}

        def set_endpoint(self, ep):
            self.endpoint = ep

        def set_domain(self, domain):
            self.domain = domain

        def set_action_name(self, action):
            self.action = action

        def set_version(self, version):
            self.version = version

        def add_query_param(self, key, val):
            self.params[key] = val

        def __getattr__(self, item):
            def _setter(*a, **k):
                self.attrs[item] = a[0] if len(a) == 1 else a
            return _setter

    class _DummyClient:
        def __init__(self, ak, sk, region):
            self.ak = ak
            self.sk = sk
            self.region = region

        def do_action_with_exception(self, request):
            return b'{}'

    modules['aliyunsdkcore.client'].AcsClient = _DummyClient
    modules['aliyunsdkcore.request'].CommonRequest = _RecordingRequest
    for mod_name, cls_name in [
        ('aliyunsdkecs.request.v20140526.StartInstanceRequest', 'StartInstanceRequest'),
        ('aliyunsdkecs.request.v20140526.StopInstanceRequest', 'StopInstanceRequest'),
        ('aliyunsdkecs.request.v20140526.RebootInstanceRequest', 'RebootInstanceRequest'),
        ('aliyunsdkecs.request.v20140526.DescribeInstancesRequest', 'DescribeInstancesRequest'),
    ]:
        setattr(modules[mod_name], cls_name, _RecordingRequest)
    modules['aliyunsdkcore.vendored.requests.packages.urllib3.util.ssl_'].HAS_SNI = False

    for name, mod in modules.items():
        if '.' in name:
            parent_name, child = name.rsplit('.', 1)
            setattr(modules[parent_name], child, mod)
    for name, mod in modules.items():
        sys.modules[name] = mod


_install_sdk_stubs()

import common  # noqa: E402
import aliyun_api  # noqa: E402
import account_summary  # noqa: E402
import guard  # noqa: E402
import report  # noqa: E402
import notifier  # noqa: E402
import menu_labels as L  # noqa: E402
import bot_listener as bot  # noqa: E402
import list_instances  # noqa: E402


class _SilentLogger:
    def __init__(self):
        self.records = []

    def debug(self, msg, *a):
        self.records.append(('DEBUG', msg % a if a else str(msg)))

    def info(self, msg, *a):
        self.records.append(('INFO', msg % a if a else str(msg)))

    def warning(self, msg, *a):
        self.records.append(('WARNING', msg % a if a else str(msg)))

    def error(self, msg, *a):
        self.records.append(('ERROR', msg % a if a else str(msg)))

    def exception(self, msg, *a):
        self.records.append(('ERROR', msg % a if a else str(msg)))


# ===========================================================================
# 1. common.py 回归测试
# ===========================================================================
class TestCommonAudit(unittest.TestCase):
    def test_脱敏覆盖电报链接与重复凭据与冒号等号混排(self):
        tg_err = (
            'HTTPSConnectionPool: Max retries exceeded with url: '
            '/bot123456789:AAH_FAKE_TG_TOKEN_TEST_ONLY/sendMessage'
        )
        redacted_tg = common.redact(tg_err)
        self.assertNotIn('AAH_FAKE_TG_TOKEN_TEST_ONLY', redacted_tg)
        self.assertNotIn('123456789:AAH', redacted_tg)

        # 先冒号后等号混排：旧逻辑会找等号导致 Bearer 令牌原样泄露
        auth_err = 'Authorization: Bearer FAKE-ONEBOT-SECRET-TOKEN, url=https://example.invalid/?a=1'
        redacted_auth = common.redact(auth_err)
        self.assertNotIn('FAKE-ONEBOT-SECRET-TOKEN', redacted_auth)

        # 多次出现敏感键、JSON 凭据字段、QQ 令牌
        multi = (
            'AccessKeyId=LTAI5tFAKEFIRSTTEST01&AccessKeyId=LTAI5tFAKESECONDTEST2 '
            '{"clientSecret": "FAKE-QQ-CLIENT-SECRET", "access_token": "FAKE-ACCESS-TOK"} '
            'Authorization: QQBot FAKE-QQBOT-TOK'
        )
        redacted_multi = common.redact(multi)
        for leaked in (
            'LTAI5tFAKEFIRSTTEST01',
            'LTAI5tFAKESECONDTEST2',
            'FAKE-QQ-CLIENT-SECRET',
            'FAKE-ACCESS-TOK',
            'FAKE-QQBOT-TOK',
        ):
            self.assertNotIn(leaked, redacted_multi)

        # 已打码的 6 位前缀加星号不应被破坏
        self.assertIn('LTAI5t****', common.redact('账号 LTAI5t**** 正常'))

    def test_原子写状态与配置安全且忽略非有限数流量(self):
        tmpdir = tempfile.mkdtemp(prefix='cdt-common-atomic-')
        orig_cfg = common.CONFIG_FILE
        orig_state = common.STATE_FILE
        orig_hist = common.HISTORY_FILE
        try:
            common.CONFIG_FILE = os.path.join(tmpdir, 'config.json')
            common.STATE_FILE = os.path.join(tmpdir, 'state.json')
            common.HISTORY_FILE = os.path.join(tmpdir, 'traffic_history.json')

            common.save_config({'telegram': {'bot_token': 'FAKE-TOK-TEST-ONLY'}})
            common.save_state({'i-1': {'last_status': 'Running'}})
            # 若二次写入在序列化阶段失败，旧 state.json 绝不能被截断破坏
            common.save_state({'bad': object()})
            loaded = common.load_state()
            self.assertEqual(loaded, {'i-1': {'last_status': 'Running'}},
                             '写入异常时不应截断已有状态文件')

            # 历史台账拒绝 NaN 与 inf
            common.append_traffic_history('i-1', '测试机', float('nan'))
            common.append_traffic_history('i-1', '测试机', float('inf'))
            self.assertFalse(os.path.exists(common.HISTORY_FILE),
                             'NaN/inf 不应被写入台账 JSON')

            # 不应残留 .tmp 文件
            leftover = [f for f in os.listdir(tmpdir) if '.tmp' in f]
            self.assertEqual(leftover, [], '不应残留临时文件: %s' % leftover)
        finally:
            common.CONFIG_FILE = orig_cfg
            common.STATE_FILE = orig_state
            common.HISTORY_FILE = orig_hist


class _RecordingRequest:
    """记录请求端点、域名、动作与查询参数的离线请求桩。"""

    def __init__(self, *a, **k):
        self.endpoint = None
        self.domain = None
        self.action = None
        self.version = None
        self.params = {}
        self.attrs = {}

    def set_endpoint(self, ep):
        self.endpoint = ep

    def set_domain(self, domain):
        self.domain = domain

    def set_action_name(self, action):
        self.action = action

    def set_version(self, version):
        self.version = version

    def add_query_param(self, key, val):
        self.params[key] = val

    def __getattr__(self, item):
        def _setter(*a, **k):
            self.attrs[item] = a[0] if len(a) == 1 else a
        return _setter


class _DummyClient:
    def __init__(self, ak, sk, region):
        self.ak = ak
        self.sk = sk
        self.region = region

    def do_action_with_exception(self, request):
        return b'{}'


# ===========================================================================
# 2. aliyun_api.py 与 list_instances.py 回归测试
# ===========================================================================
class TestAliyunApiAudit(unittest.TestCase):
    def setUp(self):
        # 无论前置测试是否装了旧桩，或运行机是否安装了真实阿里云 SDK，
        # 均在本用例期间隔离为可记录参数的离线请求桩，避免跨文件污染。
        self._patchers = [
            mock.patch.object(aliyun_api, 'AcsClient', _DummyClient),
            mock.patch.object(aliyun_api, 'CommonRequest', _RecordingRequest),
            mock.patch.object(aliyun_api, 'DescribeInstancesRequest', _RecordingRequest),
            mock.patch.object(aliyun_api, 'StartInstanceRequest', _RecordingRequest),
            mock.patch.object(aliyun_api, 'StopInstanceRequest', _RecordingRequest),
            mock.patch.object(aliyun_api, 'RebootInstanceRequest', _RecordingRequest),
        ]
        for p in self._patchers:
            p.start()

    def tearDown(self):
        for p in reversed(self._patchers):
            p.stop()
    def test_纯净环境无阿里云开发套件可导入纯额度函数(self):
        code = (
            'import builtins, sys\n'
            'real_import = builtins.__import__\n'
            'def block_sdk(name, *a, **k):\n'
            '    if name.startswith("aliyunsdk"):\n'
            '        raise ModuleNotFoundError(name)\n'
            '    return real_import(name, *a, **k)\n'
            'builtins.__import__ = block_sdk\n'
            'sys.path.insert(0, %r)\n'
            'import aliyun_api\n'
            'assert aliyun_api.get_free_quota_gb("cn-hongkong") == 200.0\n'
            'assert aliyun_api.get_free_quota_gb("cn-hangzhou") == 20.0\n'
            'print("CLEAN_IMPORT_OK")\n'
        ) % SRC_DIR
        proc = subprocess.run(
            [sys.executable, '-c', code],
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(proc.returncode, 0,
                         '无第三方 SDK 时导入 aliyun_api 失败: %s' % proc.stderr)
        self.assertIn('CLEAN_IMPORT_OK', proc.stdout)

    def test_ECS接口全部显式设置地域专属端点(self):
        captured = []

        def _fake_do(client, request, retries=3):
            captured.append(getattr(request, 'endpoint', None))
            return json.dumps({
                'Instances': {'Instance': [{
                    'InstanceId': 'i-ph1', 'InstanceName': '菲律宾',
                    'Status': 'Running', 'Cpu': 2, 'Memory': 2048,
                    'PublicIpAddress': {'IpAddress': ['203.0.113.10']},
                }]},
                'TotalCount': 1,
            }).encode('utf-8')

        with mock.patch.object(aliyun_api, '_do', side_effect=_fake_do):
            aliyun_api.get_instance_status('AK-FAKE', 'SK-FAKE', 'ap-southeast-6', 'i-ph1')
            aliyun_api.list_instances('AK-FAKE', 'SK-FAKE', 'ap-southeast-6')
            aliyun_api.get_instance_detail('AK-FAKE', 'SK-FAKE', 'ap-southeast-6', 'i-ph1')
            aliyun_api.start_instance('AK-FAKE', 'SK-FAKE', 'ap-southeast-6', 'i-ph1')
            aliyun_api.stop_instance('AK-FAKE', 'SK-FAKE', 'ap-southeast-6', 'i-ph1')
            aliyun_api.reboot_instance('AK-FAKE', 'SK-FAKE', 'ap-southeast-6', 'i-ph1')

        expected = 'ecs.ap-southeast-6.aliyuncs.com'
        self.assertEqual(len(captured), 6)
        for idx, ep in enumerate(captured):
            self.assertEqual(ep, expected, '第 %d 个 ECS 接口未设地域专属端点' % (idx + 1))

    def test_CDT流量分页拉全并按内地与非内地分池计算(self):
        gib = 1024 ** 3
        pages_seen = []

        def _fake_do(client, request, retries=3):
            page = int(request.params.get('PageNumber', '1'))
            pages_seen.append(page)
            if page == 1:
                # 100 条每条 0.5 GiB 的非内地明细 = 50 GiB
                details = [{'Traffic': int(0.5 * gib), 'BusinessRegionId': 'ap-southeast-6'}
                           for _ in range(100)]
            else:
                details = [
                    {'Traffic': 3 * gib, 'BusinessRegionId': 'cn-hangzhou'},
                    {'Traffic': 5 * gib, 'BusinessRegionId': 'cn-hongkong'},
                ]
            return json.dumps({'TrafficDetails': details}).encode('utf-8')

        with mock.patch.object(aliyun_api, '_do', side_effect=_fake_do):
            pools = aliyun_api.get_cdt_traffic_pools('AK-FAKE', 'SK-FAKE')
            self.assertEqual(pages_seen, [1, 2], '应自动翻到第 2 页拉全 CDT 明细')
            self.assertAlmostEqual(pools['mainland'], 3.0, places=3)
            self.assertAlmostEqual(pools['overseas'], 55.0, places=3)
            self.assertAlmostEqual(pools['total'], 58.0, places=3)

        with mock.patch.object(aliyun_api, '_do', side_effect=_fake_do):
            # 内地机器只拿内地池 3 GiB，绝不能被非内地 55 GiB 误关
            mainland_gb = aliyun_api.get_cdt_traffic_gb('AK-FAKE', 'SK-FAKE', 'cn-hangzhou')
            self.assertAlmostEqual(mainland_gb, 3.0, places=3)

        with mock.patch.object(aliyun_api, '_do', side_effect=_fake_do):
            overseas_gb = aliyun_api.get_cdt_traffic_gb('AK-FAKE', 'SK-FAKE', 'ap-southeast-6')
            self.assertAlmostEqual(overseas_gb, 55.0, places=3)

    def test_list_instances自动翻页拉全超过百台实例(self):
        def _fake_do(client, request, retries=3):
            page = request.attrs.get('set_PageNumber', 1)
            if page == 1:
                rows = [{'InstanceId': 'i-%03d' % i, 'InstanceName': 'M%d' % i, 'Status': 'Running'}
                        for i in range(100)]
            else:
                rows = [{'InstanceId': 'i-%03d' % i, 'InstanceName': 'M%d' % i, 'Status': 'Stopped'}
                        for i in range(100, 103)]
            return json.dumps({'Instances': {'Instance': rows}, 'TotalCount': 103}).encode('utf-8')

        with mock.patch.object(aliyun_api, '_do', side_effect=_fake_do):
            result = aliyun_api.list_instances('AK-FAKE', 'SK-FAKE', 'ap-southeast-6')
        self.assertEqual(len(result), 103, '超过 100 台实例时必须自动翻页拉全')

    def test_实例详情接口报错不谎报NotFound(self):
        with mock.patch.object(aliyun_api, '_do', side_effect=aliyun_api.ApiError('网络超时')):
            detail = aliyun_api.get_instance_detail('AK-FAKE', 'SK-FAKE', 'cn-hongkong', 'i-1')
        self.assertEqual(detail['status'], 'QueryFailed',
                         '接口查询失败绝不能谎报为实例不存在 NotFound')

    def test_账单查询尊重自定义端点且失败不谎报零元(self):
        domains_tried = []

        def _fake_do(client, request, retries=1):
            domains_tried.append((request.domain, request.action))
            # 模拟接口返回 Success=False 且 Data={}
            return json.dumps({'Success': False, 'Code': 'NoPermission', 'Data': {}}).encode('utf-8')

        with mock.patch.object(aliyun_api, '_do', side_effect=_fake_do):
            amount, cur = aliyun_api.get_instance_bill(
                'AK-FAKE', 'SK-FAKE', 'ap-southeast-6', 'i-1',
                bill_endpoint='business.ap-southeast-1.aliyuncs.com',
            )
        self.assertEqual(amount, -1, '账单接口返回 Success=False 时绝不能谎报为 0 元')
        self.assertEqual(domains_tried[0][0], 'business.ap-southeast-1.aliyuncs.com',
                         '应优先使用用户配置的账单端点')

    def test_限流识别为瞬态且止损关机支持瞬态重试(self):
        self.assertTrue(aliyun_api._is_transient(RuntimeError('Throttling.User: Request was denied')))
        self.assertTrue(aliyun_api._is_transient(RuntimeError('ServiceUnavailable: try later')))

        calls = {'n': 0}

        class _FlakyClient:
            def do_action_with_exception(self, req):
                calls['n'] += 1
                if calls['n'] == 1:
                    raise RuntimeError('Throttling: too many requests')
                return b'{"RequestId":"ok"}'

        with mock.patch.object(aliyun_api, 'build_client', return_value=_FlakyClient()):
            with mock.patch.object(aliyun_api.time, 'sleep', return_value=None):
                aliyun_api.stop_instance('AK-FAKE', 'SK-FAKE', 'cn-hongkong', 'i-1')
        self.assertEqual(calls['n'], 2, '止损关机遇瞬态限流应自动重试一次')

    def test_list_instances脚本全地域失败返回非零退出码(self):
        stderr_buf = io.StringIO()
        stdout_buf = io.StringIO()
        with mock.patch.object(aliyun_api, 'describe_regions', return_value=['cn-hongkong', 'ap-southeast-6']):
            with mock.patch.object(aliyun_api, 'list_instances', side_effect=aliyun_api.ApiError('Forbidden')):
                with mock.patch.object(sys, 'argv', ['list_instances.py', 'AK-FAKE', 'SK-FAKE']):
                    with mock.patch.object(sys, 'stderr', stderr_buf):
                        with mock.patch.object(sys, 'stdout', stdout_buf):
                            rc = list_instances.main()
        self.assertNotEqual(rc, 0, '全部地域均查询失败时不应返回 0 伪装成 0 台实例')
        self.assertEqual(stdout_buf.getvalue(), '')
        self.assertTrue(stderr_buf.getvalue().strip())


# ===========================================================================
# 3. account_summary.py 回归测试
# ===========================================================================
class TestAccountSummaryAudit(unittest.TestCase):
    def test_同账号多台海外机免费额度不累加仍是200GB且均摊准确(self):
        config = {'users': [
            {'name': '机甲', 'ak': 'LTAI5tTEST000001', 'sk': 'SK-FAKE', 'region': 'cn-hongkong', 'instance_id': 'i-1'},
            {'name': '机乙', 'ak': 'LTAI5tTEST000001', 'sk': 'SK-FAKE', 'region': 'ap-southeast-1', 'instance_id': 'i-2'},
            {'name': '机丙', 'ak': 'LTAI5tTEST000001', 'sk': 'SK-FAKE', 'region': 'ap-southeast-6', 'instance_id': 'i-3'},
        ]}
        with mock.patch.object(aliyun_api, 'get_cdt_traffic_pools',
                               return_value={'total': 60.0, 'mainland': 0.0, 'overseas': 60.0}):
            info = account_summary.summarize_accounts(config)[0]
            text = account_summary.build_summary_text(config)
        self.assertEqual(info['overseas_free'], 200.0,
                         '3 台非内地机共享 200GB，绝不能累加成 600GB')
        self.assertIn('67 GB', text, '3 台共享 200GB 平均每台应约 67 GB，实际：\n%s' % text)

    def test_同账号混有内地与非内地按各自池子用量展示(self):
        config = {'users': [
            {'name': '杭州机', 'ak': 'LTAI5tTEST000002', 'sk': 'SK-FAKE', 'region': 'cn-hangzhou', 'instance_id': 'i-1'},
            {'name': '香港机', 'ak': 'LTAI5tTEST000002', 'sk': 'SK-FAKE', 'region': 'cn-hongkong', 'instance_id': 'i-2'},
        ]}
        with mock.patch.object(aliyun_api, 'get_cdt_traffic_pools',
                               return_value={'total': 52.0, 'mainland': 2.0, 'overseas': 50.0}):
            text = account_summary.build_summary_text(config)
        self.assertIn('剩 18.00 GB', text, '内地池仅用 2GB 应剩 18GB，不能拿总量 52GB 误报超额')
        self.assertIn('剩 150.00 GB', text, '非内地池仅用 50GB 应剩 150GB')
        self.assertNotIn('2 台机器共享', text, '内地与非内地各自独立池子，不共享同一份额度')

    def test_汇总文本奇数账号Markdown安全且错误信息脱敏(self):
        config = {'users': [
            {'name': '香港_节点*', 'ak': 'LTAI5tTEST000003', 'sk': 'SK-FAKE', 'region': 'cn-hongkong', 'instance_id': 'i-1'},
        ]}
        with mock.patch.object(aliyun_api, 'get_cdt_traffic_pools',
                               return_value={'total': 10.0, 'mainland': 0.0, 'overseas': 10.0}):
            text = account_summary.build_summary_text(config)
        self.assertTrue(bot._markdown_safe(text),
                        '单账号汇总不应因列表星号导致 Markdown 不配对：\n%s' % text)

        with mock.patch.object(aliyun_api, 'get_cdt_traffic_pools',
                               side_effect=RuntimeError('AccessKeyId=LTAI5tFAKETESTONLY999 failed')):
            err_text = account_summary.build_summary_text(config)
        self.assertNotIn('LTAI5tFAKETESTONLY999', err_text, '汇总报错中不应泄露密钥')


# ===========================================================================
# 4. guard.py 状态机与告警回归测试
# ===========================================================================
class TestGuardAudit(unittest.TestCase):
    def setUp(self):
        self.alerts = []
        self.logger = _SilentLogger()
        self._orig_alert = guard.send_alert
        self._orig_log = guard.LOG
        guard.send_alert = lambda cfg, title, msg, level='info', logger=None: (
            self.alerts.append({'title': title, 'message': msg, 'level': level}) or True
        )
        guard.LOG = self.logger
        self.config = {'telegram': {'bot_token': '111:FAKE-TEST-ONLY', 'chat_id': '1'}}
        self.user = {
            'name': '菲律宾_机*', 'ak': 'AK-FAKE', 'sk': 'SK-FAKE',
            'region': 'ap-southeast-6', 'instance_id': 'i-ph01',
            'traffic_limit': 180, 'balance_limit': 0, 'bill_limit': 0,
        }

    def tearDown(self):
        guard.send_alert = self._orig_alert
        guard.LOG = self._orig_log

    def test_超额止损关机后下轮不误报意外停机(self):
        state = {}
        with mock.patch.object(aliyun_api, 'get_cdt_traffic_gb', side_effect=[100.0, 185.0, 185.0]):
            with mock.patch.object(aliyun_api, 'get_instance_status', side_effect=['Running', 'Running', 'Stopped']):
                with mock.patch.object(aliyun_api, 'stop_instance', return_value=b'{}'):
                    with mock.patch.object(common, 'append_traffic_history'):
                        guard.check_one(self.user, self.config, state)
                        guard.check_one(self.user, self.config, state)
                        self.alerts.clear()
                        guard.check_one(self.user, self.config, state)
        titles = [a['title'] for a in self.alerts]
        self.assertNotIn('实例已停止', titles,
                         '本脚本主动超额止损关机后，下一轮不应误报意外停机: %s' % titles)

    def test_自动开机成功后立刻更新last_status不漏报再次宕机(self):
        state = {'i-ph01': {'last_status': 'Stopped'}}
        with mock.patch.object(aliyun_api, 'start_instance', return_value=b'{}'):
            with mock.patch.object(aliyun_api, 'get_instance_status', return_value='Running'):
                with mock.patch.object(guard.time, 'sleep', return_value=None):
                    guard._try_start(self.user, self.config, state, '测试机', 'i-ph01', 10.0)
        self.assertEqual(state['i-ph01'].get('last_status'), 'Running',
                         '自动开机成功后必须把 last_status 更新为 Running')
        self.alerts.clear()
        guard._track_status_change(self.user, self.config, state, '测试机', 'i-ph01', 'Stopped')
        self.assertTrue(any('实例已停止' in a['title'] for a in self.alerts),
                        '开机后再次掉到 Stopped 必须发出意外停机告警')

    def test_超额遇中间态Starting不谎报已停止也不锁死冷却(self):
        state = {}
        guard._enforce_stop(self.user, self.config, state, '测试机', 'i-ph01', 190.0, 'Starting', 180.0)
        self.assertEqual(self.alerts, [], '中间态 Starting 不应谎报「保持关机中」')
        self.assertTrue(common.event_allowed(state, 'i-ph01', 'overlimit', common.OVERLIMIT_COOLDOWN),
                        '中间态不应占掉 overlimit 冷却，以免真正关机后发不出止损告警')

    def test_额度进度直跳96只发95档且超额不现负数剩余(self):
        state = {}
        guard._check_quota_progress(self.user, self.config, state, '测试机', 'i-ph01', 192.0, 'ap-southeast-6')
        self.assertEqual(len(self.alerts), 1, '直接跨过 95% 时只应发 1 条高档告警，不应同轮双发 80% + 95%')
        self.assertEqual(self.alerts[0]['level'], 'danger')

        state2 = {}
        self.alerts.clear()
        guard._check_quota_progress(self.user, self.config, state2, '测试机', 'i-ph01', 210.0, 'ap-southeast-6')
        self.assertNotIn('剩余 -10.00', self.alerts[0]['message'], '超出额度不应显示负数剩余')

    def test_实例未找到与单实例连续超时均触发监控异常告警(self):
        state = {}
        with mock.patch.object(aliyun_api, 'get_cdt_traffic_gb', return_value=10.0):
            with mock.patch.object(aliyun_api, 'get_instance_status', return_value=None):
                for _ in range(guard.CHECK_FAILURE_ALERT_THRESHOLD):
                    guard.check_one(self.user, self.config, state)
        self.assertTrue(any('监控异常' in a['title'] for a in self.alerts),
                        '连续 3 次找不到实例必须发出监控异常告警')

        # 连续超时场景
        self.alerts.clear()
        state2 = {}
        with mock.patch.object(guard, 'check_one', side_effect=guard.CheckTimeout()):
            for _ in range(guard.CHECK_FAILURE_ALERT_THRESHOLD):
                # 无 SIGALRM 的视窗环境也走统一超时处理路径
                guard._handle_timeout(self.user, self.config, state2)
        self.assertTrue(any('监控异常' in a['title'] for a in self.alerts),
                        '连续 3 次单实例超时必须发出监控异常告警')

    def test_告警异常文本先脱敏再发出(self):
        state = {}
        secret_err = RuntimeError('AccessKeySecret=FAKESECRET999000 https://api.telegram.org/bot999999:AAHFAKE999TOKEN/sendMessage')
        with mock.patch.object(aliyun_api, 'stop_instance', side_effect=secret_err):
            guard._enforce_stop(self.user, self.config, state, '测试机', 'i-ph01', 190.0, 'Running', 180.0)
        self.assertTrue(self.alerts)
        self.assertNotIn('FAKESECRET999000', self.alerts[0]['message'])
        self.assertNotIn('AAHFAKE999TOKEN', self.alerts[0]['message'])


# ===========================================================================
# 5. report.py 回归测试
# ===========================================================================
class TestReportAudit(unittest.TestCase):
    def test_等于阈值判超标与中文状态及单账号多机附汇总(self):
        cfg = {'users': [
            {'name': '机一', 'ak': 'LTAI5tTEST000005', 'sk': 'SK-FAKE',
             'region': 'ap-southeast-6', 'instance_id': 'i-1', 'traffic_limit': 180},
            {'name': '机二', 'ak': 'LTAI5tTEST000005', 'sk': 'SK-FAKE',
             'region': 'ap-southeast-6', 'instance_id': 'i-2', 'traffic_limit': 180},
        ]}
        cdt_calls = []

        def _fake_pools(ak, sk, cdt_endpoint=''):
            cdt_calls.append(ak)
            return {'total': 180.0, 'mainland': 0.0, 'overseas': 180.0}

        with mock.patch.object(aliyun_api, 'get_cdt_traffic_pools', side_effect=_fake_pools):
            with mock.patch.object(aliyun_api, 'get_instance_detail',
                                   return_value={'status': 'QueryFailed', 'ip': '查询失败', 'spec': '查询失败'}):
                with mock.patch.object(aliyun_api, 'get_instance_bill', return_value=(1.5, 'USD')):
                    with mock.patch.object(aliyun_api, 'get_account_balance', return_value=(20.0, 'USD')):
                        text = report.build_report(cfg)

        self.assertIn('已超标', text, '流量恰好等于阈值时应与止损口径一致判为已超标')
        self.assertNotIn('NotFound', text)
        self.assertNotIn('QueryFailed', text)
        self.assertIn('查询失败', text)
        self.assertIn('按账号汇总', text, '同账号多台机器应在日报附带按账号汇总')
        self.assertLessEqual(len(cdt_calls), 2)


# ===========================================================================
# 6. notifier.py 回归测试
# ===========================================================================
class _MockNotifyServer(http.server.BaseHTTPRequestHandler):
    routes = {}
    calls = []

    def do_POST(self):
        length = int(self.headers.get('Content-Length') or 0)
        raw = self.rfile.read(length).decode('utf-8') if length else ''
        self.__class__.calls.append({
            'path': self.path,
            'auth': self.headers.get('Authorization', ''),
            'body': raw,
        })
        handler = self.__class__.routes.get(self.path)
        if handler:
            code, payload = handler(self, raw)
        else:
            code, payload = 200, {'ok': True}
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        if isinstance(payload, str):
            self.wfile.write(payload.encode('utf-8'))
        else:
            self.wfile.write(json.dumps(payload).encode('utf-8'))

    def log_message(self, *a):
        pass


class TestNotifierAudit(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = http.server.HTTPServer(('127.0.0.1', 0), _MockNotifyServer)
        cls.base = 'http://127.0.0.1:%d' % cls.srv.server_address[1]
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()

    def setUp(self):
        _MockNotifyServer.routes = {}
        _MockNotifyServer.calls = []

    def test_电报401不重发且校验ok且仅400解析错降级且空文本为假(self):
        log = _SilentLogger()
        # 1) 空文本返回 False
        self.assertFalse(notifier._send_telegram('111:FAKE-TOK', '1', '', log))

        # 2) HTTP 401 时绝不盲目纯文本重发第二次
        resp_401 = mock.Mock(status_code=401, text='{"ok":false,"description":"Unauthorized"}')
        resp_401.json.return_value = {'ok': False, 'description': 'Unauthorized'}
        with mock.patch.object(notifier.requests, 'post', return_value=resp_401) as post_mock:
            ok = notifier._send_telegram('111:FAKE-TOK-SECRET', '1', '*标题*', log, parse_markdown=True)
        self.assertFalse(ok)
        self.assertEqual(post_mock.call_count, 1, 'HTTP 401 鉴权失败不应降级纯文本白发第二次')

        # 3) HTTP 200 但 ok=False 必须判失败
        resp_fake_200 = mock.Mock(status_code=200, text='{"ok":false,"description":"hijacked"}')
        resp_fake_200.json.return_value = {'ok': False}
        with mock.patch.object(notifier.requests, 'post', return_value=resp_fake_200):
            ok = notifier._send_telegram('111:FAKE-TOK', '1', '测试', log, parse_markdown=False)
        self.assertFalse(ok, 'HTTP 200 但响应 ok=False 必须判发送失败')

        # 4) HTTP 400 parse entities 才降级纯文本重发并成功
        resp_400 = mock.Mock(status_code=400, text='{"ok":false,"description":"Bad Request: can\'t parse entities"}')
        resp_400.json.return_value = {'ok': False, 'description': "Bad Request: can't parse entities"}
        resp_ok = mock.Mock(status_code=200, text='{"ok":true}')
        resp_ok.json.return_value = {'ok': True}
        with mock.patch.object(notifier.requests, 'post', side_effect=[resp_400, resp_ok]) as post_mock:
            ok = notifier._send_telegram('111:FAKE-TOK', '1', '未闭合 *', log, parse_markdown=True)
        self.assertTrue(ok)
        self.assertEqual(post_mock.call_count, 2)

    def test_OneBot分片与非字典JSON安全与retcode冲突校验(self):
        # 1) 非字典 JSON 响应不抛 AttributeError
        _MockNotifyServer.routes['/send_group_msg'] = lambda h, b: (200, '[]')
        ob = notifier.OneBot(self.base, 'FAKE-OB-TOK', '9527', 'group', _SilentLogger())
        self.assertFalse(ob.send('测试'))

        # 2) status=ok 但 retcode 非 0 必须判失败
        _MockNotifyServer.routes['/send_group_msg'] = lambda h, b: (200, {'status': 'ok', 'retcode': 1400})
        self.assertFalse(ob.send('测试'))

        # 3) 超长文本分片发送
        _MockNotifyServer.calls.clear()
        _MockNotifyServer.routes['/send_group_msg'] = lambda h, b: (200, {'status': 'ok', 'retcode': 0})
        long_msg = '\n'.join(['第 %d 行内容用于触发分片' % i for i in range(400)])
        self.assertTrue(ob.send(long_msg))
        self.assertGreaterEqual(len(_MockNotifyServer.calls), 2, '超长 OneBot 消息应分片发送')

    def test_QQBot路径编码与401刷新令牌(self):
        token_counter = {'n': 0}

        def _tok_handler(h, b):
            token_counter['n'] += 1
            return 200, {'access_token': 'FAKE-QQ-TOK-%d' % token_counter['n'], 'expires_in': 7200}

        def _msg_handler(h, b):
            if 'FAKE-QQ-TOK-1' in h.headers.get('Authorization', ''):
                return 401, {'code': 11244, 'message': 'token expired'}
            return 200, {'id': 'ok'}

        _MockNotifyServer.routes['/app/getAppAccessToken'] = _tok_handler
        _MockNotifyServer.routes['/v2/groups/gid%2F..%2Fevil/messages'] = _msg_handler

        orig_tok, orig_base = notifier.QQ_TOKEN_URL, notifier.QQ_API_BASE
        try:
            notifier.QQ_TOKEN_URL = self.base + '/app/getAppAccessToken'
            notifier.QQ_API_BASE = self.base
            qb = notifier.QQBot('app1', 'FAKE-APP-SECRET', 'gid/../evil', 'group', _SilentLogger())
            ok = qb.send('日报内容')
            self.assertTrue(ok, 'target_id 应被 URL 编码且遇到 401 应刷新令牌重试成功')
            self.assertEqual(token_counter['n'], 2)
        finally:
            notifier.QQ_TOKEN_URL = orig_tok
            notifier.QQ_API_BASE = orig_base

    def test_渠道enabled为False时跳过发送(self):
        cfg = {
            'telegram': {'enabled': False, 'bot_token': '111:FAKE-TOK', 'chat_id': '1'},
            'onebot': {'enabled': False, 'base_url': self.base, 'token': 'tk', 'target_id': '9527'},
            'qq': {'enabled': False, 'app_id': 'a', 'app_secret': 'b', 'target_id': 'c'},
        }
        with mock.patch.object(notifier.requests, 'post') as post_mock:
            ok = notifier.send_alert(cfg, '测试', '正文', 'info', _SilentLogger())
            ok2 = notifier.send_report(cfg, '日报', _SilentLogger())
        self.assertFalse(ok)
        self.assertFalse(ok2)
        self.assertEqual(post_mock.call_count, 0, 'enabled=False 的渠道绝不应发出 HTTP 请求')


# ===========================================================================
# 7. bot_listener.py 与 menu_labels.py 与 README.md 回归测试
# ===========================================================================
class TestBotAndMenuAudit(unittest.TestCase):
    def test_菜单按钮兼容变体选择符与纯符号不误匹配(self):
        self.assertEqual(L.parse_device_button('\U0001f5a5\ufe0f 香港节点'), '香港节点')
        self.assertEqual(L.parse_device_button('\u23f8\ufe0f \U0001f5a5\ufe0f 香港节点'), '香港节点')
        self.assertFalse(L.match_main('???', L.LBL_OVERVIEW))
        self.assertFalse(L.match_main('\U0001f44d', L.LBL_OVERVIEW))

    def test_查找机器不被空名误命中且支持无备注实例ID(self):
        cfg = {'users': [
            {'name': '', 'instance_id': 'i-noname0001', 'ak': 'ak1', 'sk': 'sk1', 'region': 'cn-hongkong'},
            {'name': '香港', 'instance_id': 'i-hk0002', 'ak': 'ak2', 'sk': 'sk2', 'region': 'cn-hongkong'},
        ]}
        # 绝不能因第 1 台 name 为空而误命中第 1 台
        self.assertIsNone(bot._find_user_by_name(cfg, '不存在的机器'))
        # 已删除的「香港备份」绝不能误命中「香港」
        self.assertIsNone(bot._find_user_by_name(cfg, '香港备份'))
        # 无备注机器生成的按钮（按 instance_id 显示）必须能反查到自己
        btn_text = L.build_device_button('i-noname0001')
        parsed = L.parse_device_button(btn_text)
        found = bot._find_user_by_name(cfg, parsed)
        self.assertIsNotNone(found)
        self.assertEqual(found['instance_id'], 'i-noname0001')

    def test_三级菜单未选机器可返回列表且会话按实例ID绑定(self):
        bot._CURRENT_DEVICE.clear()
        menus = []
        cfg = {'telegram': {'chat_id': '123'}, 'users': [
            {'name': '香港节点', 'instance_id': 'i-hk1', 'ak': 'a', 'sk': 'b', 'region': 'cn-hongkong'},
        ]}
        with mock.patch.object(bot, 'send_menu', side_effect=lambda t, c, txt, rows, placeholder='': menus.append(rows) or True):
            bot.handle_plain_text(cfg, 'tok', 123, L.LBL_BACK_LIST)
            self.assertTrue(menus, '未选机器时点「返回列表」也应正常返回实例列表')
            self.assertEqual(menus[-1], bot.device_menu_rows(cfg))

            bot.handle_plain_text(cfg, 'tok', 123, L.build_device_button('香港节点'))
            self.assertEqual(bot._CURRENT_DEVICE.get(123), 'i-hk1',
                             '会话状态应保存唯一 instance_id 而非易冲突备注名')

    def test_markdown_safe检测下划线且奇数台机器文案通过安全检查(self):
        self.assertFalse(bot._markdown_safe('错误码 ERR_TIMEOUT 未闭合下划线'))
        cfg = {'users': [
            {'name': '唯一机器', 'instance_id': 'i-only1', 'ak': 'LTAI5tTEST000009',
             'sk': 'SK-FAKE', 'region': 'cn-hongkong', 'traffic_limit': 180, 'balance_limit': 10},
        ]}
        with mock.patch.object(aliyun_api, 'get_instance_status', return_value='Running'):
            with mock.patch.object(aliyun_api, 'get_cdt_traffic_gb', return_value=12.0):
                with mock.patch.object(aliyun_api, 'get_account_balance', return_value=(50.0, 'USD')):
                    with mock.patch.object(aliyun_api, 'get_instance_bill', return_value=(1.0, 'USD')):
                        with mock.patch.object(aliyun_api, 'start_instance', return_value=b'{}'):
                            for text in (
                                bot.build_status(cfg),
                                bot.build_traffic(cfg),
                                bot.build_balance(cfg),
                                bot.build_weekly(cfg),
                                bot.do_batch_power(cfg, 'start'),
                            ):
                                self.assertTrue(bot._markdown_safe(text),
                                                '单台机器文案应通过 Markdown 安全判定：\n%s' % text)

    def test_send_text超长消息分片且非文本消息不刷屏且鉴权严格布尔(self):
        sent_payloads = []
        with mock.patch.object(bot, '_api', side_effect=lambda tok, m, p=None, timeout=45: (sent_payloads.append(p) or {'ok': True})):
            long_text = '\n'.join(['第 %d 行长报表内容' % i for i in range(500)])
            kb = [[{'text': '按钮', 'callback_data': 'help'}]]
            self.assertTrue(bot.send_text('tok', 123, long_text, keyboard=kb))
        self.assertGreaterEqual(len(sent_payloads), 2, '超长机器人回复必须分片发送')
        self.assertNotIn('reply_markup', sent_payloads[0])
        self.assertIn('reply_markup', sent_payloads[-1])

        # 非文本消息（如图片/系统通知）不应触发回复
        called = []
        cfg = {'telegram': {'chat_id': '123'}, 'users': []}
        with mock.patch.object(bot, 'handle_plain_text', side_effect=lambda *a: called.append(a)):
            bot.handle_update(cfg, 'tok', {'message': {'chat': {'id': 123}, 'sticker': {'file_id': 'x'}}})
        self.assertEqual(called, [], '无文本的贴纸/系统消息不应触发未知文字刷屏')

        # 鉴权严格布尔
        self.assertIs(bot._authorized(cfg, None), False)
        self.assertIs(bot._authorized({'telegram': {}}, 123), False)

    def test_启动清理历史消息推进offset不重放最后一条(self):
        with mock.patch.object(bot, '_api', return_value={'ok': True, 'result': [{'update_id': 99}]}):
            offset = bot.drain_pending_updates('111:FAKE-TOK')
        self.assertEqual(offset, 100, '启动清历史消息必须把最后一条 update_id + 1 作为起始 offset')

    def test_接口连接超时记日志而不静默吞掉(self):
        log = _SilentLogger()
        orig_log = bot.LOG
        bot.LOG = log
        try:
            with mock.patch.object(bot.requests, 'post',
                                   side_effect=bot.requests.exceptions.ConnectTimeout('connect failed')):
                res = bot._api('111:FAKE-TOK-SECRET', 'sendMessage', {'chat_id': 1, 'text': 'hi'})
            self.assertIsNone(res)
            self.assertTrue(any(lvl in ('WARNING', 'ERROR') for lvl, _ in log.records),
                            'ConnectTimeout 代表连接不上接口，必须记录告警/错误日志而非静默吞掉')
        finally:
            bot.LOG = orig_log

    def test_toggle_pause保存失败时回滚内存状态(self):
        cfg = {'users': [{'name': '机A', 'instance_id': 'i-a', 'paused': False}]}
        with mock.patch.object(common, 'save_config', side_effect=OSError('磁盘已满')):
            reply = bot.toggle_pause(cfg, 'i-a')
        self.assertFalse(cfg['users'][0]['paused'], '保存配置失败时必须回滚内存中的 paused 状态')
        self.assertIn('失败', reply)

    def test_周报日均按实际日期跨度计算且读取common历史路径(self):
        tmpdir = tempfile.mkdtemp(prefix='cdt-weekly-test-')
        orig_hist = common.HISTORY_FILE
        try:
            common.HISTORY_FILE = os.path.join(tmpdir, 'custom_history.json')
            with open(common.HISTORY_FILE, 'w', encoding='utf-8', newline='\n') as fp:
                json.dump([
                    {'instance_id': 'i-w1', 'name': '周报机', 'date': '2026-10-01', 'time': '09:00', 'traffic_gb': 10.0},
                    {'instance_id': 'i-w1', 'name': '周报机', 'date': '2026-10-02', 'time': '09:00', 'traffic_gb': 20.0},
                    {'instance_id': 'i-w1', 'name': '周报机', 'date': '2026-10-03', 'time': '09:00', 'traffic_gb': 30.0},
                ], fp)
            import datetime
            fake_now = datetime.datetime(2026, 10, 3, 12, 0, 0)
            cfg = {'users': [{'instance_id': 'i-w1', 'name': '周报机', 'region': 'ap-southeast-6'}]}
            with mock.patch.object(common, 'now_local', return_value=fake_now):
                text = bot.build_weekly(cfg)
            self.assertIn('区间新增: 20.00 GB', text)
            self.assertIn('日均约: 10.00 GB/天', text,
                          '10-01 到 10-03 间隔 2 天新增 20GB，日均应为 10.00 GB/天：\n%s' % text)
        finally:
            common.HISTORY_FILE = orig_hist

    def test_文档与帮助说明暂停语义与代码一致(self):
        readme_path = os.path.join(REPO_ROOT, 'README.md')
        with open(readme_path, 'r', encoding='utf-8') as fp:
            readme = fp.read()
        self.assertNotIn('自动止损（流量超标强制关机）也照常执行', readme,
                         'README 不应声称暂停后仍会自动止损（与 guard.py 跳过暂停机器的行为矛盾）')
        self.assertNotIn('自动止损（流量超标强制关机）由后台定时任务执行，不受这里影响', bot.HELP_TEXT,
                         'HELP_TEXT 不应误导用户暂停后仍会自动止损')


if __name__ == '__main__':
    unittest.main(verbosity=2)
