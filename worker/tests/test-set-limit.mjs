/**
 * 「设阈值」功能自检（不联网）
 * ===========================================================================
 * 这一组盯的是「手机里改阈值」这条新链路，重点是**绝不能写坏阈值**：
 *   阈值一旦变成 0 / 负数 / NaN，下游 `流量 < 阈值` 判断会永假，
 *   于是每 5 分钟强制关机一次，用户完全不知道为什么机器老是被关。
 *   （这条规则与 guard.js 的 parseTrafficLimit 是同一条命根子。）
 *
 * 覆盖：
 *   1. 档位解析：各种写法都要认（带 GB / 带空格 / 带 ✅ 标记）
 *   2. 非法输入必须被拒绝，且**不改配置**
 *   3. 正常输入必须真的写入
 *   4. 主菜单精简后不得丢入口（新老标签都要能匹配到功能）
 */

import * as M from '../src/menu-labels.js';
import * as common from '../src/common.js';
import {
  parseLimitChoice,
  limitPresetRows,
  setDeviceLimit,
  mainMenuRows,
  handlePlainText,
} from '../src/bot-listener.js';

let pass = 0, fail = 0;
const check = (name, cond, extra = '') => {
  if (cond) { pass++; console.log(`  \u2705 ${name}`); }
  else { fail++; console.log(`  \u274C ${name}  ${extra}`); }
};

// ---------------------------------------------------------------------------
console.log('\n【第一组】档位文字解析');
{
  const ok = [
    ['180GB', 180], ['180', 180], ['180 gb', 180], ['180 GB', 180],
    ['✅ 180GB', 180], ['✅180GB', 180], ['50GB', 50], ['200', 200],
    ['150.5GB', 150.5],
  ];
  for (const [input, want] of ok) {
    check(`「${input}」→ ${want}`, parseLimitChoice(input) === want,
      `实际 ${JSON.stringify(parseLimitChoice(input))}`);
  }
  check('「手动输入」→ manual', parseLimitChoice('手动输入') === 'manual');
  check('「✏️ 手动输入」也能认',
    parseLimitChoice(`\u{270F}\u{FE0F} 手动输入`) === 'manual');

  const bad = ['abc', '', '   ', 'GB', '...', '一千'];
  for (const input of bad) {
    check(`「${input}」→ 不是有效阈值`, parseLimitChoice(input) === null,
      `实际 ${JSON.stringify(parseLimitChoice(input))}`);
  }
  // 0 / 负数由 setDeviceLimit 的上下限兜住（parseLimitChoice 对 0 返回 null）
  check('「0」→ null', parseLimitChoice('0') === null);
  check('「-5」→ null', parseLimitChoice('-5') === null);
}

// ---------------------------------------------------------------------------
console.log('\n【第二组】档位菜单渲染（含当前值标记）');
{
  const u = { name: '菲律宾节点', instance_id: 'i-abc', traffic_limit: 180, region: 'ap-southeast-6' };
  const rows = limitPresetRows(u);
  const flat = rows.flat();
  check('包含 6 个档位', flat.filter((t) => /GB$/.test(t)).length === 6,
    `实际 ${JSON.stringify(flat)}`);
  check('当前值 180 被 ✅ 标出',
    flat.some((t) => t.includes('\u2705') && t.includes('180GB')),
    JSON.stringify(flat));
  check('有「手动输入」按钮', flat.includes(M.LBL_LIMIT_MANUAL));
  check('有「返回上一步」', flat.includes(M.LBL_BACK_PREV));
  check('有「返回主菜单」', flat.includes(M.LBL_BACK_MAIN));

  // 阈值缺失时不该崩，且不标 ✅
  const rows2 = limitPresetRows({ name: 'x', instance_id: 'i-y' });
  check('阈值字段缺失时不崩', rows2.flat().length > 0);
}

// ---------------------------------------------------------------------------
console.log('\n【第三组】setDeviceLimit —— 非法值不得写配置');
{
  const mkEnv = () => {
    const store = {};
    return {
      store,
      CDT_GUARD_KV: {
        get: async (k) => store[k] || null,
        put: async (k, v) => { store[k] = v; },
        delete: async () => {},
      },
    };
  };

  const badValues = [0, -5, NaN, Infinity, 'abc', '', '   ', 3, 9999, null, true];
  for (const bad of badValues) {
    const env = mkEnv();
    const config = { users: [{ name: 'x', instance_id: 'i-1', region: 'ap-southeast-6', traffic_limit: 180 }] };
    const result = await setDeviceLimit(env, config, 'i-1', bad);
    const unchanged = config.users[0].traffic_limit === 180;
    check(`阈值 ${JSON.stringify(bad)} 被拒绝且不改配置`, unchanged,
      `实际 traffic_limit=${config.users[0].traffic_limit}，回执=${result.slice(0, 30)}`);
  }

  // 正常值必须写入
  const env = mkEnv();
  const config = { users: [{ name: 'x', instance_id: 'i-1', region: 'ap-southeast-6', traffic_limit: 180 }] };
  await setDeviceLimit(env, config, 'i-1', 150);
  check('阈值 150 被正确写入', config.users[0].traffic_limit === 150,
    `实际 ${config.users[0].traffic_limit}`);

  // 找不到机器
  const r = await setDeviceLimit(mkEnv(), { users: [] }, 'i-none', 180);
  check('机器不存在时给出中文提示', r.includes('没找到'), r);
}

// ---------------------------------------------------------------------------
console.log('\n【第四组】主菜单精简后：新项都在，且都无英文');
{
  const rows = mainMenuRows();
  const flat = rows.flat();
  check('主菜单 9 项', flat.length === 9, `实际 ${flat.length}: ${JSON.stringify(flat)}`);
  const need = [
    M.LBL_STATUS_OVERVIEW, M.LBL_TRAFFIC, M.LBL_DEVICES, M.LBL_SET_LIMIT,
    M.LBL_START_ALL, M.LBL_STOP_ALL, M.LBL_ADD_ACCOUNT, M.LBL_RUN, M.LBL_HIDE,
  ];
  for (const n of need) {
    check(`含「${M.stripIcon(n)}」`, flat.includes(n));
  }
  const latin = flat.filter((t) => /[A-Za-z]/.test(M.stripIcon(t)));
  check('无英文', latin.length === 0, latin.join(','));

  // 老标签仍能匹配（用户手打「总览」还能用）
  check('老「总览」仍可匹配', M.matchMain(M.LBL_OVERVIEW, M.LBL_OVERVIEW));
  check('老「凭据体检」仍可匹配', M.matchMain(M.LBL_CHECK_CRED, M.LBL_CHECK_CRED));
}

// ---------------------------------------------------------------------------
console.log('\n【第五组】设阈值向导状态机防串改与脏值展示');
{
  // 5a. 脏阈值 true 在档位菜单里不得被渲染成 ✅ 1GB
  const dirtyRows = limitPresetRows({ name: '脏值机', instance_id: 'i-dirty', region: 'ap-southeast-6', traffic_limit: true });
  const dirtyFlat = dirtyRows.flat();
  check('脏阈值 true 档位菜单按默认 180GB 标记，不得出现 1GB',
    dirtyFlat.some((t) => t.includes('✅') && t.includes('180GB')) && !dirtyFlat.some((t) => t.includes('1GB')),
    JSON.stringify(dirtyFlat));

  // 5b. 选机器 A → 点「返回上一步」回到列表 → 输入数字 100 绝不能改掉机器 A 的阈值
  const store = {};
  const env = {
    CDT_GUARD_KV: {
      get: async (k, t) => (store[k] === undefined ? null : (t === 'json' ? JSON.parse(store[k]) : store[k])),
      put: async (k, v) => { store[k] = String(v); },
      delete: async (k) => { delete store[k]; },
    },
  };
  const config = {
    telegram: { chat_id: '1' },
    users: [
      { name: '节点甲', instance_id: 'i-aaaa1111', region: 'ap-southeast-6', traffic_limit: 180 },
      { name: '节点乙', instance_id: 'i-bbbb2222', region: 'ap-southeast-6', traffic_limit: 180 },
    ],
  };
  await common.saveConfig(env, config);

  const sent = [];
  const origFetch = globalThis.fetch;
  globalThis.fetch = async (url, init) => {
    sent.push(JSON.parse(init?.body || '{}'));
    return { ok: true, status: 200, json: async () => ({ ok: true, result: { message_id: 1 } }), text: async () => '{"ok":true}' };
  };
  try {
    // 进入设阈值选机器页 → 尚未选机器时误输文字不应报错「机器已不在配置里」
    await handlePlainText(env, config, 'T', '1', M.LBL_SET_LIMIT);
    sent.length = 0;
    await handlePlainText(env, config, 'T', '1', '随便打字');
    const pickWarn = sent.map((m) => m.text || '').join('\n');
    check('选机器阶段发非按钮文字提示先选机器，不误报「已不在配置里」',
      !pickWarn.includes('已不在配置里') && pickWarn.includes('选择'),
      pickWarn);

    // 独立重启流程：进入设阈值 → 选中节点甲 → 点返回上一步 → 再误发 100GB
    await handlePlainText(env, config, 'T', '1', M.LBL_SET_LIMIT);
    const btnA = M.buildDeviceButton('节点甲', false, 'i-aaaa1111');
    await handlePlainText(env, config, 'T', '1', btnA);
    await handlePlainText(env, config, 'T', '1', M.LBL_BACK_PREV);
    sent.length = 0;
    await handlePlainText(env, config, 'T', '1', '100GB');

    const saved = await common.loadConfig(env);
    check('返回选机器列表后发 100GB 不得误改上一台机器（节点甲）的阈值',
      saved.users[0].traffic_limit === 180,
      `实际节点甲阈值=${saved.users[0].traffic_limit}`);
  } finally {
    globalThis.fetch = origFetch;
  }
}

console.log('\n' + '-'.repeat(60));
console.log(`设阈值与菜单精简自检：通过 ${pass} 项，失败 ${fail} 项`);
process.exit(fail === 0 ? 0 : 1);
