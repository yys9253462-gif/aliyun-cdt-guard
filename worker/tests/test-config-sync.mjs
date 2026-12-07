/**
 * 脚本改配置同步自检（不联网）
 * ===========================================================================
 * 线上配置的主存储在协调器（Durable Object）里，KV 只是镜像；
 * 但电脑上的 configure.sh / deploy.sh 直接读写 KV。
 * 原来脚本改的配置线上不生效，之后机器人一改配置还会把它覆盖掉。
 */
import { GuardCoordinator } from '../src/coordinator.js';
import * as common from '../src/common.js';

let pass = 0, fail = 0;
const out = console.log.bind(console);
function check(name, cond, extra = '') {
  if (cond) { pass++; out(`  ✅ ${name}`); }
  else { fail++; out(`  ❌ ${name}  ${extra}`); }
}

class FakeKV {
  constructor() { this.m = new Map(); this.failGet = false; }
  async get(k, t) {
    if (this.failGet) throw new Error('KV down');
    const r = this.m.get(k);
    return r == null ? null : (t === 'json' ? JSON.parse(r) : r);
  }
  async put(k, v) { this.m.set(k, String(v)); }
  async delete(k) { this.m.delete(k); }
}
class FakeStorage {
  constructor() { this.m = new Map(); }
  async get(k) { return this.m.get(k); }
  async put(k, v) { this.m.set(k, v); }
  async delete(k) { this.m.delete(k); }
  async list() { return new Map(); }
  async setAlarm() {}
}
const quiet = async (fn) => { const l = console.log; console.log = () => {}; try { return await fn(); } finally { console.log = l; } };
function setup() {
  const kv = new FakeKV();
  const storage = new FakeStorage();
  const co = new GuardCoordinator({ storage }, { CDT_GUARD_KV: kv, WEBHOOK_SECRET: 's' });
  return { kv, storage, env: co.adaptedEnv() };
}
const ids = (cfg) => cfg.users.map((u) => u.instance_id).join(',');

console.log('--- 1. 脚本改了 KV 里的配置（没升版本号）---');
{
  const { kv, env } = setup();
  await common.saveConfig(env, { telegram: { chat_id: '1' }, users: [{ instance_id: 'i-a' }] });
  const script = JSON.parse(kv.m.get('config'));
  script.users.push({ instance_id: 'i-b' });
  await kv.put('config', JSON.stringify(script)); // 脚本原样写回，版本号不变
  const seen = await quiet(() => common.loadConfig(env));
  check('线上读到脚本加的机器', ids(seen) === 'i-a,i-b', ids(seen));
  seen.users[0].paused = true;
  await common.saveConfig(env, seen);
  const after = JSON.parse(kv.m.get('config'));
  check('之后在机器人里改配置：脚本加的机器不会被覆盖', ids(after) === 'i-a,i-b' && after.users[0].paused === true, ids(after));
}

console.log('--- 2. 脚本升了版本号 ---');
{
  const { kv, env } = setup();
  await common.saveConfig(env, { telegram: { chat_id: '1' }, users: [{ instance_id: 'i-a' }] });
  const script = JSON.parse(kv.m.get('config'));
  script.telegram.chat_id = '999';
  script._revision = String(Number(script._revision) + 1);
  await kv.put('config', JSON.stringify(script));
  const seen = await quiet(() => common.loadConfig(env));
  check('版本号更高：采用脚本改的 Chat ID', seen.telegram.chat_id === '999');
}

console.log('--- 3. KV 镜像比协调器旧（镜像写失败留下的）---');
{
  const { kv, env } = setup();
  await common.saveConfig(env, { telegram: { chat_id: '1' }, users: [{ instance_id: 'i-a' }] });
  const stale = kv.m.get('config');
  const cfg = await common.loadConfig(env);
  cfg.users.push({ instance_id: 'i-new' });
  await common.saveConfig(env, cfg); // 版本号 +1
  await kv.put('config', stale); // 模拟镜像没写成功，KV 还是旧版本
  const seen = await quiet(() => common.loadConfig(env));
  check('KV 版本号更低：不被旧内容覆盖', ids(seen) === 'i-a,i-new', ids(seen));
}

console.log('--- 4. 异常情况 ---');
{
  const { kv, env } = setup();
  await common.saveConfig(env, { telegram: { chat_id: '1' }, users: [{ instance_id: 'i-a' }] });
  await kv.put('config', '{broken json');
  const seen = await quiet(() => common.loadConfig(env));
  check('KV 里的配置坏了：继续用协调器里的', ids(seen) === 'i-a', ids(seen));
}
{
  const { kv, env } = setup();
  await common.saveConfig(env, { telegram: { chat_id: '1' }, users: [{ instance_id: 'i-a' }] });
  kv.failGet = true;
  const seen = await quiet(() => common.loadConfig(env));
  check('KV 读取失败：继续用协调器里的，不报错', ids(seen) === 'i-a', ids(seen));
}
{
  const { kv, env } = setup();
  await common.saveConfig(env, { telegram: { chat_id: '1' }, users: [{ instance_id: 'i-a' }] });
  kv.m.delete('config');
  const seen = await quiet(() => common.loadConfig(env));
  check('KV 里没有配置：继续用协调器里的', ids(seen) === 'i-a', ids(seen));
}
{
  const { kv, storage, env } = setup();
  await kv.put('state', JSON.stringify({ old: 1 }));
  await storage.put('data:state', JSON.stringify({ fresh: 1 }));
  const st = await common.loadState(env);
  check('只同步 config，运行状态仍以协调器为准', st.fresh === 1 && !st.old, JSON.stringify(st));
}
{
  const { kv, env } = setup();
  await common.saveConfig(env, { telegram: { chat_id: '1' }, users: [{ instance_id: 'i-a' }] });
  const cfg = await common.loadConfig(env);
  delete cfg._revision;
  await kv.put('config', JSON.stringify(cfg));
  await env.CDT_GUARD_KV.put('config', JSON.stringify(cfg));
  // 模拟 KV 被写入非对象合法 JSON（例如空数组或数字）
  await kv.put('config', '[]');
  const seen1 = await quiet(() => common.loadConfig(env));
  check('KV 存了数组 JSON 时不被误当版本 0 覆盖线上配置', ids(seen1) === 'i-a', JSON.stringify(seen1));
  await kv.put('config', '123');
  const seen2 = await quiet(() => common.loadConfig(env));
  check('KV 存了数字 JSON 时不被误当版本 0 覆盖线上配置', ids(seen2) === 'i-a', JSON.stringify(seen2));
}

console.log('--- 5. 协调器密钥去空白与发信重试兜底 ---');
{
  const kv = new FakeKV();
  const storage = new FakeStorage();
  const co = new GuardCoordinator(
    { storage },
    { CDT_GUARD_KV: kv, WEBHOOK_SECRET: 'right-secret-0123456789abcdef\n', TELEGRAM_BOT_TOKEN: '111:FAKE-TOKEN\n' }
  );
  await common.saveConfig(co.adaptedEnv(), { telegram: { chat_id: '1' }, users: [] });

  // 定时触发请求头在 Fetch 规范下会被去掉首尾换行，协调器必须对 env.WEBHOOK_SECRET 去空白后比对
  const cronRes = await quiet(() => co.dispatch(new Request('https://internal.invalid/internal/cron', {
    method: 'POST',
    headers: { 'X-CDT-Internal': 'right-secret-0123456789abcdef' },
    body: JSON.stringify({ cron: '*/5 * * * *' }),
  })));
  check('WEBHOOK_SECRET 末尾带换行时内部定时路由仍可鉴权通过', cronRes.status === 200, `status=${cronRes.status}`);

  // Webhook 回调路径传入去空白后的密钥也应鉴权通过
  const whRes = await quiet(() => co.dispatch(new Request('https://x/webhook/right-secret-0123456789abcdef', {
    method: 'POST',
    body: JSON.stringify({ update_id: 101 }),
  })));
  check('WEBHOOK_SECRET 末尾带换行时 Webhook 路径仍可鉴权通过', whRes.status === 200, `status=${whRes.status}`);

  // alarm() 重发队列：环境变量令牌含空白要清理，且无环境变量时可回退配置里的令牌
  const origFetch = globalThis.fetch;
  const calledUrls = [];
  globalThis.fetch = async (url) => {
    calledUrls.push(String(url));
    return { ok: true, status: 200, json: async () => ({ ok: true, result: { message_id: 1 } }), text: async () => '{"ok":true}' };
  };
  try {
    await storage.put('outbox', [{ kind: 'text', chatId: '1', text: '重试消息', attempt: 0 }]);
    await quiet(() => co.alarm());
    check('发信队列重试时令牌已去掉尾部换行符',
      calledUrls.length === 1 && !calledUrls[0].includes('\n') && calledUrls[0].includes('/bot111:FAKE-TOKEN/sendMessage'),
      JSON.stringify(calledUrls));

    // 无 env 令牌时回退 config.telegram.bot_token
    calledUrls.length = 0;
    const kv2 = new FakeKV();
    const storage2 = new FakeStorage();
    const co2 = new GuardCoordinator({ storage: storage2 }, { CDT_GUARD_KV: kv2, WEBHOOK_SECRET: 'sec' });
    await common.saveConfig(co2.adaptedEnv(), { telegram: { chat_id: '1', bot_token: '222:CFG-TOKEN' }, users: [] });
    await storage2.put('outbox', [{ kind: 'text', chatId: '1', text: '回退消息', attempt: 0 }]);
    await quiet(() => co2.alarm());
    check('发信队列重试在缺少环境变量令牌时可回退配置令牌',
      calledUrls.length === 1 && calledUrls[0].includes('/bot222:CFG-TOKEN/sendMessage'),
      JSON.stringify(calledUrls));
  } finally {
    globalThis.fetch = origFetch;
  }
}

console.log(`\n脚本改配置同步自检：通过 ${pass} 项，失败 ${fail} 项`);
process.exit(fail > 0 ? 1 : 0);
