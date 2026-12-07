import { makeNonce, makeTimestamp, signAliyunRpc } from './aliyun-sign.js';
import { operationSignal, requestContext, sleep, throwIfCancelled } from './request-context.js';

function resetSubrequestCount() {
  requestContext().budget.used = 0;
}
function isSubrequestBudgetExhausted() {
  return requestContext().budget.used >= SUBREQUEST_BUDGET;
}
function acquireSubrequest(cost = 1) {
  if (requestContext().budget.used + cost > SUBREQUEST_BUDGET) {
    return false;
  }
  requestContext().budget.used += cost;
  return true;
}
function percentEncode2(value) {
  return encodeURIComponent(String(value)).replace(/\+/g, "%20").replace(/!/g, "%21").replace(/\*/g, "%2A").replace(/%7E/g, "~").replace(/'/g, "%27").replace(/\(/g, "%28").replace(/\)/g, "%29");
}
async function doRequest(options) {
  const {
    accessKeyId,
    accessKeySecret,
    endpoint,
    action,
    version,
    params = {}
  } = options;
  const nonce = makeNonce();
  const timestamp = makeTimestamp();
  const { signature, allParams } = await signAliyunRpc({
    action,
    version,
    accessKeyId,
    accessKeySecret,
    params,
    nonce,
    timestamp
  });
  const finalParams = { ...allParams, Signature: signature };
  const body = Object.keys(finalParams).map((key) => `${percentEncode2(key)}=${percentEncode2(finalParams[key])}`).join("&");
  throwIfCancelled();
  const response = await fetch(`https://${endpoint}/`, {
    signal: operationSignal(),
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body
  });
  const text = await response.text();
  let parsed = null;
  try {
    parsed = JSON.parse(text);
  } catch (error) {
    parsed = null;
  }
  return { httpStatus: response.status, parsed, raw: text.slice(0, 600) };
}
function isTransient(parsed, httpStatus) {
  if (httpStatus >= 500) {
    return true;
  }
  if (!parsed) {
    return true;
  }
  const code = parsed.Code || "";
  const transientCodes = [
    "Throttling",
    "Throttling.User",
    "ServiceUnavailable",
    "InternalError",
    "RequestTimeout",
    "Timeout"
  ];
  // Throttling.Api / Throttling.Resource 等限流码、ServiceUnavailable 的各种变体都按临时错误重试
  return transientCodes.includes(code) || code.startsWith("Throttling") || code.startsWith("ServiceUnavailable");
}
async function requestWithRetry(options, retries = RETRY_TIMES) {
  throwIfCancelled();
  if (!acquireSubrequest(1)) {
    throw new BudgetExhaustedError();
  }
  const remaining = SUBREQUEST_BUDGET - requestContext().budget.used;
  const effectiveRetries = remaining >= 6 ? retries : 1;
  let lastResult = null;
  for (let attempt = 1; attempt <= effectiveRetries; attempt += 1) {
    try {
      const result = await doRequest(options);
      lastResult = result;
      if (!isTransient(result.parsed, result.httpStatus)) {
        return result;
      }
    } catch (error) {
      throwIfCancelled();
      lastResult = { httpStatus: 0, parsed: null, raw: String(error && error.message) };
    }
    if (attempt < effectiveRetries) {
      if (!acquireSubrequest(1)) {
        break;
      }
      await sleep(RETRY_DELAY_MS);
    }
  }
  return lastResult;
}
function unwrap(result, action) {
  if (!result || !result.parsed) {
    throw new ApiError(`${action} 无响应或返回非 JSON：${result ? result.raw : "空"}`);
  }
  const data = result.parsed;
  if (data.Code && data.Code !== "Success") {
    throw new ApiError(`${action} 失败：${data.Code} ${data.Message || ""}`.trim());
  }
  return data;
}
function isOverseasRegion(region) {
  const rid = String(region || "").trim().toLowerCase();
  if (!rid) {
    return false;
  }
  if (rid === "cn-hongkong") {
    return true;
  }
  return OVERSEAS_PREFIXES.some((prefix) => rid.startsWith(prefix));
}
function getFreeQuotaGb(region) {
  return isOverseasRegion(region) ? FREE_QUOTA_OVERSEAS_GB : FREE_QUOTA_MAINLAND_GB;
}
// 分页拉全 CDT 明细（自 main 123e550 移植）：
// 原来写死 PageSize 50 且不翻页，明细超过 50 条会被静默丢弃，总量偏小、「额度剩余」虚高。
// 单页 100、最多 CDT_MAX_PAGES 页 —— 页数上限同时是子请求预算的闸门。
// 同时按「额度池」分开统计：阿里云的免费额度分「中国内地 20GB」和「非中国内地 200GB」两个池，
// 各算各的。每条明细带 BusinessRegionId（2026-10 用真实账号核对过），据此归池。
// 没有地域字段的明细两个池都算上 —— 宁可早关，不可漏关。
async function fetchAllCdtTrafficDetails(accessKeyId, accessKeySecret, endpoint) {
  return (await fetchCdtTrafficPools(accessKeyId, accessKeySecret, endpoint)).totalBytes;
}
async function fetchCdtTrafficPools(accessKeyId, accessKeySecret, endpoint) {
  let totalBytes = 0;
  let mainlandBytes = 0;
  let overseasBytes = 0;
  let pages = 0;
  for (let pageNumber = 1; ; pageNumber += 1) {
    const result = await requestWithRetry({
      accessKeyId,
      accessKeySecret,
      endpoint,
      action: "ListCdtInternetTraffic",
      version: CDT_VERSION,
      params: { PageSize: String(CDT_PAGE_SIZE), PageNumber: String(pageNumber) }
    });
    const data = unwrap(result, "查询 CDT 流量");
    const details = data.TrafficDetails || [];
    for (const item of details) {
      const bytes = Number(item.Traffic || 0);
      totalBytes += bytes;
      const rid = String(item.BusinessRegionId || "").trim();
      if (!rid) {
        mainlandBytes += bytes;
        overseasBytes += bytes;
      } else if (isOverseasRegion(rid)) {
        overseasBytes += bytes;
      } else {
        mainlandBytes += bytes;
      }
    }
    pages += 1;
    if (details.length < CDT_PAGE_SIZE || pages >= CDT_MAX_PAGES) break;
  }
  return { totalBytes, mainlandBytes, overseasBytes };
}
// 请求级缓存：CDT 返回的是账号级总量，同一个 AK+端点一轮只查一次；失败不缓存。
// 以下三个是测试用的小工具（打包时因生产代码不引用而被删掉，这里补回）
function clearBalanceCache() {
  requestContext().balanceCache?.clear();
}
function getSubrequestCount() {
  return requestContext().budget.used;
}
function clearTrafficCache() {
  requestContext().trafficCache?.clear();
}
// endpoint 可覆盖：国际站账号在机器配置里填 cdt_endpoint，为空用国内站默认端点。
// 返回 { total, mainland, overseas }（GB）。同一个 AK+端点一轮只查一次；失败不缓存。
async function getCdtTrafficPools(accessKeyId, accessKeySecret, endpoint = "") {
  const ep = String(endpoint || "").trim() || CDT_ENDPOINT;
  const cacheKey = `${String(accessKeyId || "").trim()}|${String(accessKeySecret || "").trim()}|${ep}`;
  const cache = requestContext().trafficCache || (requestContext().trafficCache = new Map());
  if (cache.has(cacheKey)) return cache.get(cacheKey);
  const r = await fetchCdtTrafficPools(accessKeyId, accessKeySecret, ep);
  const value = { total: r.totalBytes / 1024 ** 3, mainland: r.mainlandBytes / 1024 ** 3, overseas: r.overseasBytes / 1024 ** 3 };
  cache.set(cacheKey, value);
  return value;
}
// 传 region 时返回「这台机器所在额度池」的用量（内地机器只看内地池，海外机器只看非内地池）；
// 不传 region 时返回账号合计。原来一律返回合计：同账号的海外流量会把内地机器误关。
async function getCdtTrafficGb(accessKeyId, accessKeySecret, endpoint = "", region = null) {
  const pools = await getCdtTrafficPools(accessKeyId, accessKeySecret, endpoint);
  if (region === null || region === void 0 || String(region).trim() === "") return pools.total;
  return isOverseasRegion(region) ? pools.overseas : pools.mainland;
}
async function getInstanceStatus(accessKeyId, accessKeySecret, region, instanceId) {
  const result = await requestWithRetry({
    accessKeyId,
    accessKeySecret,
    endpoint: `ecs.${region}.aliyuncs.com`,
    action: "DescribeInstances",
    version: ECS_VERSION,
    params: { RegionId: region, InstanceIds: JSON.stringify([instanceId]) }
  });
  const data = unwrap(result, "查询实例状态");
  const instances = data.Instances && data.Instances.Instance || [];
  if (!instances.length) {
    return null;
  }
  return instances[0].Status || null;
}
async function getInstanceDetail(accessKeyId, accessKeySecret, region, instanceId) {
  let result = null;
  try {
    result = await requestWithRetry({
      accessKeyId,
      accessKeySecret,
      endpoint: `ecs.${region}.aliyuncs.com`,
      action: "DescribeInstances",
      version: ECS_VERSION,
      params: { RegionId: region, InstanceIds: JSON.stringify([instanceId]) }
    });
  } catch (error) {
    throwIfCancelled();
    return { status: "QueryFailed", ip: "无", spec: "无" };
  }
  const data = result && result.parsed;
  // 接口未返回合法响应体或返回了业务错误码（如凭据失效、权限不足）时，必须标为查询失败而非谎报不存在
  if (!data || (data.Code && data.Code !== "Success")) {
    return { status: "QueryFailed", ip: "无", spec: "无" };
  }
  const instances = data.Instances && data.Instances.Instance || [];
  if (!instances.length) {
    return { status: "NotFound", ip: "无", spec: "无" };
  }
  const inst = instances[0];
  const publicIps = inst.PublicIpAddress && inst.PublicIpAddress.IpAddress || [];
  const eip = inst.EipAddress && inst.EipAddress.IpAddress || "";
  const ip = eip || publicIps[0] || "无公网地址";
  const cpu = Number(inst.Cpu || 0);
  const memMb = Number(inst.Memory || 0);
  const mem = memMb && memMb % 1024 === 0 ? String(memMb / 1024) : (memMb / 1024).toFixed(1);
  return {
    status: inst.Status || "Unknown",
    ip,
    spec: `${cpu}核${mem}G`
  };
}
async function listInstances(accessKeyId, accessKeySecret, region, retries = RETRY_TIMES) {
  const instances = [];
  for (let page = 1; page <= 100; page++) {
    const result = await requestWithRetry({
      accessKeyId,
      accessKeySecret,
      endpoint: `ecs.${region}.aliyuncs.com`,
      action: "DescribeInstances",
      version: ECS_VERSION,
      params: { RegionId: region, PageSize: "100", PageNumber: String(page) }
    }, retries);
    const data = unwrap(result, "列出实例");
    const list = data.Instances?.Instance || [];
    instances.push(...list.map((inst) => ({ instanceId: inst.InstanceId || "", instanceName: inst.InstanceName || "", status: inst.Status || "" })));
    const totalCount = Number(data.TotalCount);
    if (list.length < 100 || (Number.isFinite(totalCount) && totalCount > 0 && instances.length >= totalCount)) return instances;
  }
  throw new Error("实例分页超过上限，请分地域添加");
}
async function describeRegions(accessKeyId, accessKeySecret) {
  const result = await requestWithRetry({
    accessKeyId,
    accessKeySecret,
    endpoint: "ecs.aliyuncs.com",
    action: "DescribeRegions",
    version: ECS_VERSION,
    params: {}
  });
  const data = unwrap(result, "查询地域列表");
  const regions = data.Regions && data.Regions.Region || [];
  const ids = regions.map((item) => item.RegionId).filter(Boolean);
  return Array.from(new Set(ids)).sort();
}
async function startInstance(accessKeyId, accessKeySecret, region, instanceId) {
  const journal = requestContext().actionJournal;
  const journalKey = JSON.stringify(["StartInstance", accessKeyId, region, instanceId]);
  if (journal && await journal.has(journalKey)) return;
  const result = await requestWithRetry({
    accessKeyId,
    accessKeySecret,
    endpoint: `ecs.${region}.aliyuncs.com`,
    action: "StartInstance",
    version: ECS_VERSION,
    params: { RegionId: region, InstanceId: instanceId }
  }, 1);
  unwrap(result, "开机");
  if (journal) await journal.mark(journalKey);
  return true;
}
async function stopInstance(accessKeyId, accessKeySecret, region, instanceId) {
  const journal = requestContext().actionJournal;
  const journalKey = JSON.stringify(["StopInstance", accessKeyId, region, instanceId]);
  if (journal && await journal.has(journalKey)) return;
  const result = await requestWithRetry({
    accessKeyId,
    accessKeySecret,
    endpoint: `ecs.${region}.aliyuncs.com`,
    action: "StopInstance",
    version: ECS_VERSION,
    params: { RegionId: region, InstanceId: instanceId }
  }, 2);
  unwrap(result, "关机");
  if (journal) await journal.mark(journalKey);
  return true;
}
async function getAccountBalance(accessKeyId, accessKeySecret, region, billEndpoint = "") {
  // 余额属于账号级接口，与单台机器所在地域无关，缓存键不掺入地域以节省同账号跨地域子请求预算
  const cacheKey = JSON.stringify([String(accessKeyId || "").trim(), String(accessKeySecret || "").trim(), String(billEndpoint || "").trim()]);
  if (cacheKey && balanceCacheByAk().has(cacheKey)) {
    return balanceCacheByAk().get(cacheKey);
  }
  const result = await fetchAccountBalance(accessKeyId, accessKeySecret, region, billEndpoint);
  if (cacheKey) {
    balanceCacheByAk().set(cacheKey, result);
  }
  return result;
}
async function fetchAccountBalance(accessKeyId, accessKeySecret, region, billEndpoint = "") {
  const endpoints = [];
  if (billEndpoint) {
    endpoints.push(billEndpoint);
  }
  for (const endpoint of BSS_ENDPOINTS) {
    if (!endpoints.includes(endpoint)) {
      endpoints.push(endpoint);
    }
  }
  for (const endpoint of endpoints) {
    try {
      const result = await requestWithRetry({
        accessKeyId,
        accessKeySecret,
        endpoint,
        action: "QueryAccountBalance",
        version: BSS_VERSION,
        params: {}
      }, 1);
      const data = result && result.parsed;
      if (!data || !data.Success) {
        continue;
      }
      const info = data.Data || {};
      if (info.AvailableAmount === void 0 || info.AvailableAmount === null) {
        continue;
      }
      const amount = parseFloat(String(info.AvailableAmount).replace(/,/g, ""));
      if (Number.isNaN(amount)) {
        continue;
      }
      return { amount, currency: info.Currency || "" };
    } catch (error) {
      throwIfCancelled();
      if (error instanceof BudgetExhaustedError) {
        throw error;
      }
      continue;
    }
  }
  return { amount: null, currency: "" };
}
function currentBillingCycle() {
  const now = /* @__PURE__ */ new Date();
  const shanghai = new Date(now.getTime() + 8 * 3600 * 1e3);
  const year = shanghai.getUTCFullYear();
  const month = String(shanghai.getUTCMonth() + 1).padStart(2, "0");
  return `${year}-${month}`;
}
async function getInstanceBill(accessKeyId, accessKeySecret, region, instanceId, billEndpoint = "") {
  const cycle = currentBillingCycle();
  const primaryEndpoint = String(billEndpoint || "").trim() || "business.aliyuncs.com";
  try {
    const result = await requestWithRetry({
      accessKeyId,
      accessKeySecret,
      endpoint: primaryEndpoint,
      action: "DescribeInstanceBill",
      version: BSS_VERSION,
      params: { BillingCycle: cycle, InstanceID: instanceId }
    }, 1);
    const data = result && result.parsed;
    if (data && data.Success) {
      const items = data.Data && data.Data.Items || [];
      const amount = items.reduce((sum, item) => sum + Number(item.PretaxAmount || 0), 0);
      const currency = items.length ? items[0].Currency || "" : "";
      return { amount, currency, scope: "instance" };
    }
  } catch (error) {
    throwIfCancelled();
    if (error instanceof BudgetExhaustedError) {
      throw error;
    }
  }
  const endpoint = String(billEndpoint || "").trim() || "business.ap-southeast-1.aliyuncs.com";
  try {
    const result = await requestWithRetry({
      accessKeyId,
      accessKeySecret,
      endpoint,
      action: "QueryBillOverview",
      version: BSS_VERSION,
      params: { BillingCycle: cycle }
    }, 1);
    const data = result && result.parsed;
    // 原来这里失败也会算出 0，显示成「本月账单 $0.00」；现在失败一律返回 -1（显示「查询失败」）
    if (!data || !data.Success) return { amount: -1, currency: "", scope: "none" };
    const items = data.Data && data.Data.Items && data.Data.Items.Item || [];
    const amount = items.reduce((sum, item) => sum + Number(item.PretaxAmount || 0), 0);
    const currency = items.length ? items[0].Currency || "" : "";
    // 这是整个账号的账单（含 OSS 等其他产品），不是这台机器的，调用方要区分对待
    return { amount, currency, scope: "account" };
  } catch (error) {
    throwIfCancelled();
    if (error instanceof BudgetExhaustedError) {
      throw error;
    }
    return { amount: -1, currency: "", scope: "none" };
  }
}
var CDT_ENDPOINT, CDT_PAGE_SIZE, CDT_MAX_PAGES, CDT_VERSION, ECS_VERSION, BSS_VERSION, BSS_ENDPOINTS, FREE_QUOTA_MAINLAND_GB, FREE_QUOTA_OVERSEAS_GB, OVERSEAS_PREFIXES, RETRY_TIMES, RETRY_DELAY_MS, SUBREQUEST_BUDGET, BudgetExhaustedError, ApiError, balanceCacheByAk;
CDT_ENDPOINT = "cdt.aliyuncs.com";
CDT_PAGE_SIZE = 100;
CDT_MAX_PAGES = 10;
CDT_VERSION = "2021-08-13";
ECS_VERSION = "2014-05-26";
BSS_VERSION = "2017-12-14";
BSS_ENDPOINTS = [
  "business.aliyuncs.com",
  "business.ap-southeast-1.aliyuncs.com"
];
FREE_QUOTA_MAINLAND_GB = 20;
FREE_QUOTA_OVERSEAS_GB = 200;
OVERSEAS_PREFIXES = ["ap-", "us-", "eu-", "me-", "na-", "sa-", "cn-hongkong"];
RETRY_TIMES = 3;
RETRY_DELAY_MS = 2e3;
SUBREQUEST_BUDGET = 42;
BudgetExhaustedError = class extends Error {
  constructor(message = "本轮巡检的子请求预算已用完") {
    super(message);
    this.name = "BudgetExhaustedError";
  }
};
ApiError = class extends Error {
  constructor(message) {
    super(message);
    this.name = "ApiError";
  }
};
balanceCacheByAk = () => requestContext().balanceCache;

export { fetchCdtTrafficPools, getCdtTrafficPools, clearBalanceCache, getSubrequestCount, CDT_MAX_PAGES, CDT_PAGE_SIZE, clearTrafficCache, fetchAllCdtTrafficDetails, ApiError, BSS_ENDPOINTS, BSS_VERSION, BudgetExhaustedError, CDT_ENDPOINT, CDT_VERSION, ECS_VERSION, FREE_QUOTA_MAINLAND_GB, FREE_QUOTA_OVERSEAS_GB, OVERSEAS_PREFIXES, RETRY_DELAY_MS, RETRY_TIMES, SUBREQUEST_BUDGET, acquireSubrequest, balanceCacheByAk, currentBillingCycle, describeRegions, doRequest, fetchAccountBalance, getAccountBalance, getCdtTrafficGb, getFreeQuotaGb, getInstanceBill, getInstanceDetail, getInstanceStatus, isOverseasRegion, isSubrequestBudgetExhausted, isTransient, listInstances, percentEncode2, requestWithRetry, resetSubrequestCount, startInstance, stopInstance, unwrap };
