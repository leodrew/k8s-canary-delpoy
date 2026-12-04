# Ralph Codebase Patterns

> 代理**每一輪都完整讀這份**；`progress.txt` 是給人看的歷史紀錄，代理不讀（見 `ralph/CLAUDE.md` 第 2 步）。
> 所以值得傳給之後輪次的東西只能寫在這裡。寫的時候合併、改寫既有條目，不要一直往下加 ——
> 這份每多 1 KB，之後每一輪都要多付 1 KB。故事專屬的細節留在 progress.txt。
> （2026-11-01 從 progress.txt 開頭的 `## Codebase Patterns` 區段搬過來，內容未改；
> 結尾兩節是從 US-001～US-004 各條目的 Learnings 整理出來的。）

## Codebase Patterns

> 目前的 run 是 ralph/blue-green-routing（US-110～US-118）：track-a 改成 VS 驅動的分階段 blue/green。
> spec 是 tasks/prd-blue-green-routing.md，第 1 節的「不要推翻的結論」要先讀。
> US-110 已改名為 blue/green。檢查裡不寫死顏色：顏色集合推自 Deployment 的 version label，正式色推自 VS `default` 規則
> （[12] colors；[14] 刻意不看 VS，兩色各一份 PDB）；VS subset 必須是其中一色，兩色對稱在 [13b]。
> app 層 pilot 名單已停用（US-112，[12b]）：VS 只剩 primary／default；CANARY-COMPLETE.md 第 5～8 章的舊流程待 US-116 改寫。
> [17]（US-114）：階段靠規則 name 序列判斷；每條規則的 match／headers 是白名單，timeout／retries／port 對照 manifest 的
> `primary`／`default`，pin regex 要等於固定形式，3.4 的每個 yaml 區塊都要是完整 VS 且能歸類。階段 2／2.9 目前一律 FAIL。
> 新增斷言前先看手冊裡有沒有程序（回滾、緊急手段）會產生它要擋的狀態。
> 沒有帳本，事實依據是 CANARY-COMPLETE.md；這是 manifest run，下面「改 manifest 就要加檢查」的條目全部適用。
> - 新的 `== [n] ==` 區段實際上接在最後一個區段之後、`# --- 總結` 之前（[10]～[12] 都在那裡；頂端的「之後的檢查加在這裡」只是說明）。
> - 同一份 manifest 的多項斷言寫成一支 `XXX_SCRIPT` ＋ 第二個參數選 aspect、`for aspect in ...; do check ...`（見 [12] 的 `VS_SCRIPT`）；
>   規則用 `name` 定位，找不到就 FAIL。期望值能從 ConfigMap 推的（如 `app.context-prefix`）就推，CM 清單傳 `"${TRACK_A_CONFIGMAPS[@]}"`。
>   VS 在 `release/30-virtualservice.yaml`（US-113）：整個 track-a 限一份（layer 檢查）；default 以外的規則
>   每個 match 都要 `uri.prefix` == `app.context-prefix`（[12] uri-prefix）。遷移期間不可整個 apply `release/`（4.4）。
> - 寫 Istio/Envoy 行為的註解，review 會逐句對官方頁：只寫查得到的（例：說「HTTPRetry 沒有依 method 過濾的欄位」，不說「retry 不分 method」）。
>   `retryOn: reset` 不是「送達前」才重試（Envoy：disconnect/reset/read timeout），已記為 3.4 的殘餘風險。
> - 斷言除了擋黑名單，也要求「等於目標集合」，否則 `"503"` 之類的值會靜靜通過。


- **This is NOT a code project.** `dev/k8s` holds Kubernetes/Istio YAML, shell scripts and
  Traditional-Chinese markdown. There is no compiler, no test framework, nothing to build.
  The typecheck equivalent is `bash scripts/validate.sh` from the repo root, exit 0 = pass.

- **A story that changes a manifest adds its own assertions to `scripts/validate.sh`, in the same commit.**
  This is the most important rule in this repo. It is what keeps the script green at
  every commit and what stops story N+3 from silently undoing story N. A story that changes a
  manifest but adds no check is not finished.

- **Tooling is thin: node / npm / npx only.** There is NO `kubectl`, NO `yq`, and NO usable
  `python` (only the Microsoft Store stub, which prints an install prompt instead of running).
  Do not try to install them and do not try to reach a cluster — there isn't one.
  YAML is parsed with the local `node_modules/.bin/js-yaml` CLI, pinned as a devDependency.
  Do not use `npx --yes js-yaml`: it needs network on every run and cannot be a quality gate.

- **Git Bash 會竄改傳給 node 的參數 —— `export MSYS2_ARG_CONV_EXCL='*'` 不要拿掉。**
  MSYS2 在把參數交給原生的 node.exe 之前，會把長得像 POSIX 絕對路徑的字串翻譯成
  Windows 路徑：`node -e '...' "/gui_epmmFormQuery"` → node 收到
  `"C:/Program Files/Git/gui_epmmFormQuery"`。這個 repo 的設定值一大半是
  `/gui_epmmFormQuery` 開頭，所以任何把期望值當參數傳進 node 比對的斷言都會永遠
  FAIL，而錯誤訊息會印出 `C:\Program Files`，看起來像是 ConfigMap 被寫壞了。
  改用環境變數傳值也救不了（環境變數的值一樣被轉換，實測）。
  `scripts/validate.sh` 開頭已經關掉整支腳本的轉換；在腳本外面手動跑 `node -e`
  驗證時要自己記得在前面加 `MSYS2_ARG_CONV_EXCL='*'`。

- **Assert on parsed YAML, not on grep.** The interesting content lives inside a ConfigMap's
  `data["application.yml"]` — a YAML document embedded as a string inside another YAML
  document. Parse the outer file, then parse that string, then assert on the object.
  Grepping the raw file gives false passes on commented-out lines (there are several).

- **`canary-manual/CANARY-COMPLETE.md` is the single source of truth for the target state.**
  Read the relevant section before touching any manifest. Section 3.1 explains how config is
  loaded (and why the pod currently cannot start), section 3.5 has the complete target
  ConfigMap, and Appendix C is the required-key list with "what it falls back to if omitted".

- **Five documents under `canary-manual/` carry a "已被取代" banner** (`README.md`, `SOP.md`,
  `SOP-apply-only.md`, `canary-ops-runbook.md`). Do not follow their operational steps —
  they contain instructions that are known to cause an outage (`replicas: 0`, `rollout undo`).
  `pilot-run-guide.md` is deliberately kept: its reader is the end user, not operations.

- **YAML comments here explain WHY, at length.** Look at
  `canary-manual/track-a/release/20-deployment-blue.yaml` for the density to match. A key
  added with no comment saying what breaks without it is off-pattern for this repo.
  Prose and comments are Traditional Chinese.

- **Scope is `dev/k8s` only.** The Spring Boot backend is a separate repo at
  `dev/spring_oauth2_backend`. Never edit it.

- **`scripts/validate.sh` 的擴充方式**（US-001 建立）：腳本裡有一個
  `# 之後的檢查加在這裡` 標記區段，新檢查以 `== [n] 說明 ==` 區段加在那裡、
  總結區塊之前。helper 的呼叫慣例是 `check "<名稱>" <指令> [參數...]`，指令以
  參數陣列直接執行、**不經過 eval**，所以可以原樣傳一整段帶引號的 `node -e` 斷言。
  需要 pipeline 或 shell 語法時再明確包一層 `bash -c`。

- **解析 ConfigMap 內層設定的標準寫法**（從 repo root 執行，node_modules 在 root）：
  `const y=require("js-yaml"); const cm=y.load(fs.readFileSync(f,"utf8"));`
  `const app=y.load(cm.data["application.yml"]);` —— 然後對 `app` 物件下斷言。
  js-yaml CLI 也支援多文件（`---` 分隔）的 YAML，track-b/base 底下就有幾個。

- **刪除設定也要加檢查，而且是反方向的那種。** `assert_cm_key_absent <key> <為什麼不能有>`
  —— key **存在就是失敗**（跟 `assert_cm_key` 相反，那邊空字串算通過、這邊只留一行
  `cors:` 算失敗）。用在已經刪掉的死設定（`app.cors` / `app.sso` / `app.test-endpoints`）：
  它們加回來不會產生任何症狀，所以沒有人會發現加錯了。跑 `BOTH_TRACK_CONFIGMAPS`，
  因為復活最常見的路徑是「從另一個 track 整段複製設定過來」。反向測這類檢查時，
  除了「整塊加回來」還要測「整塊被註解掉」—— 後者必須維持 PASS，那正是它解析 YAML
  而不是 grep 的意義（檔案裡的說明註解本身就含有 `app.cors.*` 這些字，grep 版本永遠 FAIL）。

- **這台機器 `core.autocrlf=true`。** `git add` 噴的 "LF will be replaced by CRLF"
  是正常的、可以忽略；`*.sh` 已由 `.gitattributes` 釘成 LF，之後新增的腳本自動適用。
  但工作目錄裡的 `prd.json` / `progress.txt` 實際上是 LF，程式化改寫時沿用原檔行尾。

- **兩個互相綁定的欄位，要拿它們互相對照，不要各自釘一個常數。** manifest 裡有幾組值
  是必須一致的（`SPRING_CONFIG_LOCATION` 的路徑 ↔ `config` volumeMount 的 `mountPath`；
  US-008 之後還會有 Deployment 引用的 configMap 名字 ↔ ConfigMap 檔案裡的 `metadata.name`）。
  兩邊各自跟寫死的字串比對，只擋得住「兩邊都改錯」；真正會發生的是「改了其中一邊，
  忘了另一邊」。正確寫法是從 manifest 讀出 A、推出 B 應該長什麼樣，再跟實際的 B 比
  —— 任何一邊被單獨改動都會 FAIL。

- **「某個字串不得出現」的檢查，也要解析之後再看，不要 grep 原始檔。** 對 YAML 來說是
  `y.loadAll()` 之後對整份結果 `JSON.stringify` 再找子字串（keys / values 都掃得到，
  註解掃不到）。理由不是潔癖：這個 repo 的慣例就是在改掉一個設定的地方留一整段註解
  解釋「原本是什麼、為什麼那樣是錯的」，所以 grep 版本會被「自己剛寫的說明註解」打到、
  變成永遠 FAIL。對 shell 腳本沒有 parser 可用：照檢查 [15] 的 `CANARY_SH_SCRIPT` ——
  引號感知地剝掉 `#` 註解（`code`），另做一份同長度、引號內容換成空白的 `mask` 給「找函式定義／配對
  大括號」用（否則 `echo "}"` 會讓本體提早結束），比對字串前先拿掉引號與反斜線（`rollout "undo"`）；
  再加一道 runtime（PATH 最前面放假執行檔、記錄被呼叫，配一個正向對照證明假執行檔有生效）補靜態掃描的漏洞。

- **一份 Deployment 屬於哪一軌，以 pod template 的 `version` label 為準**（不是檔名、
  也不是 `metadata.name`）。DestinationRule 是拿它分 subset 的，所以改了它 Istio 立刻
  分不出流量；檔名與物件名稱改了則什麼都不會壞。要從 Deployment 推導「該掛哪一份
  ConfigMap」「該用哪一段設定」時，一律從這個 label 出發。

- **「兩份檔案必須相同」這類斷言，要在註解裡寫明它預期會有壽命、以及到期時該怎麼改。**
  例：track-a 的 `-blue` / `-green` 兩份 ConfigMap 目前 `data` 逐字相同，但 3.5.1
  允許 `csp-policy`、`downstream`／`third-party` 的 `base-url`、`logging.level.*` 分歧。
  沒寫的話，第一個要讓兩色分歧的人會直接把斷言刪掉，兩份從此無聲漂移。
  正確的到期處理是**改寫成「只有那幾個 key 可以不同」**，不是刪掉。

- **`cat > file <<'FRAG'` 寫「內容含 ASCII 單引號」的 fragment 會整段 parse 失敗**
  （`unexpected EOF while looking for matching '`），即使結束標記已經加了單引號。
  validate.sh 的 `XXX_SCRIPT='...'` node 斷言正好都含單引號。那種 fragment 改用 Write
  工具直接寫檔，再用 node 拼接（記得 `.replace(/\r\n/g, "\n")`，腳本是 LF）。
  只有中文與 `${...}` 的 fragment 用 heredoc 沒問題 —— 前幾個 story 就是那樣過的。

- **改名或刪檔之後 grep 一次舊檔名。** 這個 repo 用「完整說明在 `<另一個檔案>` 的同一個
  位置」這種指路註解來避免重複，代價是每次改名都會留下死連結
  （`git mv` 之後 track-b 就有 2 處指向 track-a 的舊檔名）。
- **反向測之前，先確認「壞掉的版本真的寫進檔案了」。** US-006 有一次 `sed` 沒改到任何
  東西，於是閘門照樣 exit 0，看起來像是「這個檢查沒防護力」，其實是根本沒測到。
  改壞之後先 `grep` 一下改動處，再跑 validate.sh。
- **腳本改 manifest 用「文字取代 ＋ 寫回後重新解析自我驗證」，不要 `y.dump()`。**
  這個 repo 的 manifest 有大量中文註解在解釋「為什麼」，dump 一次就全部消失。
  取代前先數過目標行（0 次或 2 次以上都要失敗並說明，不要「有就改、沒有就算了」），
  行尾的 `\r` 用捕獲群組原樣接回去，寫完重新解析確認改到的是預期的那個位置 ——
  最後這步不是多餘：`config-hash` 有一個看起來一樣、實際完全沒作用的位置
  （Deployment 自己的 `metadata.annotations`，不是 pod template 的一部分）。
  找不到目標行時要叫人自己加上那一行連同註解，不要自動插入一個沒有註解的 key。

- **`validate.sh` 裡驗證「會改檔案的腳本」：備份 → 跑 → 比對位元組 → 無條件還原。**
  `mktemp -d` ＋ `cp` ＋ `cmp` 都是 bash 這邊處理，不會踩到 node 看不見 `/tmp` 的坑。
  **不要用 `git diff --quiet`**：它比對 HEAD，工作目錄有任何未 commit 的改動就失敗，
  而「改完 manifest 跑一次 validate.sh」正是這裡的標準工作流程 —— 那會變成一個開發途中
  永遠是紅的檢查，下場跟永遠綠燈的檢查一樣是被無視。還原要無條件做：閘門不改工作目錄。

- **掃 markdown（guide）的檢查共用 validate.sh 的 `GUIDE_FENCE_JS`（OPEN/CLOSE）。** 不要自己再寫一套
  fence 判定：兩套規則一分歧，同一行在 [10] 眼中在區塊裡、在 [11] 眼中在區塊外。guide 的 fence 可能帶縮排、
  帶 info string，也可能長在 blockquote 裡（`> ```yaml`；用 fenceOpen／fenceClose／fenceBody，它們會剝掉 `>` 前綴與縮排）。

- **改了 ConfigMap 的內容就要跑 `bash scripts/sync-config-hash.sh`，並跟 ConfigMap 放
  同一個 commit。** 名稱固定之後，改設定不會改到 pod template → apply 不重啟 →
  Spring 只在啟動時讀一次設定檔 → 設定沒有生效，而且不會報錯。忘了跑會被檢查 [9] 擋下。
  雜湊算的是**解析後**的 `data['application.yml']` 字串（跟叢集端 `kubectl ... | sha256sum`
  一致），不是原始檔位元組 —— 否則改一行註解就會讓全部 pod 滾動重啟。

## review 與工作流的慣例（前兩個 run 累積；只適用 guide 的條目封存在 `ralph/archive/2026-11-28-guide-explainers/patterns.md`）

- **review 的收斂。** 兩輪上限之後才修的東西，下一個 iteration 以同一個 BASE（或「那次修正之前」的 commit）
  再 review 一次即可，不要重做故事、也不要每次從故事起點全量重審 —— 否則永遠找得到新的邊界情況。
  第 2 輪只剩「大聲 FAIL」的判斷題時就收，上限之後再改就又是一段沒 review 的程式。
- **平行的 review／committee 子代理會互相踩檔案**（US-105 實測：兩個 reviewer 同時就地改壞＋還原同一份 DR，一方把另一方改壞的版本當成原檔備份）。
  prompt 裡要求反向測只在 repo 內暫存目錄的**副本**上跑 `node -e "$XXX_SCRIPT" <副本...>`，結束後確認 `git status`。
- **官方頁引文要逐字核對時，抓 raw markdown**（例：`raw.githubusercontent.com/kubernetes/website/main/content/en/docs/...md`）：web-fetch 子代理常只回摘要、不是逐字原文。
  一次 Bash 呼叫裡連跑多次 validate.sh（每次約 20 秒）會撞 120 秒上限，批次反向測用 `run_in_background`。
- **反向測時，先確認改壞的位置真的會被檢查讀到**（例如不在被註解掉的區塊、不在 fence 裡），
  否則「該 FAIL 卻 PASS」看起來像檢查壞了，其實是測錯位置。

### shell／node 的坑（這個 run 踩過的）
- 傳給 `node -e` 的參數以 `-` 開頭會被 node 當成選項吃掉（`bad option`）；測試字串用 `*` 當清單符號。
- 在 bash 的 `node -e '...'` 或 heredoc 裡寫含 `\s`／`\n` 的 regex 或 template literal，跳脫層數會出乎意料
  （實際比對的是 `s*`、寫進檔案的是真換行）。改 validate.sh 的 JS 片段直接用 Edit 工具；
  含單引號的 node 片段用 Write 寫成 repo 內暫存 .js 再跑、跑完刪掉。
- 從 validate.sh 抽出 `XXX_SCRIPT` 做反向測時，用 `node -e "$(cat 抽出的.js)" 參數...`；寫成 `node 抽出的.js` 會讓 argv 位移一格（`slice(1)` 拿到檔名）。
- `GUIDE_FENCE_JS` 包在 bash 單引號裡，在裡面加註解不能出現 ASCII 單引號。
- 用 node 腳本改 guide 時，要寫進檔案的反斜線（如 ``）會在跳脫層裡消失（實測留下空的 ``）；改完 grep／印出該處確認，必要時用 `String.fromCharCode(92)`。
- 用 node 寫 ASCII 圖時，行首的 `` 會在跳脫層消失（US-097 實測）；用 `String.fromCharCode(92)` 組，並用 node 量寬度（CJK／全形算 2）確認各行等寬、行數符合驗收條件，否則 review 兩軸都會抓。
- Bash 工具傳入的 heredoc 裡，連續反斜線可能被減半（US-114：要寫進檔案的 `s` 變成 `s`）。寫完一定 grep 確認，或用 Edit／`String.fromCharCode(92)`。
- Bash 工具裡不要在 heredoc 前面留 `cat > /dev/null;` 之類讀 stdin 的指令 —— 會卡到 timeout。

## 留給特定帳本列的提醒（修到那一列時照做；做完就把該條刪掉）

- US-115：拿掉 [17] 的「不變式尚未實作」擋板與 3.4 階段表下的「還沒寫」附註。階段 2 的 VS 沒有 `primary`：[17] 的 `ref`
  與 [12]（uri-prefix／retry／colors／default-timeout 都 `rule("primary")`）要改取得到的規則，3.4「timeout／retries 對照」一併調整。
- US-116：CANARY-COMPLETE.md 第 5～8 章仍用 stable/canary 當角色名（靠第 0 章的對照註），6.1 的 `x-app-track` 預期值要改成顏色
  （注意兩色 `APP_TRACK` 都是 `stable`，ping／UserInfo 回的 track 分不出顏色）；4.1 (3) 預檢註解仍拿「cookie 比對（L7）」當理由；
  `canary.sh` 停用訊息仍提 `APP_CANARY_ENABLED` 排空流程；
  4.4 回滾段要補一句：發布 pipeline（apply `release/`）要暫停到 `git revert` 之後（US-113 committee nit）。
- US-118：根目錄 `CLAUDE.md` 的 repo 地圖仍寫 `runtime/`、`canary=always` pilot 路由與 [12] 的 pilot `uri.prefix`。
