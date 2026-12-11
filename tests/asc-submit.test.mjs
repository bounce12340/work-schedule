/**
 * 自動送審（tools/asc-submit.mjs）。攔 fetch 當假的 App Store Connect API。
 *
 * 這支腳本**沒辦法在開發機上對真的 Apple 驗**，所以測試守的是「我們這一側的行為」：
 * 送出去的請求形狀與順序、什麼時候該停手、失敗要吵、金鑰不外洩。假 API 的形狀是照官方文件
 * 寫的，真的對不對要等第一次真跑（見 CLAUDE.md）。
 *
 * 守的東西，每一條壞掉都不會有徵兆（只是審核沒送出去，而沒有人會去看）：
 *   1. JWT 形狀與簽章可驗、exp ≤ 20 分鐘；等 build 處理的那一個小時中途要換新 token
 *   2. 等處理完才送；逾時／INVALID 要紅
 *   3. 有東西在審（四種版本狀態、送審中）→ 排隊中，一個寫入都不發
 *   4. 沒有可沿用的版本就建新的；準備中／被退件的版本沿用並換 build
 *   5. 「新功能」每個語系都填；releaseType=AFTER_APPROVAL
 *   6. 錯誤 body 進 log、金鑰與 JWT 不進
 *   7. 補送（catch-up）：比上架中更新才送，挑最新的那個
 *   8. workflow 的開關、排程時間、清金鑰
 *
 * 突變驗證（做過，各自只紅在對的地方）見 PR／commit 說明。
 */
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, verify } from 'node:crypto';
import { readFileSync } from 'node:fs';
import {
  makeJwt, compareVersions, whatsNewFor, WHATS_NEW_ZH, WHATS_NEW_EN, createClient, submitFlow, main, AscError,
} from '../tools/asc-submit.mjs';

const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
const PEM = privateKey.export({ type: 'pkcs8', format: 'pem' });
const BUNDLE = 'com.example.app';

/** 假時鐘：sleep 只是把時間往前撥。 */
function clock(start = 1_800_000_000_000) {
  const c = { t: start, now: () => c.t, sleep: async (ms) => { c.t += ms; } };
  return c;
}

/**
 * 假的 ASC。state 可以在測試裡直接改；calls 記下每個請求（method、path、query、body）。
 * buildStates：這個 build 每被輪詢一次依序回哪個 processingState（最後一個會一直回）。
 */
function fakeAsc(init = {}) {
  const st = {
    versions: [], submissions: [], items: {}, locs: {}, builds: [], preRelease: {},
    buildStates: ['VALID'], buildPolls: 0, calls: [], failOn: null, seq: 100,
    ...init,
  };
  const id = (p) => `${p}${++st.seq}`;
  const json = (data, status = 200) => new Response(JSON.stringify(data), { status });
  async function fetch(url, opts = {}) {
    const u = new URL(url);
    const method = opts.method || 'GET';
    const path = u.pathname;
    const query = Object.fromEntries(u.searchParams);
    const body = opts.body ? JSON.parse(opts.body) : undefined;
    const call = { method, path, query, body, auth: opts.headers?.Authorization };
    st.calls.push(call);
    if (st.failOn) { const r = st.failOn(call); if (r) return r; }
    let m;
    if (method === 'GET' && path === '/v1/apps') return json({ data: [{ id: 'A1', type: 'apps', attributes: { bundleId: query['filter[bundleId]'] } }] });
    if (method === 'GET' && (m = path.match(/^\/v1\/apps\/A1\/appStoreVersions$/))) return json({ data: st.versions });
    if (method === 'GET' && path === '/v1/apps/A1/reviewSubmissions') {
      const want = (query['filter[state]'] || '').split(',');
      return json({ data: st.submissions.filter((s) => want.includes(s.attributes.state)) });
    }
    if (method === 'GET' && path === '/v1/builds') {
      if (query['filter[version]']) {
        const b = st.builds.find((x) => x.attributes.version === query['filter[version]']
          && st.preRelease[x.relationships.preReleaseVersion.data.id] === query['filter[preReleaseVersion.version]']);
        if (!b) return json({ data: [] });
        const state = st.buildStates[Math.min(st.buildPolls++, st.buildStates.length - 1)];
        return json({ data: [{ ...b, attributes: { ...b.attributes, processingState: state } }] });
      }
      const valid = st.builds.filter((b) => b.attributes.processingState === 'VALID');
      return json({ data: valid, included: Object.entries(st.preRelease).map(([pid, version]) => ({ type: 'preReleaseVersions', id: pid, attributes: { version } })) });
    }
    if (method === 'POST' && path === '/v1/appStoreVersions') {
      const v = { type: 'appStoreVersions', id: id('V'), attributes: { ...body.data.attributes, appStoreState: 'PREPARE_FOR_SUBMISSION', createdDate: '2030-01-01' } };
      st.versions.push(v); st.locs[v.id] ??= [{ id: id('L'), attributes: { locale: 'zh-Hant' } }, { id: id('L'), attributes: { locale: 'en-US' } }];
      return json({ data: v }, 201);
    }
    if (method === 'PATCH' && (m = path.match(/^\/v1\/appStoreVersions\/([^/]+)$/))) {
      const v = st.versions.find((x) => x.id === m[1]); Object.assign(v.attributes, body.data.attributes); return json({ data: v });
    }
    if (method === 'PATCH' && (m = path.match(/^\/v1\/appStoreVersions\/([^/]+)\/relationships\/build$/))) {
      st.versions.find((x) => x.id === m[1]).buildId = body.data.id; return new Response(null, { status: 204 });
    }
    if (method === 'GET' && (m = path.match(/^\/v1\/appStoreVersions\/([^/]+)\/appStoreVersionLocalizations$/))) {
      st.locs[m[1]] ??= [{ id: id('L'), attributes: { locale: 'zh-Hant' } }, { id: id('L'), attributes: { locale: 'en-US' } }];
      return json({ data: st.locs[m[1]] });
    }
    if (method === 'PATCH' && (m = path.match(/^\/v1\/appStoreVersionLocalizations\/([^/]+)$/))) {
      for (const list of Object.values(st.locs)) { const l = list.find((x) => x.id === m[1]); if (l) Object.assign(l.attributes, body.data.attributes); }
      return json({ data: {} });
    }
    if (method === 'POST' && path === '/v1/reviewSubmissions') {
      const s = { type: 'reviewSubmissions', id: id('S'), attributes: { state: 'READY_FOR_REVIEW', platform: body.data.attributes.platform } };
      st.submissions.push(s); st.items[s.id] = []; return json({ data: s }, 201);
    }
    if (method === 'POST' && path === '/v1/reviewSubmissionItems') {
      const sid = body.data.relationships.reviewSubmission.data.id;
      const it = { type: 'reviewSubmissionItems', id: id('I'), attributes: {}, relationships: { appStoreVersion: body.data.relationships.appStoreVersion } };
      st.items[sid].push(it); return json({ data: it }, 201);
    }
    if (method === 'GET' && (m = path.match(/^\/v1\/reviewSubmissions\/([^/]+)\/items$/))) return json({ data: st.items[m[1]] || [] });
    if (method === 'PATCH' && (m = path.match(/^\/v1\/reviewSubmissionItems\/([^/]+)$/))) {
      for (const list of Object.values(st.items)) { const i = list.find((x) => x.id === m[1]); if (i) Object.assign(i.attributes, body.data.attributes); }
      return json({ data: {} });
    }
    if (method === 'PATCH' && (m = path.match(/^\/v1\/reviewSubmissions\/([^/]+)$/))) {
      const s = st.submissions.find((x) => x.id === m[1]);
      if (body.data.attributes.submitted) s.attributes.state = 'WAITING_FOR_REVIEW';
      return json({ data: s });
    }
    return json({ errors: [{ title: 'fake: no route', detail: `${method} ${path}` }] }, 404);
  }
  st.fetch = fetch;
  st.writes = () => st.calls.filter((c) => c.method !== 'GET');
  return st;
}

function addBuild(st, version, number, state = 'VALID') {
  const pid = `P-${version}`;
  st.preRelease[pid] = version;
  st.builds.push({ type: 'builds', id: `B-${version}-${number}`, attributes: { version: String(number), processingState: state, expired: false },
    relationships: { preReleaseVersion: { data: { type: 'preReleaseVersions', id: pid } } } });
}
const ver = (versionString, state, extra = {}) => ({ type: 'appStoreVersions', id: `V-${versionString}`, attributes: { versionString, appStoreState: state, createdDate: '2029-01-01', ...extra } });
function setup(init, opts = {}) {
  const st = fakeAsc(init);
  const c = clock();
  const lines = [];
  const client = createClient({ fetch: st.fetch, keyId: 'KEY123', issuerId: 'ISSUER-1', privateKey: PEM, now: c.now, sleep: c.sleep, log: (l) => lines.push(l) });
  const run = (o) => submitFlow({ client, bundleId: BUNDLE, pollMs: 30_000, waitMs: 60 * 60_000, ...o });
  return { st, c, lines, client, run };
}

// ---------------------------------------------------------------- JWT

test('JWT：header／payload 形狀、aud、exp 不超過 20 分鐘、簽章可用公鑰驗證（r||s 格式）', () => {
  const nowMs = 1_800_000_000_000;
  const jwt = makeJwt({ keyId: 'KEY123', issuerId: 'ISSUER-1', privateKey: PEM, nowMs });
  const [h, p, s] = jwt.split('.');
  const head = JSON.parse(Buffer.from(h, 'base64url')), body = JSON.parse(Buffer.from(p, 'base64url'));
  assert.deepEqual(head, { alg: 'ES256', kid: 'KEY123', typ: 'JWT' });
  assert.equal(body.iss, 'ISSUER-1');
  assert.equal(body.aud, 'appstoreconnect-v1');
  assert.equal(body.iat, nowMs / 1000);
  assert.ok(body.exp > body.iat && body.exp - body.iat <= 20 * 60, 'exp 要在 20 分鐘內');
  const sig = Buffer.from(s, 'base64url');
  assert.equal(sig.length, 64, 'ES256 的 JWS 簽章是 64 bytes（r||s），不是 DER');
  assert.ok(verify('sha256', Buffer.from(`${h}.${p}`), { key: publicKey, dsaEncoding: 'ieee-p1363' }, sig));
});

test('等 build 處理的一小時中途要換 token（每個 token 都在 20 分鐘內有效）', async () => {
  const st = fakeAsc();
  const c = clock();
  addBuild(st, '1.3.5', 5);
  st.buildStates = ['PROCESSING', 'PROCESSING', 'PROCESSING', 'PROCESSING', 'PROCESSING', 'VALID'];
  const client = createClient({ fetch: st.fetch, keyId: 'K', issuerId: 'I', privateKey: PEM, now: c.now,
    sleep: async (ms) => c.sleep(ms * 20), log: () => {} });   // 每次輪詢相當於 10 分鐘
  await submitFlow({ client, bundleId: BUNDLE, mode: 'build', version: '1.3.5', build: 5, pollMs: 30_000, waitMs: 3 * 3600_000 });
  const tokens = new Set(st.calls.map((x) => x.auth));
  assert.ok(tokens.size >= 3, `長時間等待要換 token，只看到 ${tokens.size} 種`);
  for (const a of tokens) {
    const t = JSON.parse(Buffer.from(a.split(' ')[1].split('.')[1], 'base64url'));
    assert.ok(t.exp - t.iat <= 1200);
  }
});

// ---------------------------------------------------------------- 版本與文字

test('版本號比較：逐段數字比，不是字串比（1.3.10 > 1.3.9）', () => {
  assert.equal(compareVersions('1.3.10', '1.3.9'), 1);
  assert.equal(compareVersions('1.3.9', '1.3.10'), -1);
  assert.equal(compareVersions('1.4', '1.4.0'), 0);
  assert.equal(compareVersions('2.0.0', '1.99.99'), 1);
});

test('「新功能」文字：zh-Hant 中文、en 英文、其他語系一律英文', () => {
  assert.equal(whatsNewFor('zh-Hant'), '錯誤修正與使用體驗改進。');
  assert.equal(whatsNewFor('en-US'), 'Bug fixes and improvements.');
  assert.equal(whatsNewFor('ja'), WHATS_NEW_EN);
  assert.equal(whatsNewFor('zh-Hans'), WHATS_NEW_EN);
  assert.equal(WHATS_NEW_ZH, '錯誤修正與使用體驗改進。');
});

// ---------------------------------------------------------------- 主流程（build 模式）

test('沒有可沿用的版本：等到 VALID → 建版本 → releaseType → 掛 build → 新功能 → 建送審 → 加項目 → 送出（順序也要對）', async () => {
  const { st, run } = setup({ versions: [ver('1.3.0', 'READY_FOR_SALE')] });
  addBuild(st, '1.3.7', 7);
  st.buildStates = ['PROCESSING', 'PROCESSING', 'VALID'];
  const r = await run({ mode: 'build', version: '1.3.7', build: 7 });
  assert.equal(r.status, 'submitted');
  assert.ok(st.buildPolls >= 3, '要一直等到處理完，不是第一次看到就用');
  const w = st.writes().map((c) => `${c.method} ${c.path.replace(/\/[A-Z]\d+/g, '/:id')}`);
  assert.deepEqual(w, [
    'POST /v1/appStoreVersions',
    'PATCH /v1/appStoreVersions/:id',
    'PATCH /v1/appStoreVersions/:id/relationships/build',
    'PATCH /v1/appStoreVersionLocalizations/:id',
    'PATCH /v1/appStoreVersionLocalizations/:id',
    'POST /v1/reviewSubmissions',
    'POST /v1/reviewSubmissionItems',
    'PATCH /v1/reviewSubmissions/:id',
  ]);
  const create = st.writes()[0].body.data;
  assert.equal(create.attributes.versionString, '1.3.7', '送的是剛打包的那個版本號');
  assert.equal(create.attributes.platform, 'IOS');
  assert.equal(create.relationships.app.data.id, 'A1');
  const created = st.versions.find((v) => v.attributes.versionString === '1.3.7');
  assert.equal(created.buildId, 'B-1.3.7-7', '掛的是剛上傳的 build');
  assert.equal(st.submissions[0].attributes.state, 'WAITING_FOR_REVIEW', '送審真的 submitted=true');
  assert.equal(st.writes().at(-1).body.data.attributes.submitted, true);
});

test('releaseType 一律 AFTER_APPROVAL（建立時與之後的 PATCH 都帶）', async () => {
  const { st, run } = setup();
  addBuild(st, '1.3.7', 7);
  await run({ mode: 'build', version: '1.3.7', build: 7 });
  assert.equal(st.writes()[0].body.data.attributes.releaseType, 'AFTER_APPROVAL');
  const patch = st.writes().find((c) => c.method === 'PATCH' && /appStoreVersions\/[^/]+$/.test(c.path));
  assert.equal(patch.body.data.attributes.releaseType, 'AFTER_APPROVAL');
  assert.equal(st.versions[0].attributes.releaseType, 'AFTER_APPROVAL');
});

test('「新功能」每個語系都填（zh-Hant 中文、en-US 英文、ja 與 zh-Hans 英文），沒有漏的', async () => {
  const { st, run } = setup();
  addBuild(st, '1.3.7', 7);
  st.versions.push(ver('1.3.7', 'PREPARE_FOR_SUBMISSION'));
  st.locs['V-1.3.7'] = ['zh-Hant', 'en-US', 'ja', 'zh-Hans', 'fr-FR'].map((l, i) => ({ id: `L${i}`, attributes: { locale: l } }));
  await run({ mode: 'build', version: '1.3.7', build: 7 });
  const got = Object.fromEntries(st.locs['V-1.3.7'].map((l) => [l.attributes.locale, l.attributes.whatsNew]));
  assert.deepEqual(got, {
    'zh-Hant': '錯誤修正與使用體驗改進。', 'en-US': 'Bug fixes and improvements.', ja: 'Bug fixes and improvements.',
    'zh-Hans': 'Bug fixes and improvements.', 'fr-FR': 'Bug fixes and improvements.',
  });
});

test('沒有任何語系可填「新功能」→ 丟錯（不送出一個沒有文字的審核）', async () => {
  const { st, run } = setup();
  addBuild(st, '1.3.7', 7);
  st.versions.push(ver('1.3.7', 'PREPARE_FOR_SUBMISSION'));
  st.locs['V-1.3.7'] = [];
  await assert.rejects(run({ mode: 'build', version: '1.3.7', build: 7 }), /沒有任何語系/);
  assert.ok(!st.writes().some((c) => c.path === '/v1/reviewSubmissions'), '不能送審');
});

test('準備中（PREPARE_FOR_SUBMISSION）的版本沿用：不新建、換 build、版本號對不上就改成打包的那個', async () => {
  const { st, run } = setup({ versions: [ver('1.3.0', 'READY_FOR_SALE'), ver('1.3.3', 'PREPARE_FOR_SUBMISSION')] });
  addBuild(st, '1.3.7', 7);
  await run({ mode: 'build', version: '1.3.7', build: 7 });
  assert.ok(!st.writes().some((c) => c.method === 'POST' && c.path === '/v1/appStoreVersions'), '不該再建一個版本');
  const v = st.versions.find((x) => x.id === 'V-1.3.3');
  assert.equal(v.attributes.versionString, '1.3.7', '送的版本號要是打包的那個');
  assert.equal(v.buildId, 'B-1.3.7-7');
});

test('被退件（REJECTED／DEVELOPER_REJECTED）的版本：沿用，換上新 build 再送', async () => {
  for (const state of ['REJECTED', 'DEVELOPER_REJECTED']) {
    const { st, run } = setup({ versions: [ver('1.3.7', state)] });
    addBuild(st, '1.3.7', 9);
    const r = await run({ mode: 'build', version: '1.3.7', build: 9 });
    assert.equal(r.status, 'submitted', state);
    assert.equal(st.versions[0].buildId, 'B-1.3.7-9', `${state}：要換成新的 build`);
    assert.ok(!st.writes().some((c) => c.method === 'POST' && c.path === '/v1/appStoreVersions'), state);
    assert.equal(st.submissions.at(-1).attributes.state, 'WAITING_FOR_REVIEW', state);
  }
});

test('被退件後留著的送審（UNRESOLVED_ISSUES）：項目標成 resolved、重用同一份送出，不另建新的', async () => {
  const sub = { type: 'reviewSubmissions', id: 'S1', attributes: { state: 'UNRESOLVED_ISSUES', platform: 'IOS' } };
  const { st, run } = setup({ versions: [ver('1.3.7', 'REJECTED')], submissions: [sub],
    items: { S1: [{ type: 'reviewSubmissionItems', id: 'I1', attributes: {}, relationships: { appStoreVersion: { data: { type: 'appStoreVersions', id: 'V-1.3.7' } } } }] } });
  addBuild(st, '1.3.7', 9);
  await run({ mode: 'build', version: '1.3.7', build: 9 });
  assert.equal(st.items.S1[0].attributes.resolved, true);
  assert.ok(!st.writes().some((c) => c.path === '/v1/reviewSubmissions' && c.method === 'POST'), '不另建新的送審');
  assert.equal(sub.attributes.state, 'WAITING_FOR_REVIEW');
});

test('上次失敗留下沒送出的草稿送審（READY_FOR_REVIEW）：重用，不重複建', async () => {
  const sub = { type: 'reviewSubmissions', id: 'S1', attributes: { state: 'READY_FOR_REVIEW', platform: 'IOS' } };
  const { st, run } = setup({ submissions: [sub], items: { S1: [] } });
  addBuild(st, '1.3.7', 7);
  await run({ mode: 'build', version: '1.3.7', build: 7 });
  assert.ok(!st.writes().some((c) => c.path === '/v1/reviewSubmissions' && c.method === 'POST'));
  assert.equal(st.items.S1.length, 1);
  assert.equal(sub.attributes.state, 'WAITING_FOR_REVIEW');
});

test('已經有一版在審：WAITING_FOR_REVIEW／IN_REVIEW／PENDING_DEVELOPER_RELEASE／PROCESSING_FOR_APP_STORE → 排隊中，一個寫入都不發、不等 build', async () => {
  for (const state of ['WAITING_FOR_REVIEW', 'IN_REVIEW', 'PENDING_DEVELOPER_RELEASE', 'PROCESSING_FOR_APP_STORE']) {
    const { st, run, lines } = setup({ versions: [ver('1.3.0', 'READY_FOR_SALE'), ver('1.3.4', state)] });
    addBuild(st, '1.3.7', 7);
    const r = await run({ mode: 'build', version: '1.3.7', build: 7 });
    assert.equal(r.status, 'queued', state);
    assert.equal(st.writes().length, 0, `${state}：不能有任何寫入`);
    assert.equal(st.buildPolls, 0, `${state}：排隊中不必等 build 處理`);
    assert.ok(lines.some((l) => l.includes('排隊中')), `${state}：log 要寫「排隊中」`);
  }
});

test('送審本身在進行（reviewSubmission 是 WAITING_FOR_REVIEW／IN_REVIEW）→ 排隊中', async () => {
  for (const state of ['WAITING_FOR_REVIEW', 'IN_REVIEW', 'COMPLETING']) {
    const { st, run } = setup({ versions: [ver('1.3.0', 'READY_FOR_SALE')], submissions: [{ type: 'reviewSubmissions', id: 'S1', attributes: { state, platform: 'IOS' } }] });
    addBuild(st, '1.3.7', 7);
    const r = await run({ mode: 'build', version: '1.3.7', build: 7 });
    assert.equal(r.status, 'queued', state);
    assert.equal(st.writes().length, 0, state);
  }
});

test('等的這段時間有人（或別的流程）把版本送進去審了 → 處理完之後再檢查一次，仍然排隊', async () => {
  const { st, run } = setup({ versions: [ver('1.3.0', 'READY_FOR_SALE')] });
  addBuild(st, '1.3.7', 7);
  st.buildStates = ['PROCESSING', 'VALID'];
  const origFetch = st.fetch; let flipped = false;
  st.failOn = (call) => { if (call.path === '/v1/builds' && st.buildPolls >= 1 && !flipped) { flipped = true; st.versions.push(ver('1.3.5', 'WAITING_FOR_REVIEW')); } return null; };
  void origFetch;
  const r = await run({ mode: 'build', version: '1.3.7', build: 7 });
  assert.equal(r.status, 'queued');
  assert.equal(st.writes().length, 0);
});

test('逾時：build 一直沒處理完 → 丟錯並說「逾時」，沒有任何寫入', async () => {
  const { st, run } = setup();
  addBuild(st, '1.3.7', 7);
  st.buildStates = ['PROCESSING'];
  await assert.rejects(run({ mode: 'build', version: '1.3.7', build: 7, waitMs: 5 * 60_000 }), /逾時/);
  assert.equal(st.writes().length, 0);
});

test('build 一直沒出現在 App Store Connect（上傳其實沒成功）→ 同樣逾時而不是當成成功', async () => {
  const { st, run } = setup();
  await assert.rejects(run({ mode: 'build', version: '1.3.7', build: 7, waitMs: 5 * 60_000 }), /逾時/);
  assert.equal(st.writes().length, 0);
});

test('build 被判 INVALID → 丟錯、不送審', async () => {
  const { st, run } = setup();
  addBuild(st, '1.3.7', 7);
  st.buildStates = ['PROCESSING', 'INVALID'];
  await assert.rejects(run({ mode: 'build', version: '1.3.7', build: 7 }), /INVALID/);
  assert.equal(st.writes().length, 0);
});

// ---------------------------------------------------------------- 錯誤與機密

test('送審被 Apple 拒絕：丟 AscError，Apple 回的 body 完整在訊息裡', async () => {
  const { st, run } = setup();
  addBuild(st, '1.3.7', 7);
  st.failOn = (c) => c.method === 'POST' && c.path === '/v1/reviewSubmissionItems'
    ? new Response(JSON.stringify({ errors: [{ code: 'ENTITY_ERROR', detail: '缺少年齡分級（age rating）' }] }), { status: 409 }) : null;
  await assert.rejects(run({ mode: 'build', version: '1.3.7', build: 7 }), (e) => {
    assert.ok(e instanceof AscError);
    assert.equal(e.status, 409);
    assert.match(e.message, /缺少年齡分級/);
    assert.match(e.message, /reviewSubmissionItems/);
    return true;
  });
});

test('金鑰與 JWT 絕不出現在 log，即使 Apple 把 Authorization 與金鑰回吐在錯誤 body 裡', async () => {
  const { st, run, lines } = setup();
  addBuild(st, '1.3.7', 7);
  st.failOn = (c) => {
    if (c.method === 'POST' && c.path === '/v1/reviewSubmissions') {
      return new Response(JSON.stringify({ echo: c.auth, key: PEM }), { status: 400 });
    }
    return null;
  };
  let err;
  await run({ mode: 'build', version: '1.3.7', build: 7 }).catch((e) => { err = e; });
  assert.ok(err);
  const keyBody = PEM.replace(/-----[A-Z ]+-----/g, '').replace(/\s+/g, '');
  const everything = [...lines, err.message, String(err.body)].join('\n');
  const jwts = st.calls.map((c) => c.auth.replace('Bearer ', ''));
  for (const j of jwts) assert.ok(!everything.includes(j), 'JWT 洩漏了');
  assert.ok(!everything.includes(keyBody), '金鑰洩漏了');
  assert.ok(!/BEGIN PRIVATE KEY/.test(everything));
  assert.match(err.message, /\*\*\*/, '被遮蔽的地方要看得出來');
});

test('GET 遇到 5xx 會重試；POST／PATCH 不重試（重送可能寫兩次）', async () => {
  const { st, run } = setup();
  addBuild(st, '1.3.7', 7);
  let n = 0;
  st.failOn = (c) => (c.method === 'GET' && c.path === '/v1/apps' && n++ < 2) ? new Response('boom', { status: 503 }) : null;
  const r = await run({ mode: 'build', version: '1.3.7', build: 7 });
  assert.equal(r.status, 'submitted');
  const { st: st2, run: run2 } = setup();
  addBuild(st2, '1.3.7', 7);
  st2.failOn = (c) => c.method === 'POST' && c.path === '/v1/appStoreVersions' ? new Response('boom', { status: 503 }) : null;
  await assert.rejects(run2({ mode: 'build', version: '1.3.7', build: 7 }), /503/);
  assert.equal(st2.calls.filter((c) => c.method === 'POST' && c.path === '/v1/appStoreVersions').length, 1);
});

test('CLI：失敗回 1 並印 ::error:: 與 Apple 的 body；缺金鑰也回 1；成功回 0；排隊中回 0', async () => {
  const st = fakeAsc({ versions: [ver('1.3.0', 'READY_FOR_SALE')] });
  addBuild(st, '1.3.7', 7);
  const lines = []; const c = clock();
  const env = { ASC_KEY_ID: 'K', ASC_ISSUER_ID: 'I', ASC_KEY_PATH: '/k.p8' };
  const deps = { fetch: st.fetch, log: (l) => lines.push(l), now: c.now, sleep: c.sleep, readFile: () => PEM, pollMs: 1 };
  const argv = ['--mode', 'build', '--bundle-id', BUNDLE, '--version', '1.3.7', '--build', '7'];
  st.failOn = (x) => x.method === 'POST' && x.path === '/v1/reviewSubmissions' ? new Response('{"errors":[{"detail":"PRIVATE-DETAIL-XYZ"}]}', { status: 400 }) : null;
  assert.equal(await main(argv, env, deps), 1);
  assert.ok(lines.some((l) => l.startsWith('::error::') && l.includes('PRIVATE-DETAIL-XYZ')), 'Apple 的 body 要進 log');
  assert.ok(!lines.join('\n').includes(PEM.replace(/-----[A-Z ]+-----/g, '').replace(/\s+/g, '')));

  assert.equal(await main(argv, { ASC_KEY_ID: 'K' }, deps), 1);

  st.failOn = null;
  assert.equal(await main(argv, env, deps), 0);

  st.versions.push(ver('1.3.9', 'IN_REVIEW'));
  lines.length = 0;
  assert.equal(await main(argv, env, deps), 0, '排隊中不是錯');
  assert.ok(lines.some((l) => l.includes('排隊中')));
});

// ---------------------------------------------------------------- catch-up

test('補送：最新的 VALID build 比上架中的新、沒有東西在審 → 送「最新的」那一個（不是列表第一個）', async () => {
  const { st, run } = setup({ versions: [ver('1.3.0', 'READY_FOR_SALE')] });
  addBuild(st, '1.3.5', 5); addBuild(st, '1.3.12', 11); addBuild(st, '1.3.9', 9); addBuild(st, '1.3.12', 12);
  const r = await run({ mode: 'catchup' });
  assert.equal(r.status, 'submitted');
  assert.equal(r.version, '1.3.12');
  assert.equal(r.build, 12, '同版本取 build 號最大的');
  assert.equal(st.versions.find((v) => v.attributes.versionString === '1.3.12').buildId, 'B-1.3.12-12');
});

test('補送：build 不比上架中的新（已經上架過了）→ 什麼都不做', async () => {
  const { st, run, lines } = setup({ versions: [ver('1.3.12', 'READY_FOR_SALE')] });
  addBuild(st, '1.3.12', 12); addBuild(st, '1.3.5', 5);
  const r = await run({ mode: 'catchup' });
  assert.equal(r.status, 'nothing');
  assert.equal(st.writes().length, 0);
  assert.ok(lines.some((l) => l.includes('沒有東西要補送')));
});

test('補送：有東西在審 → 排隊中、不寫入（每天都跑也不會打斷審核）', async () => {
  const { st, run } = setup({ versions: [ver('1.3.0', 'READY_FOR_SALE'), ver('1.3.4', 'IN_REVIEW')] });
  addBuild(st, '1.3.12', 12);
  const r = await run({ mode: 'catchup' });
  assert.equal(r.status, 'queued');
  assert.equal(st.writes().length, 0);
});

test('補送：沒有任何 VALID build（只有處理中的）→ 什麼都不做', async () => {
  const { st, run } = setup({ versions: [ver('1.3.0', 'READY_FOR_SALE')] });
  addBuild(st, '1.3.12', 12, 'PROCESSING');
  const r = await run({ mode: 'catchup' });
  assert.equal(r.status, 'nothing');
  assert.equal(st.writes().length, 0);
});

test('補送：被退件的版本換上最新 build 重送', async () => {
  const { st, run } = setup({ versions: [ver('1.3.0', 'READY_FOR_SALE'), ver('1.3.4', 'REJECTED')] });
  addBuild(st, '1.3.12', 12);
  const r = await run({ mode: 'catchup' });
  assert.equal(r.status, 'submitted');
  const v = st.versions.find((x) => x.id === 'V-1.3.4');
  assert.equal(v.attributes.versionString, '1.3.12');
  assert.equal(v.buildId, 'B-1.3.12-12');
});

// ---------------------------------------------------------------- workflow 的守則

const WF = readFileSync(new URL('../.github/workflows/ios.yml', import.meta.url), 'utf8');

const jobBlock = (name) => {
  const i = WF.indexOf(`\n  ${name}:`);
  assert.ok(i >= 0, `找不到 job ${name}`);
  const rest = WF.slice(i + 1);
  const next = rest.slice(1).search(/\n  [a-z]+:\n/);
  return next < 0 ? rest : rest.slice(0, next + 1);
};

test('workflow：開關是 repo 變數 ASC_AUTO_SUBMIT（預設開，只有 false 才停），送審與補送兩個 job 都要有', () => {
  for (const job of ['submit', 'catchup']) {
    assert.match(jobBlock(job), /^\s+if: .*vars\.ASC_AUTO_SUBMIT != 'false'/m, job);
  }
});

test('workflow：每天排程的時間不在整點、也不在太平洋時間 06:00–09:00', () => {
  const m = WF.match(/schedule:\s*\n\s*-\s*cron:\s*'(\d+)\s+(\d+)\s+\*\s+\*\s+\*'/);
  assert.ok(m, '要有每天一次的 schedule');
  const minute = Number(m[1]), hourUtc = Number(m[2]);
  assert.notEqual(minute, 0);
  assert.notEqual(minute, 30);
  for (const offset of [7, 8]) {   // PDT／PST
    const pacific = (hourUtc - offset + 24) % 24;
    assert.ok(pacific < 6 || pacific >= 9, `UTC ${hourUtc}:${minute} 在太平洋（UTC-${offset}）是 ${pacific} 點`);
  }
});

test('workflow：金鑰檔與暫存跑完一律刪（if: always()）——送審與補送兩個 job 都要，而且金鑰不 echo 進 log', () => {
  for (const job of ['submit', 'catchup']) {
    assert.match(jobBlock(job), /if: always\(\)\s*\n\s*run: rm -rf/, job);
  }
  assert.ok(!/echo\s+"?\$ASC_API_KEY_P8/.test(WF), '金鑰不能 echo 出來');
});
