# 把 index.html 少用的部分拆成按需載入的同源檔案（第一階段：量測與設計）

日期：2026-12-09。狀態：**只有量測與設計，沒有動任何產品程式碼**。

使用者的決定：為了讓 app 開得更快，把 `public/index.html` 裡少用的部分拆成**同源、按需載入**的檔案。
前提因此從「零依賴的單一 HTML 檔」改寫成「**一個入口頁、零第三方依賴**」。

## 0. 結論先講

1. **只靠拆分，換到的很少。** 手機（iPhone 13、CPU 降速 4 倍）冷啟動約 510～560ms 到 DOMContentLoaded，
   把所有「合理可拆」的部分拆走，估計只省 **35～45ms CPU（約 7%）**；桌機省不到 10ms。
   傳輸量可以少約 **60～85KB brotli（約 30～43%）**，但那只在慢網路上才看得見
   （9Mbps 約 55～75ms，1.6Mbps 約 0.3～0.4 秒）。
2. **真正佔大頭的不是 JS 解析，是別的三件事**（見 §2.4）：
   - 導覽請求走 network-first，**每次開啟都要等 HTML 下載或至少重新驗證**：慢速 4G 下是 1.3 秒，佔 DCL 的 80% 以上；
   - 手機上版面配置 140～170ms、樣式計算 35～55ms，與 JS 拆不拆無關；
   - 開機載入畫面最長 3.4 秒（點一下才跳過）：使用者「看到的」開啟時間被它蓋住，**小於 0.4 秒的改善在畫面上看不出來**。
3. **建議**：不要整包照原計畫做。先做第 0 批（不拆任何東西：確認線上 HTML 有沒有真的走 304、決定 SW 策略），
   再做第 1 批（只拆 AI 面板，把整條管線——載入器、版本、SW、測試、iOS——走通），第 2、3 批視重新量測的結果再決定。
   **夥伴（寵物）一律不拆**；agent 工作區是最大的一塊但耦合最重，放在最後而且有退出條件（§7）。
4. 若目標是「開得快」，**優先順序應該是：SW 導覽策略 ＞ 載入畫面時長 ＞ 版面配置成本 ＞ 拆檔**。拆檔的成本（§5、§6）遠大於它的收益。

## 1. 量測方法

- 環境：本機 Chromium 1243（Playwright）、`tools/lib/signed-in.mjs` 過登入閘門、後端 `/api/*` 一律 404（同 tools/ 的慣例）。
  靜態伺服器自己做 brotli（品質 5）、`ETag`、`Cache-Control: public, max-age=0, must-revalidate`（與線上資產一致，已用 curl 對線上確認）。
- 「手機」＝ `devices['iPhone 13']` ＋ `Emulation.setCPUThrottlingRate(4)`；「桌機」＝ 1280×800、不降速。
- 網路：none（本機零延遲）／fast4g（9Mbps、RTT 170ms）／slow4g（1.6Mbps、RTT 150ms）。
  **節流做在伺服器端**（延遲＋限速串流），這樣 service worker 自己發的 fetch 也被節流（CDP 的網路模擬管不到 SW）。
- 冷（cold）＝全新 user-data-dir。暖（warm）＝同一個 user-data-dir 先載入兩次讓 SW 啟用，**關掉瀏覽器再重開**後量測
  （模擬「第二次開 app」；SW 與 HTTP 快取在磁碟上，V8 的記憶體內快取沒有）。每格取 3～5 次中位數。
- 執行階段成本取自 Chrome trace（`devtools.timeline`、`v8`、`disabled-by-default-v8.compile`）：
  `EvaluateScript`、`v8.compile`、`ParseHTML`、`Layout`、`UpdateLayoutTree`、`Paint`。
- 每一區段的解析成本：把區段原始碼包成 `new Function(src + '//unique')` 計時（V8 對內部函式只做 preparse，與實際相同；
  加唯一註解避開編譯快取），手機模式中位數。
- **沒量到的**：Google Fonts（沙盒擋掉，已是 `media="print"` 非阻擋載入，不在關鍵路徑上）、真機 iOS、線上 Worker 的實際回應。

## 2. 量測結果

### 2.1 檔案組成

| 部分 | 原始大小 | 佔比 |
|---|---:|---:|
| `<head>` 開機腳本 | 3.3KB | 0.4% |
| `<style>` | 142.0KB | 17% |
| body 靜態骨架（所有 modal） | 60.8KB | 7% |
| 主 `<script>`（IIFE） | 628.6KB | 75% |
| **index.html 合計** | **834.6KB** | |

傳輸大小：原始 834,596B；gzip(9) 271,384B；**brotli(11) 198,341B**（量測伺服器用 br 品質 5，實測傳輸 226,771B；
Cloudflare 的實際等級未知，比例相同）。

### 2.2 啟動時間（毫秒，中位數）

DCL＝`domContentLoadedEventEnd`。主 script 是 body 尾端的 inline script，所以 DCL ≈ HTML 到齊 ＋ 解析 ＋ 執行 ＋ 第一次 `renderAll()`。

| 情境 | 網路 | HTML 到齊 | **DCL** | EvaluateScript | 其中 v8.compile |
|---|---|---:|---:|---:|---:|
| 桌機 冷 | none | 47 | **151** | 25 | 8.7 |
| 桌機 冷 | fast4g | 403 | **462** | 26 | 9.0 |
| 桌機 冷 | slow4g | 1310 | **1376** | 28 | 9.3 |
| 桌機 暖（新程序，SW 與磁碟快取在） | none | 112 | 176 | 26 | 8.5 |
| 桌機 暖 | slow4g | 1310 | 1366 | 28 | 9.3 |
| 手機 冷 | none | 39 | **558** | 123 | 41.5 |
| 手機 冷 | fast4g | 402 | **720** | 130 | 43.1 |
| 手機 冷 | slow4g | 1309 | **1570** | 148 | 58.6 |
| 手機 暖 | none | 275 | 540 | 123 | 40.1 |
| 手機 暖 | fast4g | 451 | 735 | 124 | 41.8 |
| 手機 暖 | slow4g | 1306 | 1582 | 133 | 42.1 |

手機冷、無網路的 trace 加總（另一次獨立量測）：ParseHTML 200ms（內含 EvaluateScript）、**Layout 288ms**（含載入畫面時）、
UpdateLayoutTree 78ms、Paint 33ms、ParseAuthorStyleSheet 30ms。再量一次比較有無載入畫面：
有 → Layout 170 / Style 55 / Paint 55；無 → Layout 138 / Style 33 / Paint 11；DCL 都是 507～509ms。**載入畫面本身不是成本，版面配置才是。**

**三個要誠實講的觀察：**

1. **「暖」跟「冷」幾乎一樣。** 在量測伺服器上，SW 的 network-first 導覽每次都重新下載完整的 227KB（沒有 304，`st304=0`），
   DCL 與冷啟動相同。SW 快取只在「完全離線」時才被用到。線上 Cloudflare 對靜態資產會回 304（已用 curl 對 `/sw.js` 確認），
   但 `/` 是 `run_worker_first`，經過 `servePage()`（`env.ASSETS.fetch(request)` 會帶著條件標頭）——
   **304 能不能一路穿過去沒有驗證**（要登入才打得到），列為第 0 批的第一件事。
2. 第一次量測我用 `page.reload()` 當「暖」，看到 `EvaluateScript` 從 26ms 掉到 5ms、compile 從 23ms 掉到 0.5ms。
   那是 **V8 同一個程序內的編譯快取**（以原始碼字串為鍵），**不會跨 app 啟動留存**，所以不能算「暖」；上面的表已經改成關掉瀏覽器再開。
   這也是一個值得記下的線索：inline script 沒有持久的程式碼快取；Chromium 對「經 SW `cache.put` 存下的外部 script」有持久的程式碼快取
   （本次沒有量到，iOS WKWebView 是否同樣有效更是未知）。
3. 手機的 EvaluateScript 123ms 之中，只有約 41ms 是 V8 編譯，其餘約 80ms 是**頂層真的在執行**的程式：
   開機時的 `loadState`、`applyLang()`（內含第一次 `renderAll()`）、櫻花與夥伴載入畫面、`initCloudSync`。
   這些都不是「少用的部分」，拆檔省不到。

### 2.3 每一區段的成本（手機、4× 降速、standalone preparse 中位數）

| 區段 | 原始 | brotli | 解析（手機） | 備註 |
|---|---:|---:|---:|---|
| 語言（含 `I18N.en` 約 65KB） | 68.9KB | 22.4KB | 2.3ms（字典物件單獨建構 2.2ms） | 只有英文使用者用得到 |
| agent 工作區（1A/1B） | 61.2KB | 15.7KB | 3.7ms | |
| agent 工作區 3B | 21.2KB | 6.1KB | 0.9ms | |
| 夥伴的小院子（活的夥伴） | 44.3KB | 13.9KB | 3.8ms | |
| 夥伴的畫皮（SVG 畫法） | 35.0KB | 9.3KB | 2.3ms | |
| 訂閱（E2） | 23.9KB | 6.9KB | 1.0ms | |
| 推播（子專案 B） | 14.8KB | 4.6KB | 0.8ms | |
| AI 小幫手 | 13.5KB | 4.3KB | 約 0.5ms | |
| 專案的夥伴（純函式） | 4.9KB | 2.2KB | 約 0.3ms | |
| 全部 41 個區段加總 | 約 630KB | | **30.2ms** | |

**整個主 script 的 preparse 在手機上加總才 30ms，所有候選區段合計約 16ms（桌機約 2.5ms）。**
再加上 HTML tokenizer 少讀約 260KB（ParseHTML 扣掉 EvaluateScript 約 55～70ms，按位元組比例約 20ms），
**拆完的手機 CPU 估計省 35～45ms**。

### 2.4 什麼才是大頭

| 項目 | 手機冷、無網路 | 拆檔能影響嗎 |
|---|---:|---|
| 頂層執行（renderAll、載入畫面、同步） | 約 80ms | 否 |
| 版面配置＋樣式計算 | 約 175～225ms | 否 |
| JS 編譯 | 約 41ms | 只能省約 16ms |
| HTML tokenize | 約 55～70ms | 省約 20ms |
| 網路：HTML 到齊 | 9Mbps：400ms；1.6Mbps：1310ms | 省約 30～43%（見下） |
| 載入畫面（使用者看到的） | 最長 3400ms，點一下才跳過 | 否 |

傳輸量的估算（只算 br 後的位元組、不含額外請求的 RTT）：

- 全拆（含夥伴）約 83KB（42%）；**不含夥伴**約 60KB（30%）：agent 21.8＋訂閱 6.9＋AI 4.3＋I18N 22.4＋推播 4.6。
- 9Mbps 約 55～75ms；1.6Mbps 約 0.3～0.4 秒。**正常 Wi‑Fi／5G 下低於 20ms。**
- 對照：把導覽改成「先端出快取、背景驗證」可以把慢速 4G 的 1.3 秒整段拿掉；拆檔最多拿掉其中的三成。

## 3. 該拆哪些（與不該拆哪些）

「耦合」數字由腳本掃描頂層宣告得出：**被區段外呼叫**＝區段內定義、被外面用到的名字；**用到區段外**＝區段內用到的外部頂層名字。

| 候選 | brotli | 被外面呼叫 | 用到區段外 | 建議 |
|---|---:|---:|---:|---|
| AI 小幫手 | 4.3KB | **1**（`aiInit`） | 16 | **拆**（第 1 批）：最乾淨 |
| 訂閱（E2） | 6.9KB | 6 | 29 | 拆（第 2 批） |
| 推播 | 4.6KB | 5 | 22 | 拆（第 2 批） |
| I18N 英文字典 | 22.4KB | 6（`tr`／`tf`…） | 5 | 拆（第 3 批），但**開機要等它**，見下 |
| agent 工作區＋3B | 21.8KB | **30** | **39** | 最後做，有退出條件（第 4 批） |
| 夥伴的小院子＋畫皮 | 23.2KB | 10 | **51** | **不拆** |
| 分享 | 7.1KB | 7 | 26 | 不拆（成本效益差，共享頁是主要分頁之一） |

### 3.1 AI 小幫手（`// ===== AI 小幫手 =====`）

- 碰到的 IIFE 內部：`majorProjects`、`items`（讀）、`uid`、`today`、`typeLabel`、`ymd`、`tr`／`tf`、`isYmd`、`normalizeTags`、`normalizeSubtasks`、
  `cloudEnabled`、`getAllOccurrences`、`allTagsInUse`、`withUndo`、`deleteWithUndo`。寫入一律經 `commit`（在 `withUndo` 內）。
- 取得方式：模組匯出 `export default function init(api)`；核心傳進**一個凍結的 `api` 物件**，裡面只有函式與**讀取器**
  （`api.items()`、`api.majorProjects()`，因為這些是 IIFE 內會被整個換掉的 `let`，傳值會讀到舊的）。**不掛任何全域**。
  模組開頭 `const { tr, tf, ymd, … } = api;` 解構，狀態一律走讀取器。
- 核心留下的：入口按鈕與 `/api/ai/status` 偵測（約 1KB 的 stub）。**偵測不到就完全不顯示入口**這條不變。
- 首次使用：按下入口 → `lazy('ai')`（回傳 Promise，同一個 Promise 重用）→ 載入完成才打開面板；載入期間按鈕顯示「載入中…」並停用，避免連點。
  另外在第一次繪製後的 idle（`requestIdleCallback`，沒有就 `setTimeout 2000`）預先載入，使用者按下去時通常已經在了。
- 失敗：`console.error('模組載入失敗', name, e)`，並在面板入口位置寫一行字「AI 小幫手載入失敗，請檢查網路後再試」，按鈕恢復可再按（重試時清掉失敗的 Promise）。

### 3.2 訂閱（E2）與推播

- 訂閱用到 `NATIVE`、`SITE_ORIGIN`、`nativePlugin`、`looksNativeShell`、`nativeDiag`、`PLAN_LIMITS`、`sessionExpired`、`cloudRefresh`、`accountMe` 等；
  **且與 agent 的帳號頁區塊互相呼叫**（`agentBuildConnSettings`、`histLoad`…），所以要在第 4 批之前或同批處理那條交叉。
- 被外面呼叫的 6 個（`subMsg`、`subLoadProducts`、`subPushEntitlements`、`renderAccountView` 內的呼叫…）：
  其中 `subPushEntitlements` 在**回到前景**與**啟動**時被呼叫（app 專用）。這兩處要留在核心，並以 `NATIVE` 判斷後才 `await lazy('sub')`；
  網頁版永遠不載入這個模組的**購買**部分（Paddle 的結帳頁本來就是 `subscribe.html`）。
- 推播的 `pushPrefs`／`syncPushBtns` 在帳號頁開啟時才需要；`acctGotoNotify`／`acctGotoSection` 被信裡的 `#notify` 呼叫（啟動與 `hashchange`），
  **這兩個函式留在核心**，只把原生權限與 APNs 註冊那一半搬走。
- 載入時機：進入「我的帳號」分頁、或 `NATIVE` 啟動時（idle 預載）。失敗：帳號頁那一區塊顯示一行說明＋`console.error`；
  **app 的 `subPushEntitlements` 失敗不跳紅字**（同原本「靜默失敗是刻意的」，但要 `console.error`）。

### 3.3 I18N 英文字典

- 內容：`const I18N = { en: {…} }`，約 65KB 原始。`tr(s)` 查不到就回中文，所以**中文使用者永遠不需要它**。
- 難點：**英文使用者的第一次繪製就要它**（`applyLang()` 在 `renderAll()` 前）。三個選項：
  1. 啟動時若 `lang==='en'` 先 `await import`（開機尾段變 async，只有英文走這條）。head 的開機腳本已經會讀 `localStorage`，
     可以在 head 就對英文使用者插入 `<link rel="modulepreload">`，讓字典與 HTML 的下載**重疊**，幾乎不增加等待。**採用這個。**
  2. 先畫中文、字典到了再重畫：會閃一次中文，不採用。
  3. 留在核心：沒有收益。
- 動到的內部：`tr`／`tf`／`weekName`／`WEEK_NAMES`／`LANG`／`LANG_KEY` 與 `applyLang`。`tr`／`tf` 留在核心（`tests/shadow.test.mjs` 保護的名字），
  只有字典物件搬走；模組 `export const en = {…}`，核心 `I18N.en = mod.en`。**不要把 `tr` 本身搬進模組**（421 處呼叫、遮蔽事故的歷史）。
- 失敗：字典載不到時 `console.error`，畫面退回中文，狀態列一行「英文語言檔載入失敗，暫時顯示中文」（降級可以，沉默不行）。
- **這是唯一會讓某一類使用者變慢的拆法**（英文使用者多一個請求，靠 modulepreload 抵銷）。

### 3.4 agent 工作區（含 3B）——最大、也最難

- 被外面呼叫 30 個、用到外面 39 個。這 30 個裡：
  - **純函式必須留在核心**：`AGENT_BAR_STATUS`、`agentLateDays`、`agentMilestoneStatus`、`agentEl`、`agentJson`（甘特圖與長條記號同步會用，
    而且 `tests/agent3.test.mjs` 從 `〈預測與里程碑（純函式）〉` 抽出來與伺服器逐欄比對）。
  - **同步回傳 DOM 的建構器**：`agentTaskStatusControls`、`agentBuildTaskMeta`、`agentFillRowLabel`、`agentBuildMilestones`、`agentBuildPrBoard`、
    `agentBuildBrief`、`agentBuildTimeline`、`riskBuild`、`pshareBuild`、`agentBuildConnSettings`…它們被 `buildTaskTable`／`buildGanttChart`／
    `renderAccountView` **同步**呼叫並把結果塞進 DOM。模組沒載入時不能同步回傳。
- 做法：核心為每個建構器留一個 **facade**（約 30 行），回傳一個空的佔位元素（`display:none` 或固定高度的 `.agent-slot`），
  模組到了之後呼叫真正的建構器並 `replaceWith`。這個模式**與既有的 `agentRenderInbox`（資料沒變不重畫）相容**，但要小心：
  `refreshGanttChart()` 會就地重畫，facade 要記得「已載入就直接同步建構」（模組載入後 `mods.agent` 有值，facade 走同步路徑，只有第一次是佔位）。
- 所以這一批的真正成本不是搬檔案，是 **30 個 facade＋佔位的版面穩定性**（不能讓甘特頁因為模組到了而跳動）。加上 idle 預載，實際上大多數情況模組比使用者進入專案頁更早到。
- 沒有 agent 連線的使用者（絕大多數）也會下載它（預載），**只是不在關鍵路徑上**；若要連預載都省，可以只在 `/api/mcp/connections` 非空或使用者進入專案頁時才載。
- 載入失敗：專案頁的 agent 區塊位置顯示一行「agent 工作區載入失敗」＋`console.error`；**核心的甘特圖、勾選、狀態徽章（純函式部分）不受影響**。

### 3.5 為什麼不拆夥伴

- 用到外面 51 個名字（遊戲化引擎、櫻花、`renderGanttView`、agent 的好幾個函式…），且 `bootSakuraPlay`／`bootPetsPlay`／`bootSkipWire`
  **在開機載入畫面就要用**（那是第一個畫面）；夥伴卡在甘特頁每次勾選都要就地換（〈勾完最後一件，牠要當場長大〉）。
- 這一塊是 CLAUDE.md 裡「最近在動、事故最多」的區域；為了 23KB brotli、約 6ms 手機 CPU 不值得。

### 3.6 其他一併可以考慮、但不在清單上的

- CSS 有 142KB，其中 agent／夥伴／AI／訂閱專用的規則約 25KB 以上（粗估）。**樣式拆出去會造成「模組沒到時畫面沒有樣式」**，
  必須與對應的 JS 模組同批、同版本號，並接受佔位元素在模組到達前沒有樣式。**建議不做**（收益小、風險是無樣式內容閃爍）。
- body 的 modal 骨架（61KB）：多數 modal 預先寫死在 markup 裡（CLAUDE.md 的既有規則），改成動態注入要動到所有 `getElementById`。**不做**。

## 4. 載入機制與版本方案

### 4.1 機制

- 每個模組是一個 **ES module**，`export default function init(api)`；核心用 `import('/m/<name>.<hash>.js')` 載入。
  不掛全域、不用 `<script src>` ＋ 註冊表（那會需要一個全域）。
- 核心有一個 `lazy(name)`：`const mods = {}`、`const loading = {}`；同一模組只發一次請求；失敗時清掉 Promise 讓下次可重試；
  `lazy` 本身與失敗處理在核心內（約 40 行）。
- **模組是嚴格模式**，而現在的 IIFE 不是（沒有 `'use strict'`）。搬過去的程式碼可能依賴 sloppy 行為（隱含全域、區塊內函式宣告提升、`this`）。
  第 1 批要用 `node --check` 以 module 目標編譯，並且瀏覽器走一遍；這是一個**必須逐批驗證**的語意差異。
- **api 物件的規則**：只放函式與讀取器；凍結（`Object.freeze`）；模組內**不得**把 `api.xxx` 的結果快取在模組頂層（`items()` 會被整個換掉）。

### 4.2 版本與快取：不能讓舊 index.html 配新模組

問題：靜態資產不看查詢字串，`/m/agent.js?v=2` 與 `?v=1` 是同一個檔案。部署之後，**開著的舊分頁**再去要 `/m/agent.js` 會拿到新版——舊核心配新模組，正是要避免的狀況。

方案（沒有 build step、也不引任何工具）：

1. **檔名帶內容雜湊**：`public/m/agent.ab12cd34.js`（sha256 前 8 碼）。核心裡有一份**清單**
   `const MODULES = { ai: 'ab12cd34', … }`，由 `tools/stamp-modules.mjs`（零相依，開發者在改模組之後跑一次）重寫檔名與清單。
   檔名＝內容，所以永遠不會有「同名不同內容」。
2. **`tests/modules.test.mjs`＋CI 檢查**：清單裡每個雜湊都對得上實際檔案的內容雜湊、`public/m/` 沒有清單外的檔案、反過來也成立。忘了 stamp 就紅（同 `check-sw-version` 的精神：寫在文件裡的規則會被忘記，寫成檢查的不會）。
3. **SW**：`install` 時依清單**預先快取所有模組**（現有的 `PRECACHE` 是靜態清單，這裡要由構建出的清單產生——見下），
   `/m/` 走 **cache-first**（檔名帶雜湊，永遠不過期）；`activate` 清快取時**保留上一代**（`CACHE` 與 `CACHE-1`），
   這樣開著的舊分頁（舊核心、舊雜湊）仍然從上一代快取拿得到它要的模組。
4. **預先快取同時解決離線**：PWA 的承諾是離線可用；沒有預先快取的話，沒開過專案頁的人離線時點專案頁，agent 模組就不存在。
5. **SW 的清單從哪來**：`sw.js` 本身是靜態檔。讓 `stamp-modules.mjs` 同時把雜湊清單寫進 `sw.js` 的一個常數區塊，並把 `CACHE` 版本號加一
   （`check-sw-version` 本來就要求動到 `public/*.html` 必須動 sw.js，這裡讓它自動化）。
6. **舊分頁 404 的最後防線**：若模組請求失敗（雜湊檔已不在、SW 也沒有），`lazy` 的失敗路徑除了 `console.error` 與畫面上一行字，
   還要提供「**有新版本，按此重新整理**」按鈕——先 `flushPendingWrites()`，**不自動重整**（使用者可能正在打字）。

不採用的：`?v=` 查詢字串（上面講的原因）、ES module 的 import map（iOS 版本相依、也要有一份清單）、`Cache-Control: immutable`（Worker 資產的標頭不歸我們控制，而且 SW cache-first 已經等價）。

### 4.3 與 SW 導覽策略的關係（第 0 批）

模組拆出去之後，**導覽請求仍是 network-first**，index.html 變小（約 140KB br）所以每次開啟要重新下載的東西少了，
但**比例上它仍是最大的一塊**。第 0 批要決定的是：導覽要不要改成「stale-while-revalidate」。
CLAUDE.md 已記錄代價（部署後要多開一次才看得到新版），而且有一個與本設計相容的緩解：
`index.html` 內有模組清單，SWR 端出舊 index.html 時它請求的是**舊雜湊**——在上一代快取裡，一致。這是拆檔設計讓 SWR 變得更安全的一點。
**這是產品決定，由使用者裁決**，本文件不預設。

## 5. 影響面清單（逐項）

| 項目 | 需要的改動 |
|---|---|
| 會抽區段的測試（`occurrence`／`merge`／`richtext`／`shadow`／`holidays`／`deps`／`absence`／`game`／`pet`／`conflict`／`agent*`／`plan`／`mcp` 共約 15 支） | 全都用 `readFileSync('../public/index.html')` ＋ `// ===== 名稱 =====` 抽。**被搬走的區段只有 AI、訂閱、推播、I18N、agent 的 UI 部分**；這些大多**沒有被任何測試抽取**（`agent3` 抽的是留在核心的純函式、`pet` 抽的是不搬的〈專案的夥伴〉）。要做的是：新增 `tests/lib/frontend-src.mjs`，提供 `frontendSource()`（index.html ＋ `public/m/*.js` 串接，模組內的區段註解保持原樣）與 `section(name)`，讓之後有人想測被搬走的區段時抽得到。**不要改既有測試的行為**，只在確實會找不到區段時才改它的來源讀取。 |
| `tests/shadow.test.mjs`（`FILES = ['index.html','login.html','admin.html']`） | 加入 `public/m/*.js`。模組是**獨立的 scope**：要掃的是兩件事——(1) 模組內部的區域變數遮蔽模組自己的頂層函式；(2) **遮蔽從 `api` 解構進來的名字**（`tr`／`tf`／`ymd`…；同樣的 bug class）。第二點需要讓測試把模組頂層的 `const { … } = api` 解構名單視為「受保護的頂層名字」。同時核心側新增的 facade 名字也在原本的掃描範圍內。 |
| `tools/check-syntax.mjs`（`FILES`，只編譯 inline script） | 加 `m/*.js`，以 **module 目標**編譯（寫暫存 `.mjs` 後 `node --check`）；找不到任何模組檔時要大聲失敗（避免空斷言）。 |
| `tools/check-sw-version.mjs`（`WATCHED` 正規式） | 加 `public/m/.+\.js`：動到模組必須動 `sw.js` 的 `CACHE`。與 §4.2 第 5 點的自動化互補（人手忘記 stamp 時由它擋）。 |
| `tools/smoke.mjs` 的假伺服器（`makeServer`） | 目前 `assets.has(path)` 一律回 `text/html`（第 463 行）——**模組會被當 HTML 送出，`import()` 會因 MIME 失敗**。要加 `/m/` 規則、`text/javascript`；並讓假後端能對特定模組回 404／斷線，以走失敗路徑。另外要斷言「模組請求不帶 cookie 也成功」「離線（`context.setOffline`）時已預先快取的模組仍能載入」。smoke 現有斷言有幾處讀 `index.html` 原始碼靜態比對（英文口頭禪必須是 `I18N.en` 的 key）——改讀 `frontendSource()`。 |
| `tools/check-contrast.mjs`／`check-deps.mjs`／`check-ambience.mjs`／`check-mobile.mjs` | 這些走真的瀏覽器，不會直接受影響；**但要先確認它們走到的畫面已經載入模組**（agent 那一輪、英文那一輪）：等 `lazy()` 完成再量，否則量到的是佔位元素（〈永遠不會執行的斷言〉）。 |
| `public/sw.js` | §4.2：`PRECACHE` 加模組清單、`/m/` cache-first、保留上一代快取、`CACHE` 升版。 |
| `mobile/scripts/prepare-www.mjs`（`appFiles = ['index.html','privacy.html','terms.html']`） | 複製 `public/m/` 整個目錄到 `mobile/www/m/`；並**驗證**：index.html 的 `MODULES` 清單每個雜湊檔都在 `www/m/`（缺了就 `process.exit(1)`，同它現在檢查〈原生外殼〉的作法）；`www/m/` 沒有清單外的檔案。 |
| `.github/workflows/ios.yml` 的 decide 步驟 | 目前只認 `^(public/(index|privacy|terms)\.html|mobile/)`。**加上 `public/m/`**，否則「只動了模組」不會觸發打包，TestFlight 上的 app 會比線上舊而沒有人發現。 |
| iOS（`capacitor://localhost`） | 模組路徑用 `/m/…`（根相對），在 `capacitor://localhost/m/…` 與網頁都能解析。**待驗證**：WKWebView 的自訂 scheme 對 `import()` 與 `text/javascript` MIME 的支援（Capacitor 的 scheme handler 依副檔名給 MIME，理論上可以；模擬器就能驗，不必等 TestFlight）。app 內沒有 SW，版本一致性由「整包打包」保證。 |
| `wrangler.jsonc` `run_worker_first` | **`/m/*` 不要列入**。模組不含任何使用者資料（程式碼本身在公開 repo 裡），不需要經過登入 302；列入反而讓每個模組請求多一次 D1 session 查詢。未登入的人因此能下載模組，但他本來就能讀 repo。**測試**：加一條斷言 `run_worker_first` 不含 `/m/`，以及模組檔案不含任何 `/api/` 回應的內容或 token（掃描即可）。 |
| `src/index.js` | 不需要改（`/m/*` 由資產層直接供應）。要確認 `servePage` 不會攔 `/m/…`：它只攔 `run_worker_first` 列出的路徑。 |
| file:// 閘門 | `gatedAtBoot` 時**不載入任何模組**（閘門與 `loginGateShow` 在核心）。`lazy()` 在 `location.protocol==='file:'` 時直接 reject 並說明，不去碰網路（`import()` 在 file:// 會因跨來源被擋，而靜默變成「功能不見」）。`tools/smoke.mjs` 的 file:// 兩輪要加斷言：沒有任何 `/m/` 請求、沒有 console.error。 |
| CLAUDE.md、`README.md`、`README.zh-TW.md`、`工作排程確認系統_專案說明.md` | 改寫〈專案性質〉〈前提〉：「零依賴的單一 HTML 檔」→「一個入口頁＋按需載入的同源模組、零第三方依賴」；〈檔案內部結構〉的區段表加上模組；〈驗證方式〉加上 modules 檢查。 |
| 新增 `tools/stamp-modules.mjs`、`tests/modules.test.mjs` | §4.2。`modules.test` 另外做 **雙向比對**（同 `check-native-plugin`）：核心 facade 呼叫的每個模組匯出名都存在於該模組；模組用到的每個 `api.xxx` 都存在於核心傳進去的 api 物件。 |

## 6. 風險與回退

| 風險 | 說明 | 緩解 |
|---|---|---|
| 舊 index.html 配新模組 | §4.2 | 內容雜湊檔名＋SW 預快取＋保留上一代；失敗時說出來並給重新整理鈕 |
| **第一次使用要等** | 按下按鈕才開始載入 → 慢網路上 1～2 個 RTT 的停頓 | idle 預載；按鈕有載入中狀態；smoke 斷言「第一次繪製後 2 秒內模組已載入」 |
| 同步呼叫變非同步 | agent 的 30 個函式（§3.4）；一個漏掉的同步呼叫就是 `x is not a function` 或畫面上少一塊 | facade 全部列在 `modules.test` 的雙向比對裡；每一批在瀏覽器把路徑真的走一次（CLAUDE.md〈驗證方式〉第 0 條） |
| 嚴格模式差異 | 模組是 strict，IIFE 不是 | 每批 `node --check` module 目標＋瀏覽器走一遍；搬的時候不順手重構 |
| `api` 讀到舊狀態 | 傳值而非讀取器（`items`、`ganttProjects` 會被整個換掉） | 凍結的 api＋讀取器；`shadow.test` 守解構名；模組內禁止頂層快取（review 規則） |
| 遮蔽事故再現 | 解構進來的名字被區域變數遮蔽 | §5 的 shadow.test 擴充 |
| 離線 | 沒預快取就等於功能消失 | §4.2 第 3、4 點；smoke 的離線斷言 |
| iOS | 自訂 scheme 的 `import()`、打包忘了複製、decide 沒觸發 | §5 的三條；先在模擬器驗證；`prepare-www` 缺檔即失敗 |
| **維運複雜度** | 多了 stamp 步驟、清單、雙向檢查；新人改模組忘了 stamp | CI 會紅（不是文件提醒）；`stamp-modules` 一個指令 |
| 收益不如預期 | §0 | 每批之後重新量測，有退出條件（§7） |

**回退計畫**：每一批是**單獨一個 PR**，只搬一個區段，且搬出去的程式碼逐字不變。
- 批內回退：`git revert` 該 PR 即可（模組檔案與清單、facade 同在一個 PR；SW 的 `CACHE` 版本號因此再升一次，舊的預快取自然被清掉）。
- 線上緊急：因為舊模組檔名是雜湊，已經載入舊核心的分頁不受影響；新核心若壞掉，revert 之後 deploy，下一次導覽就會拿回舊版。
- 資料不受影響：這個改動**不碰 `STORAGE_VERSION`、不碰 snapshot、不碰任何端點**。
- 第 1 批設計成「整條管線走通但只拆最小的東西」，就是為了讓最大的風險（版本、SW、iOS、測試）在最便宜的區段上先暴露。

## 7. 批次順序

| 批 | 內容 | 預期收益（brotli） | 退出條件 |
|---|---|---:|---|
| **0** | **不拆任何東西**：(a) 用一個真的登入的 session 確認線上 `/` 的條件請求是否走 304（DevTools Network），量測並記錄；(b) 把量測腳本整理成 `tools/measure-startup.mjs`（不在 CI，同 `measure-board`）；(c) 裁決 SW 導覽策略（SWR 與否）；(d) 裁決載入畫面時長／預設是否可跳過。 | 視裁決 | 若 (a)(c)(d) 已經解決使用者的「慢」，**就此停止，不進第 1 批** |
| **1** | 載入器 `lazy()`、`stamp-modules`、`modules.test`、SW 預快取與上一代保留、iOS 的 `prepare-www` 與 decide、smoke 假伺服器與離線斷言；**只搬 AI 小幫手**（4.3KB） | 約 4KB（收益不是目的，是走通管線） | 管線任何一環在 iOS 模擬器或離線斷言上走不通 → 回退並重新評估整個方向 |
| **2** | 訂閱（E2）＋推播 | 約 11KB | 重新量測：第 1＋2 批合計 br 少 < 10% 且手機 DCL 少 < 15ms → **停止**，不做第 3、4 批 |
| **3** | I18N 英文字典（modulepreload） | 約 22KB（中文使用者） | 英文使用者的 DCL 不得比現在慢（量測英文那一輪） |
| **4**（選做） | agent 工作區＋3B（facade ＋佔位） | 約 22KB | 專案頁勾選、狀態徽章、長條記號、PR 看板在模組未到時的版面不跳動（`check-mobile`、smoke）；任何一項做不到就不做 |
| 不做 | 夥伴、分享、CSS、modal 骨架、日曆、occurrence 引擎、富文字、同步 | | |

每一批結束都以同一支量測腳本重跑 §2 的表，並把結果附在該 PR 說明裡。

## 8. 驗收目標（可量測）

以 §2.2 的表為基準，同一台機器、同一支腳本、每格 3～5 次中位數。

| 指標 | 基準 | 第 3 批完成後 | 第 4 批完成後 |
|---|---:|---:|---:|
| index.html brotli(11) | 198.3KB | **≤ 150KB（-24%）** | ≤ 130KB（-34%） |
| 手機冷 DCL（none） | 558ms | ≤ 530ms（-5%） | ≤ 520ms |
| 手機冷 DCL（slow4g） | 1570ms | ≤ 1300ms | ≤ 1200ms |
| 手機 EvaluateScript | 123ms | ≤ 112ms | ≤ 108ms |
| 桌機冷 DCL（none） | 151ms | 不得變慢（±10ms） | 同左 |
| **英文使用者**手機冷 DCL | （第 3 批前量一次） | **不得比基準慢** | 同左 |
| 第一次繪製後 2 秒內，各模組已載入 | — | 100%（smoke 斷言） | 同左 |
| 離線（SW 啟用後）所有模組可用 | — | 100%（smoke 斷言） | 同左 |
| 模組載入失敗 | — | 畫面有一行說明＋`console.error`，核心功能不受影響（smoke 斷言） | 同左 |
| `npm test`、`check-syntax`、`check-sw-version`、smoke 全部、`wrangler deploy --dry-run` | 全綠 | 全綠 | 全綠 |
| iOS 模擬器 | — | 模組可載入（先於 TestFlight 驗證）、九個探針不變 | 同左 |

**誠實的期望值**：上表的 CPU 數字是「只要拆得乾淨就一定拿得到」的下限，大約是使用者感受不到的量級（手機約 30ms）。
如果驗收後使用者仍覺得「不夠快」，原因幾乎一定在 §2.4 列的另外三件事。

## 9. 本文件刻意沒有涵蓋的替代方向（供裁決時比較）

- **整個主 script 外部化成帶雜湊的單一檔案**（`app.<hash>.js`）＋ SW cache-first：index.html 縮到約 200KB 原始（CSS＋骨架）、
  JS 以不可變快取、並有機會取得 Chromium 的持久程式碼快取（§2.2 觀察 2，未量測）。收益比「拆少用的部分」大，
  但等於放棄「一個檔案」這個前提的另一半，且 20 幾支測試的抽取方式都要改。**若本案第 0 批後仍決定要動檔案結構，這個比 §3 的拆法更值得量。**
- 載入畫面改成預設可立即跳過／縮短（純產品決定，零工程風險）。
- 版面配置成本（手機約 140～170ms）：先用 trace 找出是哪一次 `renderAll()` 的哪個區塊最貴（可能與〈響應速度〉已排除／已做的 `content-visibility` 有關）。
