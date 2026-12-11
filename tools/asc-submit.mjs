#!/usr/bin/env node
/**
 * 把 App Store Connect 上已處理完的 build 自動送審（審核通過後自動上架）。
 *
 * 零相依：JWT 用 node:crypto 自己簽（ES256），請求用全域 fetch。
 * 設計與驗收見 CLAUDE.md〈iOS app〉與 docs 裡的自動送審那一列；測試在 tests/asc-submit.test.mjs
 * （攔 fetch 當假的 ASC API）。這支腳本**沒辦法在開發機上對真的 Apple 驗**，第一次真跑就是驗收。
 *
 * 兩種模式：
 *   build    剛上傳的那一個（--version 與 --build 都要給）：等它處理完 → 送審。
 *   catchup  不管是哪一次上傳的：找最新的 VALID build，比「上架中」更新、而且沒有東西在審才送。
 *            每天一次的排程用它，確保「最後一次合併」不會因為當時前一版還在審而卡住。
 *
 * 用法：
 *   ASC_KEY_ID=… ASC_ISSUER_ID=… ASC_KEY_PATH=AuthKey.p8 \
 *   node tools/asc-submit.mjs --mode build --bundle-id com.example.app --version 1.3.42 --build 42
 *   node tools/asc-submit.mjs --mode catchup --bundle-id com.example.app
 *
 * 結束碼：0＝送出了、或「排隊中／沒有需要送的」（都不是錯）；1＝失敗（Apple 回的錯誤 body 會印出來）。
 *
 * 不確定、要等第一次真跑才知道的地方（照官方文件與社群回報寫的）：
 *   - 版本狀態欄位：同時讀 appStoreState 與 appVersionState（新舊兩個欄位名都可能出現）。
 *   - 被退件的送審（UNRESOLVED_ISSUES）：重用原本那份送審、把項目標成 resolved 再送出；
 *     Apple 不允許在 UNRESOLVED_ISSUES 時另建新送審。這條路徑沒有官方文件背書。
 *   - 第一個版本沒有「新功能」欄位，PATCH whatsNew 會被 Apple 拒絕——App 必須先手動上架過一版。
 */
import { sign } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

export const API = 'https://api.appstoreconnect.apple.com';
const JWT_TTL_SEC = 15 * 60;            // Apple 上限 20 分鐘
const JWT_REFRESH_MS = 10 * 60 * 1000;  // 等 build 處理最多一小時，token 要中途換

// 「新功能」的泛用文字。每個語系都要填，不認得的語系一律英文。
export const WHATS_NEW_ZH = '錯誤修正與使用體驗改進。';
export const WHATS_NEW_EN = 'Bug fixes and improvements.';
export function whatsNewFor(locale) {
  return String(locale || '').toLowerCase().startsWith('zh-hant') ? WHATS_NEW_ZH : WHATS_NEW_EN;
}

// 版本狀態（appStoreState／appVersionState 的值）
export const BUSY_VERSION_STATES = new Set([
  'WAITING_FOR_REVIEW', 'IN_REVIEW', 'PENDING_DEVELOPER_RELEASE', 'PROCESSING_FOR_APP_STORE',
  'PENDING_APPLE_RELEASE', 'ACCEPTED',
]);
export const EDITABLE_VERSION_STATES = new Set([
  'PREPARE_FOR_SUBMISSION', 'DEVELOPER_REJECTED', 'REJECTED', 'METADATA_REJECTED', 'INVALID_BINARY',
  'READY_FOR_REVIEW',
]);
export const LIVE_VERSION_STATES = new Set([
  'READY_FOR_SALE', 'PREORDER_READY_FOR_SALE', 'REPLACED_WITH_NEW_VERSION', 'REMOVED_FROM_SALE',
  'DEVELOPER_REMOVED_FROM_SALE',
]);
// reviewSubmission 的狀態
const BUSY_SUBMISSION_STATES = new Set(['WAITING_FOR_REVIEW', 'IN_REVIEW', 'COMPLETING', 'CANCELING']);
const OPEN_SUBMISSION_STATES = ['READY_FOR_REVIEW', 'UNRESOLVED_ISSUES', ...BUSY_SUBMISSION_STATES];

const b64url = (buf) => Buffer.from(buf).toString('base64url');

/** ES256 JWT。ieee-p1363 是 JWS 要的 r||s 格式（node 預設是 DER，Apple 會拒絕）。 */
export function makeJwt({ keyId, issuerId, privateKey, nowMs = Date.now(), ttlSec = JWT_TTL_SEC }) {
  const iat = Math.floor(nowMs / 1000);
  const head = b64url(JSON.stringify({ alg: 'ES256', kid: keyId, typ: 'JWT' }));
  const body = b64url(JSON.stringify({ iss: issuerId, iat, exp: iat + ttlSec, aud: 'appstoreconnect-v1' }));
  const sig = sign('sha256', Buffer.from(`${head}.${body}`), { key: privateKey, dsaEncoding: 'ieee-p1363' });
  return `${head}.${body}.${b64url(sig)}`;
}

/** "1.3.42" → [1,3,42]；比較時缺的位數當 0。 */
export function parseVersion(v) {
  return String(v).split('.').map((n) => parseInt(n, 10) || 0);
}
export function compareVersions(a, b) {
  const x = parseVersion(a), y = parseVersion(b);
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (x[i] || 0) - (y[i] || 0);
    if (d) return d < 0 ? -1 : 1;
  }
  return 0;
}

export class AscError extends Error {
  constructor(message, { status, method, path, body } = {}) {
    super(message);
    this.name = 'AscError';
    this.status = status; this.method = method; this.path = path; this.body = body;
  }
}

/**
 * ASC API 的薄包裝：簽 token（快過期就換）、非 2xx 丟 AscError 並帶著 Apple 的 body、
 * GET 遇到 5xx／連線錯誤重試。`log` 一律經過遮蔽——金鑰與 JWT 不可能出現在輸出裡，
 * 即使 Apple 把 Authorization 標頭回吐在錯誤 body 裡。
 */
export function createClient({ fetch: fetchImpl = globalThis.fetch, keyId, issuerId, privateKey, now = Date.now,
  sleep = (ms) => new Promise((r) => setTimeout(r, ms)), log = console.log }) {
  const secrets = new Set();
  const keyBody = String(privateKey || '').replace(/-----[A-Z ]+-----/g, '').replace(/\s+/g, '');
  if (keyBody) secrets.add(keyBody);
  if (privateKey) secrets.add(String(privateKey).trim());
  const redact = (s) => {
    let out = String(s);
    for (const secret of secrets) {
      if (!secret) continue;
      // 同時遮蔽 JSON 跳脫過的樣子（換行變成 \n）——Apple 的錯誤 body 是 JSON
      for (const v of new Set([secret, JSON.stringify(secret).slice(1, -1)])) out = out.split(v).join('***');
    }
    return out;
  };
  const safeLog = (...a) => log(redact(a.join(' ')));

  let token = null, tokenAt = 0;
  function getToken() {
    const t = now();
    if (!token || t - tokenAt >= JWT_REFRESH_MS) {
      token = makeJwt({ keyId, issuerId, privateKey, nowMs: t });
      tokenAt = t;
      secrets.add(token);
    }
    return token;
  }

  async function request(method, path, body) {
    const url = path.startsWith('http') ? path : API + path;
    const attempts = method === 'GET' ? 3 : 1;
    let lastErr;
    for (let i = 0; i < attempts; i++) {
      let res;
      try {
        res = await fetchImpl(url, {
          method,
          headers: { Authorization: `Bearer ${getToken()}`, 'Content-Type': 'application/json' },
          body: body === undefined ? undefined : JSON.stringify(body),
        });
      } catch (e) {
        lastErr = new AscError(`連線失敗 ${method} ${path}: ${redact(e && e.message || e)}`, { method, path });
        if (i < attempts - 1) { await sleep(2000); continue; }
        throw lastErr;
      }
      const text = await res.text();
      if (res.ok) return text ? JSON.parse(text) : null;
      lastErr = new AscError(`Apple 回應 ${res.status} ${method} ${path}：${redact(text)}`,
        { status: res.status, method, path, body: redact(text) });
      if (res.status >= 500 && i < attempts - 1) { await sleep(2000); continue; }
      throw lastErr;
    }
    throw lastErr;
  }
  return { request, log: safeLog, redact, sleep, now };
}

const q = (params) => {
  const u = new URLSearchParams();
  for (const [k, v] of Object.entries(params)) u.set(k, v);
  return `?${u}`;
};
const stateOf = (res) => res.attributes?.appVersionState || res.attributes?.appStoreState || '';

async function findApp(client, bundleId) {
  const r = await client.request('GET', `/v1/apps${q({ 'filter[bundleId]': bundleId, limit: '2' })}`);
  const apps = (r.data || []).filter((a) => !a.attributes?.bundleId || a.attributes.bundleId === bundleId);
  if (apps.length !== 1) throw new Error(`用 bundle id「${bundleId}」找 App，找到 ${apps.length} 個（應該剛好 1 個）`);
  return apps[0];
}

async function listVersions(client, appId, platform) {
  const r = await client.request('GET',
    `/v1/apps/${appId}/appStoreVersions${q({ 'filter[platform]': platform, limit: '50' })}`);
  return r.data || [];
}

async function listOpenSubmissions(client, appId, platform) {
  const r = await client.request('GET',
    `/v1/apps/${appId}/reviewSubmissions${q({
      'filter[platform]': platform, 'filter[state]': OPEN_SUBMISSION_STATES.join(','), limit: '50' })}`);
  return r.data || [];
}

/** 一眼看出現況：有沒有東西在審、能重用的版本、上架中的最高版本。 */
async function inspect(client, appId, platform, targetVersion) {
  const [versions, submissions] = await Promise.all([
    listVersions(client, appId, platform), listOpenSubmissions(client, appId, platform)]);
  let busy = null;
  for (const v of versions) {
    if (BUSY_VERSION_STATES.has(stateOf(v))) { busy = `版本 ${v.attributes.versionString} 是 ${stateOf(v)}`; break; }
  }
  if (!busy) {
    const s = submissions.find((x) => BUSY_SUBMISSION_STATES.has(x.attributes?.state));
    if (s) busy = `送審 ${s.id} 是 ${s.attributes.state}`;
  }
  const editable = versions.filter((v) => EDITABLE_VERSION_STATES.has(stateOf(v)));
  editable.sort((a, b) => String(b.attributes.createdDate || '').localeCompare(String(a.attributes.createdDate || '')));
  const reuse = editable.find((v) => v.attributes.versionString === targetVersion) || editable[0] || null;
  let liveMax = null;
  for (const v of versions) {
    if (LIVE_VERSION_STATES.has(stateOf(v)) && (liveMax === null || compareVersions(v.attributes.versionString, liveMax) > 0)) {
      liveMax = v.attributes.versionString;
    }
  }
  return { busy, reuse, liveMax, submissions };
}

/** 等指定版本＋build 號的 build 處理成 VALID。逾時、被判 INVALID／FAILED 都丟錯。 */
async function waitForBuild(client, appId, { version, build, platform, waitMs, pollMs }) {
  const start = client.now();
  for (;;) {
    const r = await client.request('GET', `/v1/builds${q({
      'filter[app]': appId, 'filter[preReleaseVersion.version]': version, 'filter[version]': String(build),
      'filter[preReleaseVersion.platform]': platform, limit: '5' })}`);
    const b = (r.data || [])[0];
    if (b) {
      const st = b.attributes?.processingState;
      if (st === 'VALID') {
        if (b.attributes?.expired) throw new Error(`build ${version} (${build}) 已過期，不能送審`);
        return b;
      }
      if (st === 'INVALID' || st === 'FAILED') throw new Error(`build ${version} (${build}) 處理結果是 ${st}，送不了審`);
      client.log(`build ${version} (${build}) 處理中：${st}`);
    } else {
      client.log(`App Store Connect 還看不到 build ${version} (${build})，等它出現`);
    }
    if (client.now() - start >= waitMs) {
      throw new Error(`等了 ${Math.round(waitMs / 60000)} 分鐘 build ${version} (${build}) 仍沒有處理完（逾時）`);
    }
    await client.sleep(pollMs);
  }
}

/** catch-up：最新的 VALID build（版本號、再來 build 號最大的那個）。 */
async function newestValidBuild(client, appId, platform) {
  const r = await client.request('GET', `/v1/builds${q({
    'filter[app]': appId, 'filter[processingState]': 'VALID', 'filter[expired]': 'false',
    'filter[preReleaseVersion.platform]': platform, include: 'preReleaseVersion', limit: '200' })}`);
  const pre = new Map((r.included || []).filter((x) => x.type === 'preReleaseVersions').map((x) => [x.id, x.attributes.version]));
  let best = null;
  for (const b of r.data || []) {
    const version = pre.get(b.relationships?.preReleaseVersion?.data?.id);
    if (!version) continue;
    const cur = { build: b, version, number: parseInt(b.attributes?.version, 10) || 0 };
    if (!best || compareVersions(cur.version, best.version) > 0
      || (compareVersions(cur.version, best.version) === 0 && cur.number > best.number)) best = cur;
  }
  return best;
}

async function setWhatsNew(client, versionId, versionString) {
  const r = await client.request('GET', `/v1/appStoreVersions/${versionId}/appStoreVersionLocalizations${q({ limit: '200' })}`);
  const locs = r.data || [];
  if (!locs.length) throw new Error(`版本 ${versionString} 沒有任何語系可以填「新功能」——App Store Connect 上要先有一個語系的版本資料`);
  for (const l of locs) {
    const locale = l.attributes?.locale;
    await client.request('PATCH', `/v1/appStoreVersionLocalizations/${l.id}`,
      { data: { type: 'appStoreVersionLocalizations', id: l.id, attributes: { whatsNew: whatsNewFor(locale) } } });
  }
  client.log(`「新功能」已填 ${locs.length} 個語系：${locs.map((l) => l.attributes?.locale).join(', ')}`);
}

async function submitVersion(client, appId, versionId, platform, submissions) {
  let sub = null, items = [];
  // 先找已經開著、而且就是這個版本的送審（上次失敗留下的草稿、或被退件的那一份）
  for (const s of submissions.filter((x) => ['READY_FOR_REVIEW', 'UNRESOLVED_ISSUES'].includes(x.attributes?.state))) {
    const r = await client.request('GET', `/v1/reviewSubmissions/${s.id}/items${q({ limit: '50' })}`);
    const its = r.data || [];
    if (its.some((i) => i.relationships?.appStoreVersion?.data?.id === versionId)) { sub = s; items = its; break; }
  }
  if (sub) {
    client.log(`重用已開著的送審 ${sub.id}（${sub.attributes.state}）`);
    if (sub.attributes.state === 'UNRESOLVED_ISSUES') {
      for (const i of items) {
        await client.request('PATCH', `/v1/reviewSubmissionItems/${i.id}`,
          { data: { type: 'reviewSubmissionItems', id: i.id, attributes: { resolved: true } } });
      }
    }
  } else {
    // 還有一份沒送出的草稿（READY_FOR_REVIEW）時 Apple 不讓另建新的，改在那一份加項目
    sub = submissions.find((x) => x.attributes?.state === 'READY_FOR_REVIEW') || null;
    if (!sub) {
      const c = await client.request('POST', '/v1/reviewSubmissions', { data: { type: 'reviewSubmissions',
        attributes: { platform }, relationships: { app: { data: { type: 'apps', id: appId } } } } });
      sub = c.data;
    }
    await client.request('POST', '/v1/reviewSubmissionItems', { data: { type: 'reviewSubmissionItems', relationships: {
      reviewSubmission: { data: { type: 'reviewSubmissions', id: sub.id } },
      appStoreVersion: { data: { type: 'appStoreVersions', id: versionId } } } } });
  }
  await client.request('PATCH', `/v1/reviewSubmissions/${sub.id}`,
    { data: { type: 'reviewSubmissions', id: sub.id, attributes: { submitted: true } } });
  return sub.id;
}

/**
 * 主流程。回傳 { status: 'submitted' | 'queued' | 'nothing', ... }；失敗直接丟例外。
 * mode=build 需要 version 與 build；mode=catchup 不需要。
 */
export async function submitFlow({ client, mode, bundleId, version, build, platform = 'IOS',
  waitMs = 60 * 60 * 1000, pollMs = 30 * 1000 }) {
  const log = client.log;
  const app = await findApp(client, bundleId);
  log(`App：${bundleId}（${app.id}）模式：${mode}`);

  const queued = (reason) => {
    log(`::notice::排隊中——${reason}。這次不打斷、不送審；之後每天的補送（或下一次打包）會接手`);
    return { status: 'queued', reason };
  };

  let pre = await inspect(client, app.id, platform, version);
  if (pre.busy) return queued(pre.busy);

  let target;   // { version, build(resource) , number }
  if (mode === 'build') {
    if (!version || !build) throw new Error('mode=build 需要 --version 與 --build');
    const b = await waitForBuild(client, app.id, { version, build, platform, waitMs, pollMs });
    target = { version, build: b, number: build };
    pre = await inspect(client, app.id, platform, version);     // 等的這段時間可能有別的東西送進去審了
    if (pre.busy) return queued(pre.busy);
  } else {
    const best = await newestValidBuild(client, app.id, platform);
    if (!best) { log('沒有任何 VALID 的 build，沒有東西可送'); return { status: 'nothing', reason: 'no valid build' }; }
    if (pre.liveMax !== null && compareVersions(best.version, pre.liveMax) <= 0) {
      log(`最新的 VALID build 是 ${best.version} (${best.number})，不比上架中的 ${pre.liveMax} 新，沒有東西要補送`);
      return { status: 'nothing', reason: 'not newer than live' };
    }
    target = best;
    log(`補送：最新的 VALID build 是 ${best.version} (${best.number})，上架中最高是 ${pre.liveMax ?? '（沒有）'}`);
  }

  // 找或建立這個版本號的 appStoreVersion
  let versionRes = pre.reuse;
  if (versionRes) {
    log(`沿用版本 ${versionRes.attributes.versionString}（${stateOf(versionRes)}）`);
  } else {
    const c = await client.request('POST', '/v1/appStoreVersions', { data: { type: 'appStoreVersions',
      attributes: { platform, versionString: target.version, releaseType: 'AFTER_APPROVAL' },
      relationships: { app: { data: { type: 'apps', id: app.id } } } } });
    versionRes = c.data;
    log(`建立版本 ${target.version}`);
  }
  const attrs = { releaseType: 'AFTER_APPROVAL' };
  if (versionRes.attributes?.versionString !== target.version) attrs.versionString = target.version;  // 送的一定是打包的那個版本號
  await client.request('PATCH', `/v1/appStoreVersions/${versionRes.id}`,
    { data: { type: 'appStoreVersions', id: versionRes.id, attributes: attrs } });
  await client.request('PATCH', `/v1/appStoreVersions/${versionRes.id}/relationships/build`,
    { data: { type: 'builds', id: target.build.id } });
  log(`已掛上 build ${target.version} (${target.number})，審核通過後自動上架`);
  await setWhatsNew(client, versionRes.id, target.version);

  const subId = await submitVersion(client, app.id, versionRes.id, platform, pre.submissions);
  log(`已送審：版本 ${target.version}（build ${target.number}），送審 ${subId}`);
  return { status: 'submitted', version: target.version, build: target.number, versionId: versionRes.id, submissionId: subId };
}

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith('--')) out[a.slice(2)] = argv[++i];
  }
  return out;
}

/** CLI 入口，回結束碼。`deps` 給測試注入。 */
export async function main(argv, env = process.env, deps = {}) {
  const log = deps.log || console.log;
  const args = parseArgs(argv);
  let client;
  try {
    const keyId = env.ASC_KEY_ID, issuerId = env.ASC_ISSUER_ID;
    let privateKey = env.ASC_API_KEY_P8;
    if (!privateKey && env.ASC_KEY_PATH) privateKey = (deps.readFile || ((p) => readFileSync(p, 'utf8')))(env.ASC_KEY_PATH);
    if (!keyId || !issuerId || !privateKey) throw new Error('缺少 ASC_KEY_ID／ASC_ISSUER_ID／金鑰（ASC_KEY_PATH 或 ASC_API_KEY_P8）');
    if (!args['bundle-id']) throw new Error('缺少 --bundle-id');
    const mode = args.mode || 'build';
    if (mode !== 'build' && mode !== 'catchup') throw new Error(`--mode 只能是 build 或 catchup（收到 ${mode}）`);
    client = createClient({ fetch: deps.fetch, keyId, issuerId, privateKey, now: deps.now, sleep: deps.sleep, log });
    await submitFlow({ client, mode, bundleId: args['bundle-id'], version: args.version, build: args.build,
      platform: args.platform || 'IOS',
      waitMs: args['wait-minutes'] ? Number(args['wait-minutes']) * 60000 : undefined,
      pollMs: deps.pollMs });
    return 0;
  } catch (e) {
    const msg = client ? client.redact(e.message) : String(e.message);
    log(`::error::送審失敗：${msg}`);
    return 1;
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  main(process.argv.slice(2)).then((code) => process.exit(code));
}
