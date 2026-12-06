# 設計：Before（axios 直打 API）→ After（Spring Boot BFF Gateway）＋ blue/green 上線步驟

狀態：**設計，尚未落地。** 不動 manifest；落地時另開一輪，照 §7 的清單做。

- **圖**
  - `tasks/bff-gateway-before-after.excalidraw`：架構的 before／after、遷移步驟。
  - `tasks/bff-gateway-release-phases.excalidraw`：上線步驟（休息 → 1 → 2 → 2.9 → 3）× 三種情境。
  - `tasks/bff-gateway-interim-cookie.excalidraw`：過渡期 (b)，cookie 版的架構、上線階段 × 三種情境（§1.1）。
  - `tasks/bff-gateway-interim-header.excalidraw`：過渡期 (b′)，header 版的架構、上線階段、顏色交錯、pin／split 的完整路徑與 release 實例（§1.2–§1.4）。
  - `tasks/bff-gateway-release-phases-interim-header.excalidraw`：過渡期 (b′) 的上線步驟（休息 → 1 → 2 → 2.9 → 3 → 收尾）× 三種情境、一列一個 commit（§1.5）。
  - `tasks/bff-cookie-expiry-cases.excalidraw`：`epmm-track` cookie 到期會怎樣：四個時鐘、按下按鈕之後的共同路徑、例外情況 A–G（§1.6）。
- **事實依據**
  - `canary-manual/CANARY-COMPLETE.md`：3.3、3.4、3.5.1、附錄 A／C。
  - BFF 原始碼 `dev/spring_oauth2_backend/backend`（唯讀）。
- **review 紀錄**（agent-team-review，四個鏡頭：Correctness、Adversary、Security、Repo rules）
  - 第一輪：4 票 REJECT。
  - 第二輪：Security APPROVE，其餘 3 票 REJECT。
  - 第二輪的發現都已修進本文，見 §9。依 skill 規定，修正迴圈最多兩輪，所以**第二輪的修正沒有再經 review**。
- **取代的舊文件**
  - `design-paired-colour-release.md` 的「每色一個 host」「base-url 配對」：改成本文的單一 host ＋ `x-track`。
  - `design-bff-code-and-direct-api.md` 的 B 和 cookie 版（§1.0）：只是過渡期的作法。

## 0. 已確認的事實

| 事實 | 出處 |
|---|---|
| BFF 是 Spring Boot **4.2.0**，servlet 版（`spring-boot-starter-webmvc`）。上層 `dev/CLAUDE.md` 寫的 3.4.5 已經過時 | `backend/pom.xml` |
| `/rs/**` 有 XHR 401 契約：session 失效回 401，不回 302（fetch 跟不了 302 到 Keycloak 的轉址） | `SecurityConfig.java:327,337` |
| expired-session 檢查用 `startsWith(contextPrefix + "/rs/")` 判斷，所以已經涵蓋 `/rs/api` | `SecurityConfig.java:317` |
| token 存在以 principal 為 key 的 in-memory store，不是存在 session 裡。現有 3 個 refresher | `TokenRefreshConfig.java:24`、`TokenRefreshFilter`、`ScheduledTokenRefreshTask` |
| CSRF：`/rs/**` 已經由 Spring 預設強制，只有 logout 豁免 | `SecurityConfig.java:303-306` |
| BFF VS 的每條規則（primary、to-、pin-、split）：`timeout: 15s`、`perTryTimeout: 4s`、`retryOn: reset,connect-failure,refused-stream` | `30-virtualservice.yaml`、3.4 |
| `/rs/**` 目前沒有任何 controller，瀏覽器的 API 呼叫都是 axios 直打 | 附錄 A.3 |
| 使用者已接受的風險：過渡期 API 沒有驗證（內網）；之後改成由 BFF 帶 SSO token 去打 | 2026-12-05 決定 |

## 1. Before（現況）

- 瀏覽器 → BFF：頁面、`main.dart.js`、user info。同 origin，有 `epmm-track` pin。
- 瀏覽器 → API：axios 跨 origin、要 CORS、沒有 token、沒有 cookie，**只有正式色**。

**問題：**
- **後端沒辦法 pilot。** axios 的請求不帶任何顏色資訊，pilot 驗到的是「新前端 ＋ 正式 API」（A.3 後果 #1）。
- API 沒有驗證（已接受的風險）。

**過渡期（After 上線前）：**
- **(b) 已選定（2026-12-05，§1.1）：cookie 版，接受前後端不成對。**
  - `epmm-track-<env>`、最窄的共同上層 Domain、前端只改一行 `withCredentials`。
  - 換到的是「後端可以 pilot」；代價是整段期間 API 必須同時相容新舊兩版前端（跟 (a) 一樣）。
  - After 上線後要整套拆掉。
- **(b′) 備案（未採用，§1.2）：前端小改版。** 共用的 axios interceptor 讓每個 API 請求帶上頁面自己的顏色 `x-track`。BFF 的 VS 不用動、不需要 withCredentials，正常流程前後端成對（不成對的窗口見 §1.2）。前端可以改的時候再升級。
- **(b) 與 (b′) 的對照：** pin、split 在哪裡做、兩版 API 的 VS 並排、新使用者的完整路徑見 §1.3；(b′) 的 release 實例見 §1.4。
- **(a) 對照：不做。** 前端照 3.4 發布；後端用沒有 pilot 的權重 split；API 一樣要相容新舊兩版前端。**這段期間後端沒有 pilot。**

### 1.1 過渡期 (b) 詳細設計：cookie 版（已選定，2026-12-05）

> 使用者選定本節的作法，接受前後端不成對的風險。前端可以小改時的升級路徑見 §1.2 的備案 (b′)。

圖：`tasks/bff-gateway-interim-cookie.excalidraw`。

**這一節取代什麼**
- `design-bff-code-and-direct-api.md` §1.0 的第一版，以及它的圖 `bluegreen-direct-api-cookie.excalidraw`（已過時）。

**使用者的決定**
- 接受 withCredentials 的風險。
- cookie 的 scope 用「最窄的共同上層 Domain ＋ 名稱帶環境」。

**Review 紀錄**（agent-team-review，詳見本節最後的「Review 紀錄」）
- 第一版：BLOCK。
- 修正版第一輪：CHANGES REQUESTED，有 8 項 Important。
- 修正版第二輪：CHANGES REQUESTED，7 項 Important。使用者選定本節後已修正或改列為接受的風險，見本節最後。

**先講結論：(b) 讓後端可以 pilot，但前後端不成對是常態，不是例外。**
- SPA 的版本在**載入那一刻**就固定了。
- axios 每次呼叫則是看**當下**那顆 cookie 選 API 的顏色。
- 兩者不同步，所以從**階段 2 開始**就會有已開著的頁面出現「前端版本 ≠ API 版本」，而且沒有錯誤訊息。
  - 最大的一群：休息與階段 1 時期載入、沒有 cookie 的頁面。到階段 2／2.9，它的下一個 BFF 請求被 `split` 種下 cookie（2.9 一定是 green），之後 axios 就打 API 新色：**舊前端 ＋ 新 API**。
  - 其他時間點見下面的「不成對的時間窗」。
- 因此 (b) 的**整段期間**有一條硬性要求，跟 (a) 一樣：**API 新版必須相容現行前端**（expand／contract），**新前端打到舊 API 時也不能寫壞資料**。
- pilot 只驗得到成對的組合，驗不到不成對的組合，所以這條要求**沒有閘門擋**，是接受的風險。緩解：寫進後端的 release checklist（expand／contract、API 契約測試要同時跑新舊兩版前端的呼叫）。
- (b) 跟 (a) 比，換到的只是「後端可以 pilot」。要完全成對，前端要小改（§1.2 的 (b′)）或等 After。

**cookie：只改 3.4 現有那一顆的名稱和屬性，不多發一顆**

```
Set-Cookie: epmm-track-<env>=<色>; Domain=<shared-parent>; Path=/; Max-Age=28800; HttpOnly; Secure; SameSite=Lax
```
- **名稱帶環境**，例如 `epmm-track-prd`。目的：dev／stg／prd 共用上層網域時，才不會互相串色。
  - `<env>` 從哪裡來，見 §6 的待決事項。這個 repo 目前只有一套 track-a manifest（一份 `30-virtualservice.yaml`），沒有分環境的 overlay。
  - 如果 dev／stg 也從這個 repo 部署，它們會發出同一個名字，等於沒防到串色。所以要先確認：這套 manifest 只代表一個環境，還是要先做分環境的 overlay。
- **`Domain`**：用 BFF 和 API 兩個 host 最窄的共同上層，不用整個 `.example.com`。實際值見 §6 的待決事項。
- **`Path=/`**：API 的路徑不在 `/gui_epmmFormQuery` 底下，維持 3.4 原本的 Path 的話，瀏覽器打 API 時不會送這顆 cookie。
  - 代價：這顆 cookie 也會送到 `<shared-parent>` 底下的其他服務。值只是一個顏色，不算洩漏。
  - 反方向也要知道：前端開了 `withCredentials`，瀏覽器打 API 時會帶上**所有**作用在 `<shared-parent>`（或更上層網域）的 cookie，例如公司 SSO 的 cookie。API 用不到它們，但它們會進 API 與 gateway 的 access log，所以這兩邊的 log 不要記 `Cookie` header。`__Host-JSESSIONID` 是 host-only，不受影響。
- **發的時機照 3.4**：只有 `to-green` 和 `split` 發，`primary` 和 pin 不發。BFF VS 的 pin regex 改成比對新名稱。
- **改名只在「休息」狀態做**，單獨一個 commit。
  - 舊的 `epmm-track` 沒有任何規則會比對，會自然失效。
  - 休息狀態下沒有人依賴 pin，所以不會有人被換色。

**前端：只改一行 `axios.defaults.withCredentials = true`**
- 這違反附錄 A.1 的「不要開」，也和 A.3 寫的「跨 origin 的 XHR 完全不會帶上它」相反。
- 使用者已接受這個風險：內網，前後端都是自家產品。
- 落地時 A.1 和 A.3 都要改寫，並記下理由。

**API 的 CORS（兩色必須一致）**
- 為什麼必須一致：preflight 不帶 cookie，一定落到 `default`。
- `Access-Control-Allow-Credentials: true`。
- `Allow-Origin` 用明確的白名單，不能反射請求的 Origin，也不能用 `*`。
- 加上 `Vary: Origin`。
- `Access-Control-Expose-Headers: x-api-track`（見下面 API 的 VS）。
- API **不可以**用 cookie 做身分驗證。這顆 cookie 只用來選色，所以這裡不涉及 CSRF。

**BFF 的 VS（dev/k8s）：跟 3.4 只差 cookie 和 pin regex**

下面的 YAML 用 `prd` 當 `<env>` 的範例值；實際值看 §6 的待決事項。

```yaml
- name: to-green
  match:
    - uri: { prefix: /gui_epmmFormQuery }
      queryParams: { track: { exact: green } }
  route:
    - destination:
        host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
        subset: green
        port: { number: 8080 }
  headers:
    response:
      set: { x-app-track: "green" }
      add:
        Set-Cookie: "epmm-track-prd=green; Domain=<shared-parent>; Path=/; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
  timeout: 15s
  retries: { attempts: 3, perTryTimeout: 4s, retryOn: "reset,connect-failure,refused-stream" }
- name: pin-green
  match:
    - uri: { prefix: /gui_epmmFormQuery }
      headers:
        cookie:
          regex: "^(.*;\\s*)?epmm-track-prd=green(\\s*;.*)?$"
  route:
    - destination:
        host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
        subset: green
        port: { number: 8080 }
  headers:
    response:
      set: { x-app-track: "green" }
  timeout: 15s
  retries: { attempts: 3, perTryTimeout: 4s, retryOn: "reset,connect-failure,refused-stream" }
# split 的每個 destination、pin-blue 的 regex 都同樣改名、改屬性
```

過渡期 axios 不經過 BFF，所以 BFF VS 的 retry 維持 3.4 原樣。§2.5 的 retry 修改屬於 After。

**API 的 VS（後端 repo）：平常只有 `default`，②③ 才加一條；任何規則都不准指向舊版 API**

cookie 帶的是**頁面（BFF）的顏色**，不是 API 的顏色，由 API 的 VS 翻譯成要打哪一色 API。BFF 和 API 的正式色是**各自獨立**的：跑完一輪 ① 之後，BFF 正式色是 green，API 正式色仍是 blue。所以規則名稱用 BFF 的顏色，`subset` 用 API 的顏色，兩者不一定相同。

| 狀態 | API 的 VS |
|---|---|
| 休息（每一輪結束後） | **只有** `default → API 正式色`，沒有任何 `bff-*-to-api-*` 規則 |
| ① 只上前端 | **不動**：pilot 不管帶什麼 cookie，都到 API 正式色 |
| ②③ 有新後端（準備） | 加**一條** `bff-<BFF 新色>-to-api-<API 新色> → API 新色`（後端 repo，單獨一個 commit） |
| ②③ 2.9 結尾 | `default → API 新色`，同一個 commit 拿掉那條 `bff-*-to-api-*`，回到休息狀態 |

**為什麼不能「每個顏色各一條規則」：** 那樣一定有一條指著閒置的那一色 API，也就是**舊版**，而它會在下一輪被打到，而且沒有任何錯誤訊息。例：
1. 上一輪是 ②③，結束後 API 正式色變成 green，API blue 變成舊版；BFF 也角色對調，正式色 green。
2. API VS 裡如果還留著 `bff-blue-to-api-blue`（原本是給「BFF 正式色 → API 正式色」用的）。
3. 下一輪 ① 只上前端，BFF 新色是 blue。pilot 帶 `epmm-track-prd=blue` → 打到 **API blue（舊版）**。

只留 `default` 加上最多一條指向**新版**的規則，就不會發生：忘了拿掉那條規則，它指的也是剛上線、已經變成正式色的新版。

舉例：BFF 正式色 blue、API 正式色 blue，這一輪是 ②③（BFF 新色 green、API 新色 green）。如果 BFF 新色和 API 新色不同色（例如上一輪是 ① 或 ②），規則名稱跟著 BFF 新色、`subset` 跟著 API 新色（完整例子與日常操作見 §1.2「顏色交錯時」，cookie 版的規則把 `x-track` 換成 cookie 比對即可）：

```yaml
hosts: [api.<shared-parent>]
gateways: [<api-gateway>]                 # 名字未定，不要猜
http:
  - name: bff-green-to-api-green          # 只在 ②③：BFF 新色 → API 新色；2.9 結尾拿掉
    match: [{ headers: { cookie: { regex: "^(.*;\\s*)?epmm-track-prd=green(\\s*;.*)?$" } } }]
    route:
      - destination: { host: api.ns.svc.cluster.local, subset: green }
        headers: { response: { set: { x-api-track: green } } }
    timeout: 10s
    retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # §2.5：不寫會套用 Istio 預設重試
  # 不寫比對 BFF 正式色（blue）的規則：它走 default 就是 API 正式色
  - name: default                         # 其他所有請求（含 preflight）→ API 正式色
    route:
      - destination: { host: api.ns.svc.cluster.local, subset: blue }
        headers: { response: { set: { x-api-track: blue } } }
    timeout: 10s
    retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # §2.5：不寫會套用 Istio 預設重試
```

- API 端要有對應 `blue`／`green` subset 的 DestinationRule，Deployment 的 pod template 也要帶 `version` label。缺了任何一個，Istio 會直接回 503。
- **`x-api-track` 是「API VS 沒改對」唯一的攔截點。** API VS 在後端 repo 手寫，dev/k8s 的 validate.sh 看不到它。所以第 5 章 pilot 驗收要加一步：在 DevTools 看 API 回應的 `x-api-track`，① 要等於 API 正式色，②③ 要等於 API 新色。
  - 例：②③ 忘了加 `bff-<BFF 新色>-to-api-<API 新色>` 那條規則，pilot 驗到的其實是正式 API，`x-api-track` 會露餡。
- `x-api-track` 要加進 CORS 的 `Access-Control-Expose-Headers`，axios 才讀得到；DevTools 的 Network 面板不受影響。

**上線階段（BFF VS ＋ API VS；以 ②③ 為例，BFF 和 API 的新色都是 green）**

顏色交錯（BFF 新色 ≠ API 新色）時，規則的比對用 BFF 新色、`subset` 用 API 新色，見 §1.2「顏色交錯時」。

| 階段 | BFF 的 VS | API 的 VS | 誰到哪裡 |
|---|---|---|---|
| 準備／休息 | `primary`、`default` → blue | **先**上好 API green，再加 `bff-green-to-api-green` → API green | 所有人 → BFF blue → API blue（沒有 cookie，走 API `default`） |
| 1 pilot | `to-green`（發 green cookie）、`pin-green`、`primary` → blue、`default` → blue | 不動 | pilot 帶 green cookie → BFF green → API green；其他人完全導向 blue |
| 2 分流 | `to-green`、`pin-green`、`pin-blue`、`split` 90/10（各發自己顏色的 cookie）、`default` | 不動 | 新載入的頁面：split 發哪一色，BFF 和 API 就在那一色。**已開著、沒有 cookie 的 blue 頁面**：下一個 BFF 請求被種下 cookie，若是 green → 舊前端 ＋ API green |
| 2.9 排空 | 同 2，`split` 0/100；照 5.4 至少等 28800 秒 | **等滿 28800 秒之後、BFF 進階段 3 之前**：`default` → green，同一個 commit 拿掉 `bff-green-to-api-green`（回到只有 `default`） | 新使用者拿 green cookie。帶 blue cookie 的人留在 blue／blue。已開著、沒有 cookie 的 blue 頁面：打 BFF 就被種 green（舊前端 ＋ API green）；不打 BFF 的，到 `default` 改掉那一刻也換到 API green |
| 3 完成 | `primary`、`default` → green | 不動 | 所有人 → BFF green。`primary` 不發 cookie，沒有 cookie 的人靠 API `default`（已經是 green） |

為什麼 `default` 要等到 2.9 結尾才改：
- 太早改：休息與階段 1 時期載入、沒有 cookie 的 blue 頁面，會打到 API green（舊前端 ＋ 新 API）。
- 太晚改（階段 3 之後）：所有在階段 3 新載入的 green 頁面都沒有 cookie，會打到 API blue（新前端 ＋ 舊 API）。
- 等滿 28800 秒只能**減少**受影響的人（多數人會在這段時間裡重新載入或關掉分頁），**不能保證**舊頁面已經停止打 API：
  - API 沒有驗證，axios 直接打 API，BFF 的 session 過期擋不住已開著的分頁繼續打 API。
  - servlet 的 session timeout 是兩次請求之間的**閒置上限**（CANARY-COMPLETE.md 3.3），持續操作的人不會在 8h 被登出。
  - 所以這一刻仍會有「舊前端 ＋ 新 API」，靠「API 相容」那條要求兜住。

**回滾：依「哪一邊壞了」決定順序。兩種順序都有一段不成對的時間窗。**
- **新後端有問題（②，或 ③ 的後端）：**
  1. 先把 API VS 的 `bff-<BFF 新色>-to-api-<API 新色>` 拿掉（全部走 `default` ＝ API 正式色）。2.9 之後則是把 `default` 改回 API 正式色。
  2. 再 `git revert` 這一輪所有 BFF VS commit。
  - 窗口：兩步之間，已開著的新前端頁面會打到舊 API，直到重新載入。
- **新前端有問題（①，或 ③ 的前端）：**
  1. 先 `git revert` BFF 的 VS。
  2. ③ 再改 API 的 VS：拿掉 `bff-<BFF 新色>-to-api-<API 新色>`；**已經過了 2.9 結尾的話，改成把 `default` 改回 API 正式色**，否則回到 blue、沒有 cookie 的頁面會打到 API green。
  - 窗口：兩步之間，回到 blue 的人仍帶著 green cookie（pin 不重發），他的舊前端會打到 API green，直到 API VS 改好。

**不成對的時間窗（殘餘風險；靠上面那條「API 相容」的要求兜住）**

| 時機 | 誰 | 組合 |
|---|---|---|
| **階段 2／2.9 的整段期間**（最大的一群） | 休息與階段 1 時期載入、沒有 cookie、頁面還開著的人。下一個 BFF 請求被 `split` 種下 green cookie（2.9 一定是 green） | 舊前端 ＋ API 新色，直到重新載入 |
| cookie 在使用中途到期（`Max-Age` 從發出時起算，連續操作超過 8h） | 階段 1／2 的 pilot 與分到 green 的人 | 已載入的新前端 ＋ API `default`（正式色），直到下一次載入頁面 |
| 2.9 結尾改 `default` 的那一刻 | 還開著、沒有 cookie 的舊頁面。BFF 的 session 過期擋不住它打 API（API 沒有驗證），持續操作的人也不會被登出 | 舊前端 ＋ API 新色 |
| 回滾的兩步之間 | 已開著頁面的人 | 見上面「回滾」 |

**三種情境**

| | ① 只上前端 | ② 只上後端 | ③ 前後端都進版 |
|---|---|---|---|
| BFF 新色的 image | 新版 | 與正式色相同 | 新版 |
| API 新色 | 不動 | 部署新版 | 部署新版 |
| API VS：cookie＝BFF 新色 → | API 正式色（走 `default`） | API 新色（加一條） | API 新色（加一條） |
| BFF 進階段 1 之前 | API VS 不動（確認只有 `default`） | API 新色 Ready ＋ 加 `bff-<BFF 新色>-to-api-<API 新色>`（否則 503） | 同 ② |
| 2.9 結尾（等滿 28800 秒後） | API 不用動 | API `default` → API 新色，拿掉 `bff-*-to-api-*` | 同 ② |
| pilot 驗的組合 | 新前端 ＋ 正式 API | 現行前端 ＋ 新 API | 新前端 ＋ 新 API（不成對的組合驗不到） |
| pilot 驗收證據 | `x-app-track: green` ＋ `x-api-track` ＝ API 正式色 | `x-app-track: green` ＋ `x-api-track` ＝ API 新色 | 同 ② |
| 回滾 | revert BFF VS | 先改 API VS，再 revert BFF VS | 看哪一邊壞了，見「回滾」 |

**已接受的風險**
- `<shared-parent>` 底下的任何子網域都能寫這顆 cookie，等於能讓人進 pilot。這跟 `?track=green` 是同一級的風險。
- 上面「不成對的時間窗」列出的情況，**從階段 2 起整段期間都可能發生**。
- 「API 相容新舊兩版前端」沒有閘門驗證，只靠後端 release checklist。

**落地時要改的東西（dev/k8s，另開一輪；manifest 和檢查放在同一個 commit）**
- **3.4**：
  - 全部範本的 cookie 和 pin regex。
  - **屬性理由表**（:452 寫的「`Path=/gui_epmmFormQuery` ＝ `app.context-prefix`」）要改寫，並新增 `Domain` 那一列。
  - 提到 `epmm-track` 的說明文字：:277、:287、:430-448、:583-591、:717-728。行號以 review 當時（2026-12-05）為準，落地時以 `grep -n epmm-track` 重新找一次。
- **[17]**，期望值全部用推的，不釘常數：
  - `checkSetCookie` 的屬性白名單（validate.sh:3073 的 `want`）加上 `domain`，FAIL 訊息一起改。不改的話，加了 `Domain` 的每一個 `Set-Cookie` 都會 FAIL。
  - cookie 名稱從 3.4 範本推出來。
  - **`Domain` 要跟這份 VS 的 `hosts` 互相對照**：每個 host 都必須等於 `Domain` 或是它的子網域。只跟 3.4 範本比等於自己驗自己，`<shared-parent>` 這種佔位字串或錯的網域都會 PASS。
  - `Domain` 含 `<`、`>` 這類佔位字串時要 FAIL。
  - 這份 VS 裡每一個 `Set-Cookie` 的名稱、`Domain` 都要相同。
  - 每條 pin regex 的名稱要等於 `Set-Cookie` 的名稱。`checkPinRegex` 的期望 regex 和反例樣本都要改用新名稱建構。
  - 名稱要符合 `^epmm-track-[a-z0-9]+$`。
  - `Path` 從「等於 `app.context-prefix`」改成「等於 `/`」，並在 FAIL 訊息寫明理由：API 的路徑不在 context-prefix 底下。
  - 推導的來源（3.4 範本）找不到時要 FAIL，不能 skip。
  - 每一項都要反向測試。
- **[13]**：不變，`Max-Age` 仍然要 ≥ session timeout。
- **[19]**：流程圖上的 cookie 名稱。[19] 只檢查圖上有沒有該出現的字，不會擋舊名殘留，所以改完要人工搜一次舊名。
- **第 5 章**（行號以 2026-12-05 為準，落地時以 `grep -n "epmm-track" ` 重新找）：
  - 說明文字 :1347-1348、表格 :1460。
  - curl：:1360、:1361、:1389、:1390、:1419、:1440、:1487。改名之後如果沒跟著改，帶舊名的 curl 會落到 `split` 或 `default`，例如 :1419 會得到 green，看起來像「pin-blue 不見了」。
  - :1388 的 `grep -iE '^x-app-track|epmm-track='`：改名後永遠比對不到新 cookie，那個檢查會靜悄悄地少印一欄。要改成比對 `epmm-track-<env>=`。
  - 加上「②③ 加一條 `bff-<BFF 新色>-to-api-<API 新色>`（① 不動）」「pilot 驗收看 `x-api-track`」「2.9 結尾改 API `default` 並拿掉那條規則」這三步。
- **第 8 章**：:1664 的 curl 用的是舊名；加上兩種回滾順序（含 ③ 新前端壞了時，2.9 之後要把 API `default` 改回來）。
- **附錄 A.1、A.3**。
- **CLAUDE.md**：track-a 不變式裡的 [17] 描述，以及 repo 地圖裡的 `epmm-track=<色>`。

**After 上線後整套拆掉**
- BFF VS：cookie 改回 `epmm-track`、`Path=/gui_epmmFormQuery`，拿掉 `Domain`；pin regex 改回舊名。
- [17] 改回原本的期望（`Path` ＝ `app.context-prefix`、白名單拿掉 `domain`）；第 5／8 章的 curl、說明文字改回舊名；[19] 的圖一起改。
- 前端拿掉 `withCredentials`；附錄 A.1、A.3 改回「不要開」。
- API：CORS 拿掉 `Allow-Credentials`；API VS 的 `bff-*-to-api-*` 規則換成 After 的 `x-track` 規則（§2）。
- API 從外部 gateway 撤下（§4 的 4b）。

**Review 紀錄（agent-team-review）**
- **修正版第一輪：** Correctness、Adversary、Security、Repo rules 四個鏡頭，1/4 APPROVE（Security）。8 項 Important 已修進本節。
- **修正版第二輪：** 只重跑提出 Important 的 Correctness、Adversary、Repo rules，0/3 APPROVE，7 項 Important。修正迴圈已到上限（兩輪），交給使用者決定。
- **使用者決定（2026-12-05）：** 選定本節的 (b)，接受不成對。第二輪的 7 項處理如下（**這一版的修正沒有再經 review**）：

| # | 第二輪的 Important | 處理 |
|---|---|---|
| 1 | 「split 發哪一色，前後端就在那一色」不成立：沒有 cookie 的舊頁面從階段 2 就會變成舊前端 ＋ 新 API | **改列接受的風險**；結論、階段表、時間窗表都已改寫 |
| 2 | 「等滿 28800 秒舊頁面就失效」不成立 | **改列接受的風險**；2.9 的理由改成「只能減少、不能保證」 |
| 3 | 配對表忘了重填沒有東西擋 | **已修**：API VS 回應帶 `x-api-track`，第 5 章加 pilot 驗收 |
| 4 | 「API 相容」沒有閘門 | **改列接受的風險**；緩解是後端 release checklist |
| 5 | ③ 新前端壞了的回滾沒寫 API `default` | **已修** |
| 6 | [17] 的改法不夠（白名單、`Domain` 對照 `hosts`、佔位字串） | **已修**（落地清單） |
| 7 | 第 5 章的舊名清單不完整 | **已修**（落地清單） |

- 第二輪的 Nit 也一併處理：3.4 的段落已列出、拆除清單已補、YAML 註明 `prd` 是範例、圖上 API VS 範例的註解已對齊、[19] 的限制已註明。

### 1.2 備案 (b′)（未採用，2026-12-05）：前端小改版，axios interceptor 帶 x-track

> 使用者選定 §1.1 的 (b)。本節記錄「前端可以小改時」的升級路徑，供跟長官報告、日後決策用。

圖：`tasks/bff-gateway-interim-header.excalidraw`。這個版本**還沒經過 review**。

**跟長官報告用的比較：(b) 已選定 vs (b′) 備案**

| | (b) cookie 版（已選定） | (b′) 前端小改版（備案） |
|---|---|---|
| 前端要改什麼 | 一行：`axios.defaults.withCredentials = true` | 一個共用模組（約 20 行）；每個 axios instance 掛一行；user info 回應呼叫一次 |
| dev/k8s 要改什麼 | BFF VS 的 cookie 改名、改 Domain／Path；[17]、[19]、第 5／8 章、附錄 A.1／A.3 | 不改 manifest；文件改 3.4（`x-app-track` 變成契約）、第 5／8 章、附錄 A.3 |
| 後端（API）要改什麼 | API VS 依 cookie 選色；CORS `Allow-Credentials` ＋ 明確 origin 白名單 | API VS 依 `x-track` header 選色；CORS `Allow-Headers` 加 `x-track` |
| 前後端成對 | **不保證**；從階段 2 起已開著的頁面就可能不成對 | **正常流程（階段 1 → 3）成對**：新色頁面 → API 新色。還沒抓到顏色的請求會等（`trackReady`），不經過 axios 的請求由 `withTrack()` 帶 query；剩下的窗口：回滾、漏掉 `withTrack()` 的請求、觀察期後還開著的舊頁面、開過整整一輪的分頁（見「不成對的窗口」） |
| API 相容的要求 | 整段期間要相容新舊兩版前端 | **每一輪都要**：新 API 相容上一版前端（觀察期後的舊頁面）；舊 API 能承受新前端（回滾、漏掉 `withTrack()` 的請求）。任何藍綠都避不開，見「不成對的窗口」 |
| 上線順序（跨 repo） | API 兩色的 CORS（`Allow-Credentials` ＋ 白名單）先上，前端的 `withCredentials` 後上 | API 兩色的 CORS（`Allow-Headers: x-track`）先上，前端的 interceptor 後上；反過來每個 API 呼叫都被 preflight 擋掉 |
| 安全面 | 開 `withCredentials`、cookie 送到整個 `<shared-parent>` | 不開 credentials；只多一個自訂 header |
| 不經過 axios、直接打 API 的請求（`<img>`、下載、表單、SSE、WebSocket） | 同站（SameSite）時瀏覽器自動帶 cookie，前端不用改；XHR 仍要 `withCredentials` | 帶不了 header；URL 要經過 `withTrack()` 加上 `?x-track=<色>`，漏掉的落到 API `default`。這類請求很多又散在各處、收斂不到一個 helper 時，(b) 比較划算 |
| 殘餘風險 | 見 §1.1「不成對的時間窗」 | 有人自己加 `x-track`（跟 `?track=green` 同級）；不成對的窗口（比 (b) 小，但不是零） |
| 什麼時候該升級 | — | 前端團隊排得出一次共用模組的改版時 |

**Q：① 只上 BFF，我被分到 green（BFF 正式色 blue），帶著 `x-track: green` 去打 API。可是 API 正式色是 blue、API green 是上一版，會不會打到舊 API？**

不會，前提是 API 的 VS 照下面「任何規則都不准指向舊版 API」的做法：
- `x-track` 帶的是**頁面（BFF）的顏色**，不是 API 的顏色。要打哪一色 API，由 API 的 VS 決定。
- ① 這一輪 API VS **不動**，裡面只有 `default → API 正式色`，所以 `x-track: green` 沒有規則接，落到 `default` → **API blue（正式）**。
- 真正會出事的是「每個顏色各寫一條規則」：例如上一輪 ②③ 留下 `bff-blue-to-api-blue`，等 API 正式色已經換成 green，下一輪 BFF 新色是 blue 的 pilot 就會被帶去 API blue（舊版），而且沒有錯誤訊息。所以這種規則不准留。
- 驗收：pilot 在 DevTools 看 API 回應的 `x-api-track`，① 要等於 API 正式色。


**一句話：** 頁面在載入時記下「我是哪一色」，之後每一個 API 請求都帶 `x-track: <色>`。API 的顏色跟著**頁面**走，不再跟著 cookie 走，所以正常流程（階段 1 → 3）前後端成對。剩下的窗口（回滾、觀察期後的舊頁面等）見下方「不成對的窗口」。

**為什麼比 §1.1 的 cookie 版好：**
- §1.1 review 剩下的 #1、#2 都來自同一件事：頁面版本在載入時固定，axios 卻依「當下」的 cookie 選色。改成帶頁面自己的顏色之後，這兩項在正常流程裡消失；回滾與觀察期後的舊頁面仍有不成對的窗口，任何藍綠都避不開。
- 不需要 `withCredentials`、不改 cookie，BFF 的 VS 完全不動。

**前端：一個共用模組，大約 20 行**

```js
// shared/http/track.js
let pageTrack = null;                                  // 'blue' | 'green'，整個頁面生命週期固定
let resolveTrack;
const trackReady = new Promise(r => (resolveTrack = r));  // 抓到顏色之前，API 請求都在這裡等
export function captureTrack(res) {                    // 掛在載入時那一次 user info（同 origin）的回應上
  const t = res.headers['x-app-track'];                // BFF VS 的規則都會 set（[17] 檢查）
  if (!pageTrack && (t === 'blue' || t === 'green')) { pageTrack = t; resolveTrack(t); }
}
export function failTrack() {                          // user info 重試仍失敗時呼叫：整頁重新載入
  window.location.reload();
}
export async function withTrack(url) {                 // 不經過 axios、直接打 API 的 URL（<img>、下載、SSE、WebSocket）都先經過這裡
  const u = new URL(url, window.location.href);
  u.searchParams.set('x-track', await trackReady);     // API VS 的規則同時比對 header 與這個 query
  return u.toString();
}
export function installTrack(instance) {               // 每個打 API 的 axios instance 掛一次（打 BFF 的不用）
  instance.interceptors.request.use(async cfg => {
    cfg.headers['x-track'] = await trackReady;         // 一定帶到顏色才送出，不會有「沒帶 header」的請求
    return cfg;
  });
}
```

- **抓到顏色之前，打 API 的請求一律等。** 舊寫法（`if (pageTrack)`）會讓 user info 回來之前送出的請求不帶 `x-track`，落到 API `default`，在 ③ 的階段 1～3 就是「新前端 ＋ 舊 API」。
- user info 失敗時先照原本的重試機制重試；仍失敗就呼叫 `failTrack()` 整頁重新載入，不要讓頁面在沒有顏色的狀態下繼續打 API。
- 打 BFF 自己（user info 本身）的 instance **不能**掛 `installTrack`，否則 user info 會等自己、永遠送不出去。

**不經過 axios 的請求：要分「打 BFF」還是「打 API」**

| 請求 | 例子 | 靠什麼選色 | 要做什麼 |
|---|---|---|---|
| 從 BFF 來的頁面與靜態資源 | index.html、`main.dart.js`、lazy chunk、CSS、圖片 | BFF 的 VS：3.4 的 `epmm-track` cookie ＋ pin 規則（同 origin，瀏覽器自動帶） | **不用做**。(b′) 不動 BFF 的 VS 與 cookie，這一類照 3.4 選色，`x-track` 跟它無關。**但頁面和它之後載入的資源不保證同色**：休息、階段 1 載入的頁面沒有 `epmm-track` cookie（`primary` 不發），到了階段 2／2.9，它的下一個 lazy chunk、user info 會落到 `split`，可能分到另一色（3.4 已知）。這時 `pageTrack` 仍是頁面載入時的顏色，API 照頁面的顏色走；被分到另一色的 chunk 要能跟舊頁面共存（同一份 N-1 相容要求） |
| 經過 axios 打 API | 一般 API 呼叫 | `x-track` header（interceptor） | 掛 `installTrack` |
| 不經過 axios、直接打 API | `<img src>`、下載連結、`window.open`、表單 POST、EventSource、WebSocket | URL 的 query `?x-track=<色>` | URL 一律先經過 `withTrack()`；API VS 的規則同時比對 header **或** query（兩個 match 條目，OR） |

- 所以「有些資源不是透過 axios 拿的」**不需要為此改回 cookie 版**：從 BFF 來的本來就靠 cookie；打 API 的用 query 補上。
- `withTrack()` 漏掉的 URL 跟漏掛 interceptor 一樣，會落到 API `default`，見「不成對的窗口」。上線前用 DevTools 的 Network 篩 API 網域，確認每個請求都帶了 header 或 query。
- query 會進 access log 與快取 key。顏色不是機密；快取把兩色分成兩份，反而是想要的。
- 做不到的（例如第三方元件自己組 URL）：改成 axios 拿 blob 再顯示或下載；再做不到就列進相容清單。

**能不能一次套到整個框架的所有前端：**

| 框架裡 axios 的用法 | 要改幾處 |
|---|---|
| 共用同一個 axios instance 或同一個 http 模組 | 只改那一處，所有前端一起生效 |
| 各 app 自己 `axios.create()` | 每個 instance 各加一行 `installTrack(instance)`。掛在全域 `axios` 上的 interceptor **不會**套到 `axios.create()` 建出來的 instance |
| 有直接用 `fetch` 的呼叫 | 不會經過 interceptor，要改成走共用模組或另外處理 |
| 瀏覽器自己發的請求：`<a href>`／`window.open` 下載、`<img src>`、表單 POST、EventSource、WebSocket | **帶不了自訂 header**。URL 一律先經過 `withTrack()` 加上 `?x-track=<色>`（API VS 同時比對 query）；漏掉的會落到 API `default`（正式色），③ 的階段 1～3 就是新前端 ＋ 舊 API。做不到的改成用 axios 取得（例如下載改成 axios 拿 blob），再做不到就列進「API 必須相容新舊前端」的清單 |
| 每個前端都要做的 | 在載入時那次 user info 的回應上呼叫一次 `captureTrack` |

**為什麼讀 user info 回應上的 `x-app-track` 是可靠的：**
- index.html、main.js、user info 是載入時連續打 BFF（同 origin），所以 JS 讀得到回應 header。
- 階段 2 之後，split 在 index.html 那個回應就種下 `epmm-track`，後面的 user info 會被 pin 在同一色。
- 休息、階段 1、階段 3 時，沒有 cookie 的人全部走 `primary`，本來就是同一色。
- 唯一的例外：VS 剛好在「載入 index.html」和「打 user info」之間被改，窗口只有毫秒級。
  - 要連這個也擋住，選配：BFF 在 index.html 注入 `<meta name="app-track">`，前端改讀它。這要改 BFF。
- `x-app-track` 在 3.4 原本是「除錯 header」，從此變成前端依賴的契約。
  - 3.4 要註明這件事。
  - [17] 已經要求每條規則都 set `x-app-track`，而且值要等於 subset，所以有閘門保護。

**API 的 CORS（兩色必須一致）**
- `Allow-Headers` 加上 `x-track`。
- **上線順序：API 兩色都先加好 `Allow-Headers: x-track`，前端的 interceptor 才能上線。** `x-track` 不是 CORS 安全清單裡的 header，每個 API 呼叫都會先發 preflight，而 preflight 落在 `default`；前端先上的話，新頁面的每個 API 呼叫都會被 CORS 擋掉。
- 不需要 `Allow-Credentials`，所以附錄 A.1、A.3 照舊成立。
- preflight 不帶 `x-track` 的值，一定會落到 `default`，所以兩色的 CORS 設定必須一致。

**API 的 VS（後端 repo）：依 header 選色；平常只有 `default`，②③ 才加一條，任何規則都不准指向舊版 API**

規則跟 §1.1 相同（理由與例子見 §1.1）：

| 狀態 | API 的 VS |
|---|---|
| 休息（每一輪結束後） | **只有** `default → API 正式色` |
| ① 只上前端 | **不動**：不管帶什麼 `x-track`，都到 API 正式色 |
| ②③ 有新後端（準備） | 加**一條** `bff-<BFF 新色>-to-api-<API 新色> → API 新色` |
| ②③ 觀察期後 | `default → API 新色`，同一個 commit 拿掉那條 `bff-*-to-api-*` |

範例：BFF 和 API 的正式色都是 blue，這一輪是 ②③。BFF 新色和 API 新色不同色時，規則名稱跟著 BFF 新色、`subset` 跟著 API 新色。完整例子與日常操作見下方「顏色交錯時」。

```yaml
hosts: [api.example.com]
gateways: [<api-gateway>]                 # 名字未定，不要猜
http:
  - name: bff-green-to-api-green          # 只在 ②③：BFF 新色 → API 新色；觀察期後拿掉
    match:                                # 兩個條目＝OR：axios 帶 header；<img>／下載／SSE 由 withTrack() 帶 query
      - headers: { x-track: { exact: green } }
      - queryParams: { x-track: { exact: green } }
    route:
      - destination: { host: api.ns.svc.cluster.local, subset: green }
        headers: { response: { set: { x-api-track: green } } }
    timeout: 10s
    retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # §2.5：不寫會套用 Istio 預設重試
  # 不寫比對 BFF 正式色（blue）的規則：它走 default 就是 API 正式色
  - name: default                         # 其他所有請求（含 preflight、沒抓到顏色的頁面）→ API 正式色
    route:
      - destination: { host: api.ns.svc.cluster.local, subset: blue }
        headers: { response: { set: { x-api-track: blue } } }
    timeout: 10s
    retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # §2.5：不寫會套用 Istio 預設重試
```

- **`x-api-track` 是「API VS 沒改對」的驗收證據**（§1.1 review #3）。第 5 章的 pilot 驗收要加一步：在 DevTools 看 API 回應的 `x-api-track`，① 要等於 API 正式色，②③ 要等於 API 新色。
- API 端要有 `blue`／`green` subset 的 DestinationRule，pod 也要帶 `version` label，缺了會 503。

**顏色交錯時（BFF 新色 ≠ API 新色）：例如之前幾輪只上後端**

情境：之前幾輪只有 ②（只上後端），所以 API 已經換過色，跟 BFF 對不上了。

| | 正式色 | 這一輪的新色 |
|---|---|---|
| BFF | blue | green |
| API | green | blue |

- **`x-track` 帶的是頁面（BFF）的顏色，不是 API 的顏色**（見上面的 Q&A）。所以 BFF 新色頁面帶的 `x-track: green` 意思是「我是 BFF 新版的頁面」，要打 API 哪一色，由 API 的 VS 翻譯。
- 這一輪 API 的 VS 只加一條：**比對 BFF 新色（`x-track: green`），送到 API 新色（`subset: blue`）**。`default` 維持 API 正式色（green）。
- 結果：
  - BFF 新色（green）頁面 → 這條規則 → **API blue（新版）**。新對新。
  - BFF 正式色（blue）頁面 → 帶 `x-track: blue`，沒有規則接 → `default` → **API green（正式）**。舊對舊。
  - 不寫「`x-track: blue` → 某一色」的規則，所以沒有任何規則會把人送去 API 舊版。

```yaml
http:
  - name: bff-green-to-api-blue           # 只在 ②③：BFF 新色 → API 新色；名稱寫出兩邊，翻譯方向一眼看得出來
    match:                                # 比對的是 BFF 新色；兩個條目＝OR（header 或 query）
      - headers: { x-track: { exact: green } }
      - queryParams: { x-track: { exact: green } }
    route:
      - destination: { host: api.ns.svc.cluster.local, subset: blue }   # 送到的是 API 新色
        headers: { response: { set: { x-api-track: blue } } }
    timeout: 10s
    retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # §2.5：不寫會套用 Istio 預設重試
  - name: default                         # API 正式色
    route:
      - destination: { host: api.ns.svc.cluster.local, subset: green }
        headers: { response: { set: { x-api-track: green } } }
    timeout: 10s
    retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # §2.5：不寫會套用 Istio 預設重試
```

**日常操作（每一輪都照做，不只交錯的時候）：**
1. **開工前先確認兩邊都在休息狀態，再填上面那張四格表**：API 的 VS **只有 `default`**、沒有任何 `bff-*-to-api-*`；BFF 的 VS 只有 `primary`／`default`。有殘留就代表上一輪還沒收尾（(b′) 的 API 收尾在「觀察期後」，沒有固定日期，最容易忘），先收尾再開工：這時的 `default` 還是舊 API，拿它當「API 正式色」，這一輪的 pilot、甚至階段 3 之後的全部流量都會打到舊 API，而「`x-api-track` 等於 API 正式色」的驗收照樣通過。確認之後，BFF 與 API 各自的正式色才是各自 VS 的 `default`；新色就是另一色。寫進這一輪的發布紀錄或 PR 說明。
2. **由表推出唯一一條規則**：`match` 用 **BFF 新色**，`subset` 用 **API 新色**。規則名稱寫成 `bff-<BFF 新色>-to-api-<API 新色>`，review 時兩個顏色都看得到。
3. **pilot 驗收**：用 BFF 新色頁面（`?track=<BFF 新色>`）開 DevTools，API 回應的 `x-api-track` 必須等於 **API 新色**（這個例子是 blue），不是 BFF 新色。這是「規則寫反了」唯一的攔截點。
4. **收尾**（觀察期後）：同一個 commit 把 `default` 改成 API 新色（blue），拿掉那條規則。這一輪結束後，BFF 與 API 的正式色變成 green／blue，下一輪照樣先填表。

**最常見的錯誤：** 照抄顏色相同時的範例，寫成「`x-track: green` → `subset: green`」。在交錯的這一輪，`subset: green` 是 **API 舊版**，BFF 新頁面會悄悄打到舊後端，而且沒有錯誤訊息；只有第 3 步看 `x-api-track` 抓得到。

**要不要乾脆讓兩邊的顏色永遠對齊？** 不建議。對齊代表「只上後端」的那一輪 BFF 也要跟著換色，或者「只上 BFF」的那一輪後端也要跟著換；等於每一輪都變成 ③，失去分開發布的好處。用上面四格表加翻譯規則，比較便宜。

**上線階段（BFF 的 VS 完全照 3.4；以 ②③ 為例）**：完整的階段表、三種情境的差別與一列一個 commit 的清單見 §1.5，下表是摘要。

| 階段 | BFF 的 VS | API 的 VS | 結果 |
|---|---|---|---|
| 準備／休息 | `primary`、`default` → blue | **先**上好 API green，再加 `bff-green-to-api-green` → API green | 新載入的頁面都是 blue，帶 `x-track: blue` → `default` → API blue。**例外：開過上一輪的分頁**帶的正是這一輪的 BFF 新色，從加上 `bff-green-to-api-green` 這一刻起就打到 API 新色（見「不成對的窗口」） |
| 1 pilot | `to-green`、`pin-green`、`primary`、`default` | 不動 | pilot 的頁面是 green → API green；其他人 blue → blue |
| 2 分流 | `to-green`、`pin-green`、`pin-blue`、`split` 90/10、`default` | 不動 | 頁面分到哪一色，API 就是哪一色 |
| 2.9 排空 | 同 2，`split` 0/100 | **不動**（不需要像 §1.1 那樣改 `default`） | 已開著的 blue 頁面繼續打 API blue，直到重新載入 |
| 3 完成 | `primary`、`default` → green | 不動 | 新頁面是 green → API green |
| 觀察期後 | — | 單獨一個 commit：`default` → API 新色，拿掉 `bff-green-to-api-green`（回到只有 `default`） | 還開著的 blue 舊頁面從這時起打 API 新色（舊前端 ＋ 新 API；觀察期夠長的話已經很少） |

**回滾**
- **新後端壞了：**
  1. 先拿掉 API VS 的 `bff-<BFF 新色>-to-api-<API 新色>`（全部走 `default` ＝ API 舊正式色）。已經過了觀察期的話，改成把 `default` 改回 **API 舊正式色**（這一輪開始時的正式色）。
  2. 再 `git revert` BFF 的 VS。
  - 窗口：**第 1 步到第 2 步之間**，所有新色頁面都是「新前端 ＋ 舊 API」——不只已開著的頁面，還包括這段期間新載入、被分到新色的頁面（階段 2／2.9 的 split／pin，階段 3 之後是 100% 的流量）。第 2 步做完之後，已開著的新色頁面要等重新載入。
  - 已經過了觀察期（BFF 新色已經是 BFF 的 `primary`）時，只改 API 不夠：重新載入仍然是新前端。要嘛 ③ 的舊 API 能承受新前端，要嘛 BFF 也一起回滾。
  - ③ 的 API 要相容這個組合；② 的前端沒變，不受影響。兩個 VS 在不同 repo，第 1、2 步之間的時間要盡量短。
- **新前端壞了（①③）：**
  1. 先 `git revert` BFF 的 VS。
  2. ③ 再改 API VS（同上：拿掉 `bff-<BFF 新色>-to-api-<API 新色>`，或把 `default` 改回 API 舊正式色）。
  - 已開著的新色頁面還是新前端，要等使用者重新載入。這點跟 After 一樣。
  - 第 2 步之後，那些還開著的新色頁面是「新前端 ＋ 舊 API」，所以這條回滾路徑同樣需要舊 API 能承受新前端。

**殘餘風險**
- 有人可以在 DevTools 自己加 `x-track: green`。這跟已經接受的 `?track=green` 是同一級風險。
- 不成對的窗口，見下表。

**不成對的窗口（③；後端要相容的最低要求就是從這張表來的）**

| 窗口 | 組合 | 任何藍綠都有？ | 對策 |
|---|---|---|---|
| 觀察期後 `default` 換成 API 新色，還開著的舊頁面 | 舊前端 → 新 API | 是 | **新 API 相容上一版前端**（expand／contract）；或強制舊頁面 reload |
| 回滾（任一種順序） | 新前端 → 舊 API | 是 | **舊 API 能承受新前端**，至少不壞資料；兩個 VS 的改動間隔盡量短 |
| 繞過 interceptor 又沒經過 `withTrack()` 的請求（下載、`<img>`、表單、EventSource、WebSocket、`fetch`） | 新前端 → 舊 API | 否，(b′) 自己的洞 | URL 經過 `withTrack()` 加 query；做不到就改走 axios（blob）；再做不到就列進相容清單 |
| 頁面還沒抓到顏色 | 新前端 → 舊 API | 否 | 上面的模組已改成「等到顏色才送」；抓不到就整頁 reload |
| 分頁開過整整一輪：只有兩色、輪流用，它帶的顏色正好是下一輪的 BFF 新色，從下一輪加上 `bff-*-to-api-*` 那一刻起就打到 API 新色 | 落後兩版的前端 → 新 API | 是（兩色輪流的必然結果） | 強制舊頁面 reload：BFF 回 401（session 過期）時整頁 reload；另外建議前端設最長存活時間（例如超過 12 小時，下一次切換畫面時整頁 reload） |

- 結論：「新 BFF 一定打到新後端」在正常流程做得到；但後端每一輪都要相容上一版前端，而且舊後端在回滾時要能承受新前端。這是藍綠本身的要求，不是這份設計的缺陷。

**落地要改的東西（依上線順序）**
- **後端 repo（先上）：** CORS `Allow-Headers: x-track`、`Expose-Headers: x-api-track`（兩色一致）；API VS（header 或 query 比對、`x-api-track`）、DestinationRule。
- **前端（後上）：** 共用模組（interceptor ＋ `withTrack()`）、每個 axios instance、user info 的回應、`fetch` 與不經過 axios 的 URL。
- **dev/k8s：**
  - **不改 manifest。** BFF 的 VS、cookie、[17] 都不動。
  - CANARY-COMPLETE.md 要改：
    - 3.4：`x-app-track` 從除錯用 header 升級為前端依賴的契約。
    - 第 5 章：②③ 加一條 `bff-<BFF 新色>-to-api-<API 新色>`（① 不動）、觀察期後改 `default` 並拿掉那條；pilot 驗收看 `x-api-track`。
    - 第 8 章：兩種回滾順序。
    - 附錄 A.3：前端會帶 `x-track`。
- **After 上線後拆掉：** interceptor 改成只打同 origin 的 `/rs/api`。`x-track` 改由 BFF 的 SCG 設定（§2.2），瀏覽器帶來的會被 `SetRequestHeader` 蓋掉。

### 1.3 (b) 與 (b′) 對照：pin、split 在哪裡做，API 的 VS 怎麼跟

**先講結論：split 和 pin 只在 BFF 的 VS 做，兩個版本都一樣。** API 的 VS 從不分流、也不 pin，只把「這個頁面是哪一色」翻譯成「要打哪一色 API」。所以：
- **split 只發生一次**：在 BFF 那一端，第一次載入頁面的時候。
- **API 新色拿到的流量比例，自動等於 BFF `split` 的權重。** API 的 VS 不用、也不應該寫權重。
- header 版的 header **不負責分流**，它只是把 BFF 已經決定好的顏色帶給 API。

以下以階段 2（權重放量）為例：這一輪是 ③，BFF 和 API 的正式色都是 blue、新色都是 green。顏色交錯時（BFF 新色 ≠ API 新色）見 §1.2「顏色交錯時」：API VS 的 `subset` 換成 API 新色，其他都一樣。

**BFF 的 VS（dev/k8s）：(b′) 就是 3.4 的階段 2，一行都不改**

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata: { name: app-routing, namespace: ea-pmc }
spec:
  hosts: [myapp.example.com]
  gateways: [istio-system/my-gateway]     # 已知過時，gateway 名稱還沒決定（見 CLAUDE.md）
  http:
    # ① 人工入口：?track=green → green，種下 cookie
    - name: to-green
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          queryParams: { track: { exact: green } }
      route:
        - destination: { host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local, subset: green, port: { number: 8080 } }
      headers:
        response:
          set: { x-app-track: "green" }   # (b′) 的前端從 user info 的回應讀這個 → pageTrack
          add: { Set-Cookie: "epmm-track=green; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax" }
      timeout: 15s
      retries: { attempts: 3, perTryTimeout: 4s, retryOn: "reset,connect-failure,refused-stream" }

    # ② pin：帶 green cookie 的後續請求（JS、chunk、user info、OIDC callback）留在 green
    - name: pin-green
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          headers: { cookie: { regex: "^(.*;\\s*)?epmm-track=green(\\s*;.*)?$" } }
      route:
        - destination: { host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local, subset: green, port: { number: 8080 } }
      headers: { response: { set: { x-app-track: "green" } } }
      timeout: 15s
      retries: { attempts: 3, perTryTimeout: 4s, retryOn: "reset,connect-failure,refused-stream" }

    # ③ pin：已經分到 blue 的人留在 blue（一定要排在 split 之前）
    - name: pin-blue
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          headers: { cookie: { regex: "^(.*;\\s*)?epmm-track=blue(\\s*;.*)?$" } }
      route:
        - destination: { host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local, subset: blue, port: { number: 8080 } }
      headers: { response: { set: { x-app-track: "blue" } } }
      timeout: 15s
      retries: { attempts: 3, perTryTimeout: 4s, retryOn: "reset,connect-failure,refused-stream" }

    # ④ split：沒有 cookie 的人依權重抽一次，並種下抽到那一色的 cookie
    - name: split
      match:
        - uri: { prefix: /gui_epmmFormQuery }
      route:
        - destination: { host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local, subset: blue, port: { number: 8080 } }
          weight: 90
          headers:                         # 寫在 destination 上：cookie 顏色要等於自己的 subset
            response:
              set: { x-app-track: "blue" }
              add: { Set-Cookie: "epmm-track=blue; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax" }
        - destination: { host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local, subset: green, port: { number: 8080 } }
          weight: 10
          headers:
            response:
              set: { x-app-track: "green" }
              add: { Set-Cookie: "epmm-track=green; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax" }
      timeout: 15s
      retries: { attempts: 3, perTryTimeout: 4s, retryOn: "reset,connect-failure,refused-stream" }

    # ⑤ catch-all：正式色
    - name: default
      route:
        - destination: { host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local, subset: blue, port: { number: 8080 } }
      timeout: 15s
```

**(b) 的 BFF VS：規則與順序完全一樣，只改 cookie**（§1.1）
- 每個 `Set-Cookie` 改成 `epmm-track-prd=<色>; Domain=<shared-parent>; Path=/; Max-Age=28800; HttpOnly; Secure; SameSite=Lax`。
- `pin-green`／`pin-blue` 的 regex 改成比對 `epmm-track-prd=<色>`。
- 為什麼要改：API 在另一個網域，cookie 要放在共同上層網域、`Path=/`，瀏覽器打 API 時才會帶上。

**API 的 VS（後端 repo）：兩個版本並排**

兩個版本的結構相同（平常只有 `default`，②③ 加一條「BFF 新色 → API 新色」），差別只在**比對什麼**。

```yaml
# (b) cookie 版：比對瀏覽器自動帶的 cookie（前端要開 withCredentials）
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata: { name: api-routing, namespace: <api-ns> }
spec:
  hosts: [api.<shared-parent>]
  gateways: [<api-gateway>]               # 名字未定，不要猜
  http:
    - name: bff-green-to-api-green        # 只在 ②③；2.9 結尾拿掉
      match:
        - headers: { cookie: { regex: "^(.*;\\s*)?epmm-track-prd=green(\\s*;.*)?$" } }
      route:
        - destination: { host: api.ns.svc.cluster.local, subset: green }
          headers: { response: { set: { x-api-track: green } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
    - name: default                       # 其他所有請求（含 preflight）→ API 正式色
      route:
        - destination: { host: api.ns.svc.cluster.local, subset: blue }
          headers: { response: { set: { x-api-track: blue } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
```

```yaml
# (b′) header 版：比對前端帶的 x-track（header 或 query）
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata: { name: api-routing, namespace: <api-ns> }
spec:
  hosts: [api.example.com]
  gateways: [<api-gateway>]               # 名字未定，不要猜
  http:
    - name: bff-green-to-api-green        # 只在 ②③；觀察期後拿掉
      match:                              # 兩個條目＝OR
        - headers: { x-track: { exact: green } }       # axios interceptor 帶
        - queryParams: { x-track: { exact: green } }   # <img>／下載／SSE 由 withTrack() 帶
      route:
        - destination: { host: api.ns.svc.cluster.local, subset: green }
          headers: { response: { set: { x-api-track: green } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
    - name: default                       # 其他所有請求（含 preflight、沒帶顏色的）→ API 正式色
      route:
        - destination: { host: api.ns.svc.cluster.local, subset: blue }
          headers: { response: { set: { x-api-track: blue } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
```

兩份的 `hosts` 不同是刻意的：(b) 要讓瀏覽器把 cookie 帶到 API，API 必須在 `<shared-parent>` 底下（`api.<shared-parent>`）；(b′) 靠 header／query，API 掛在哪個網域都可以，範例沿用 `api.example.com`。

**一個新使用者的完整路徑（以階段 2 為例）**

| 步驟 | (b′) header 版 | (b) cookie 版 |
|---|---|---|
| 1 第一次開 index.html，沒有 cookie | BFF 的 `split` 抽色，假設抽到 green（10%）。回應種下 `epmm-track=green`，帶 `x-app-track: green` | 同左，種下的是 `epmm-track-prd=green`（共同上層網域） |
| 2 接著從 BFF 拿 JS、chunk、user info、OIDC callback | 帶著 cookie，由 `pin-green` 留在 green。user info 的回應帶 `x-app-track: green` → `captureTrack()` 把 `pageTrack` 記成 green，**整個頁面生命週期不變** | 同左，由 `pin-green` 留在 green；前端不記任何東西 |
| 3 打 API | axios 帶 `x-track: green`（`<img>`／下載經過 `withTrack()` 帶 `?x-track=green`）→ API VS 的規則 → API green | 瀏覽器帶 `epmm-track-prd=green`（`withCredentials`）→ API VS 的規則 → API green |
| 4 抽到 blue（90%）的使用者 | 帶 `x-track: blue`，沒有規則比對 → `default` → API blue | 帶 `epmm-track-prd=blue`，沒有規則比對 → `default` → API blue |

- **BFF 這邊的 pin**：兩個版本都靠 cookie。
- **API 這邊的「pin」**：(b′) 是 `pageTrack`，頁面載入時決定、之後固定；(b) 是「請求當下瀏覽器裡的 cookie」。
- **其他階段的同一個新使用者：**
  - 階段 1：只有帶 `?track=green` 的 pilot 走 `to-green`（種 cookie）；其他人走 `primary`（blue，不種 cookie）→ (b′) `x-track: blue`、(b) 沒有 cookie → 都落到 API `default`。
  - 2.9：`split` 是 0/100，新使用者全部抽到 green，路徑同上表的 green。
  - 階段 3：走 `primary`（green，**不種 cookie**）。(b′) 的 `pageTrack` 從 `x-app-track: green` 拿到 green，照樣打到規則；(b) 的新頁面沒有 cookie，落到 API `default`，所以 (b) 的 API `default` 必須在 2.9 結尾、進階段 3 之前就換成新色（§1.1）。

**兩者真正的差別：API 看的是「請求當下的 cookie」，還是「頁面載入時的顏色」**

(b) 的 cookie 在頁面還開著的時候可能被換掉，API 就跟著換色，但頁面本身還是舊的。三種情況：
1. cookie 到期（8 小時，`Max-Age` 從發出時起算）後，下一次 BFF 請求重新抽一次。
2. 同一個瀏覽器的另一個分頁開了 `?track=green`，cookie 被換掉。
3. 進階段 2 之前就開著、沒有 cookie 的頁面，下一個 BFF 請求被 `split` 抽到 green。

這就是 (b)「不保證成對」的來源（§1.1「不成對的時間窗」）。(b′) 的 `pageTrack` 在頁面載入時就固定了，cookie 怎麼變，這個頁面打 API 都是同一色；剩下的窗口見 §1.2「不成對的窗口」。

### 1.4 (b′) release 實例：BFF ＋ API 一起上線（顏色交錯）

用一個實際會遇到的情境：前幾輪只上過後端，所以兩邊的顏色對不上。這一輪 BFF 和 API 都要上線。

| | 正式色 | 這一輪的新色 |
|---|---|---|
| BFF | blue | green |
| API | green | blue |

這一輪 API VS 的那一條規則是 `bff-green-to-api-blue`：比對 BFF 新色（`x-track: green`），送到 API 新色（`subset: blue`）。

**一次性的前提（第一次採用 (b′) 時做，之後每一輪都已經在）：**
- API 兩色的 CORS 都已加上 `Allow-Headers: x-track`、`Expose-Headers: x-api-track`。這必須**先於**任何帶 interceptor 的前端上線。
- 前端的共用模組（interceptor ＋ `withTrack()`）已在 BFF 的 image 裡。

**步驟（一列一個 commit；BFF 的 VS 照 3.4，回滾照 8.1）**

| # | 動作 | 改哪裡 | 驗收 | 這一步之後誰打到哪 | 壞了怎麼辦 |
|---|---|---|---|---|---|
| 0 | 開工：先確認兩邊在休息狀態，再填上面的四格表，寫進這一輪的 PR／發布紀錄 | — | API 的 VS **只有 `default`**（有殘留的 `bff-*-to-api-*` 代表上一輪的第 9 步還沒做，先做完再開工）；BFF 的 VS 只有 `primary`／`default`。確認之後，兩邊的正式色才各自看自己 VS 的 `default` | 所有人 → BFF blue → API green | — |
| 1 | 部署 API blue（新版 image） | 後端 repo：API blue 的 Deployment | Pod Ready；API VS 還沒有規則指向 blue | 不變 | revert 這個 commit |
| 2 | API VS 加 `bff-green-to-api-blue`（header 或 query → `subset: blue`） | 後端 repo：API 的 VS，單獨一個 commit | 用 curl：帶 `x-track: green` → `x-api-track: blue`；不帶 → `x-api-track: green` | 新載入的頁面都是 BFF blue → `x-track: blue` → `default` → API green。例外：開過上一輪的 BFF green 分頁（落後兩版）從這時起打到 API blue | revert 這個 commit |
| 3 | 部署 BFF green（新版 image） | dev/k8s：`21-deployment-green.yaml` 的 image tag（改 ConfigMap 的話跑 `sync-config-hash.sh`） | Pod Ready；`validate.sh` ALL PASS | 不變（BFF VS 還沒有規則到 green） | revert 這個 commit |
| 4 | 階段 1 pilot：加 `to-green`、`pin-green` | dev/k8s：`30-virtualservice.yaml` | pilot 開 `?track=green`：user info 回應 `x-app-track: green`；API 回應 **`x-api-track: blue`**（是 API 新色，不是 BFF 新色）；Network 篩 API 網域，每個請求都帶 `x-track` 或 `?x-track` | pilot → BFF green → API blue；其他人 → BFF blue → API green | 新前端壞：revert BFF VS。新後端壞：先 revert 第 2 步，再 revert BFF VS |
| 5 | 階段 2：`split` 90/10 → 50/50，每一檔一個 commit | dev/k8s | 依 `destination_version` 並排比 API blue／green 的 5xx 比例與 p95 | 新頁面依權重：green 頁面 → API blue；blue 頁面 → API green | 同上，順序見 §1.2「回滾」 |
| 6 | 階段 2.9 排空：`split` 0/100，照 5.4 至少等 28800 秒 | dev/k8s | 同上 | 新使用者全部 → BFF green → API blue；帶 blue cookie 的人留在 BFF blue → API green | 同上 |
| 7 | 階段 3 完成：`primary`、`default` → green，拿掉 to-／pin-／split | dev/k8s | `x-app-track: green` 的比例到 100% | 新頁面全部 → BFF green → API blue；還開著的 BFF blue 頁面 → API green | **新前端壞：** 照 8.1 一次 revert 這一輪的 BFF VS commit，API 那條規則照留（之後新頁面是 blue → `default` → API green）。**新後端壞：** 照 §1.2「回滾」，**先**拿掉 API 那條規則、**再** revert BFF VS；只 revert BFF VS 的話，還開著的 green 頁面會繼續打壞掉的 API blue |
| 8 | 觀察期 | — | 監控；兩色的 Deployment 都保留 | 同上 | 同上 |
| 9 | API 收尾：`default` → blue，同一個 commit 拿掉 `bff-green-to-api-blue` | 後端 repo：API 的 VS | curl 不帶 header → `x-api-track: blue`；API VS 只剩 `default` | 所有人 → API blue。還開著的 BFF blue 舊頁面 → API blue（舊前端 ＋ 新 API，靠相容） | 把 `default` 改回 green（API 舊正式色）。BFF 已經是 green，這是「新前端 ＋ 舊 API」，見 §1.2「回滾」 |
| 10 | 下一輪：照第 0 步先確認 API VS 只剩 `default`，再重新填四格表 | — | BFF 正式 green／新 blue；API 正式 blue／新 green | — | — |

- **第 4 步的 `x-api-track` 是整輪最重要的一個驗收。** 它要等於 **API 新色（blue）**；看到 green 就代表規則照抄了同色範例，BFF 新頁面正在打舊 API。
- **第 2 步要在第 4 步之前。** 反過來的話，pilot 帶 `x-track: green` 沒有規則接，落到 `default`（API green ＝ 舊版），驗到的是「新前端 ＋ 舊 API」。
- 只上後端（②）時：第 3 步的 BFF green 用跟正式色相同的 image，其他步驟一樣。只上前端（①）時：跳過第 1、2、9 步，API 的 VS 整輪不動。
- 每一步會碰到哪些不成對的窗口：第 2 步起是「開過整整一輪的分頁」；第 4–8 步的回滾是「新前端 ＋ 舊 API」；第 9 步是「觀察期後的舊頁面」。對策都在 §1.2「不成對的窗口」。

### 1.5 (b′) 上線步驟 × 三種情境

**(b′) 下，分流只在 BFF 的 VS 做。** BFF 的 VS 照 3.4 走完整套階段（一個階段一個 commit，跟 After §3 一樣）；API 的 VS（後端 repo）只在 ②③ 加一條 `bff-<BFF 新色>-to-api-<API 新色>`，觀察期後收回，① 整輪不動。
- 後端的顏色 ＝ 頁面的顏色：頁面載入時從 user info 的 `x-app-track` 記下 `pageTrack`，interceptor 帶成 `x-track`，不經過 axios 的 URL 由 `withTrack()` 帶 `?x-track`（§1.2）。
- 圖：`tasks/bff-gateway-release-phases-interim-header.excalidraw`。After 版見 §3。

**一次性前提（第一次採用 (b′) 時做，之後每一輪都已經在）**
- **後端先上：** API 兩色的 CORS 都加上 `Allow-Headers: x-track`、`Expose-Headers: x-api-track`，兩色一致（preflight 落在 `default`）。
- **前端後上：** 共用模組（interceptor ＋ `withTrack()`）已在 BFF 的 image 裡，每個 axios instance 都掛上了。
- 順序反過來的話，帶 `x-track` 的前端一上線，preflight 就會被 API 擋掉。

**每一輪開工**
- 照 §1.2「日常操作」第 1 條：先確認 API 的 VS **只有 `default`**、BFF 的 VS 只有 `primary`／`default`，再填四格表。
- 兩邊的新色不同（例如前幾輪只上過後端）時，規則名稱跟 BFF 新色、`subset` 跟 API 新色，完整例子見 §1.4。下面的範例是兩邊新色相同的情況。

**階段表**（範例：BFF、API 的正式色都是 blue，這一輪的新色都是 green。API 的 VS 那一欄只適用 ②③；① 整輪不動）

| 階段（一個 commit） | BFF 的 VS（dev/k8s，3.4） | API 的 VS（後端 repo；②③） | 誰到哪裡（頁面色 → API 色） | 驗收 |
|---|---|---|---|---|
| 開工 | `primary`、`default` → blue | 只有 `default` → blue | 所有人 → BFF blue → API blue | 兩個 VS 都在休息狀態；四格表已填 |
| 準備 | 不動；部署 BFF green（image 依情境，見下表；改 ConfigMap 要跑 `sync-config-hash.sh`） | **先**部署 API green、Ready，**再**單獨一個 commit 加 `bff-green-to-api-green`（header 或 query `x-track: green` → `subset: green`，回應 set `x-api-track: green`） | 新頁面都是 blue → `x-track: blue` → `default` → API blue。例外：開過上一輪的分頁帶的正是 green，從加上規則起打到 API green（§1.2「不成對的窗口」） | BFF green、API green 的 pod Ready；curl 帶 `x-track: green` → `x-api-track: green`，不帶 → `blue` |
| 1 pilot | 加 `to-green`、`pin-green`；`primary`、`default` → blue | 不動 | pilot（`?track=green`）→ BFF green → API green（①：落到 `default` → API blue）；其他人 → blue → blue | pilot 的 user info 回 `x-app-track: green`；API 回應的 `x-api-track` ②③ 是 green、① 是 blue；Network 篩 API 網域，每個請求都帶 `x-track` 或 `?x-track` |
| 2 分流 | `to-green`、`pin-green`、`pin-blue`、`split` 90/10 → 50/50（每一檔一個 commit；每個 destination add 自己顏色的 cookie）、`default` → blue | 不動 | 沒有 cookie 的新頁面依權重分色，之後由 pin 固定；頁面是哪一色，API 就是哪一色（①：API 都是 blue） | 依 `destination_version` 並排比兩色的 5xx 比例與 p95（②③ 也比 API） |
| 2.9 排空 | 同 2，`split` 0/100；照 5.4 至少等 28800 秒 | **不動**（(b) 要在這裡改 `default`，(b′) 不用） | 新使用者全部 → green；帶 blue cookie 的人由 `pin-blue` 留在 blue → API blue | 同上 |
| 3 完成 | `primary`、`default` → green，拿掉 to-／pin-／split | 不動 | 新頁面全部 → BFF green → API green（①：API blue）；還開著的 blue 頁面 → API blue，直到重新載入 | `x-app-track: green` 的比例到 100% |
| 觀察期 | 不動；兩色的 Deployment 都保留 | 不動 | 同上 | 監控 |
| 觀察期後收尾（②③） | — | 單獨一個 commit：`default` → green，同一個 commit 拿掉 `bff-green-to-api-green` | 所有人 → API green；還開著的 blue 舊頁面也打到 API green（舊前端 ＋ 新 API，靠相容） | curl 不帶 header → `x-api-track: green`；API 的 VS 只剩 `default`（下一輪的開工檢查靠它） |

**回滾：看哪一邊壞**（細節與窗口見 §1.2「回滾」）
- **新後端壞（②③）：** 先拿掉 API VS 的 `bff-green-to-api-green`（已經收尾的話，把 `default` 改回 blue），再照 8.1 一次 revert 這一輪的 BFF VS commit。② 的前端沒變，拿掉規則之後就全部回到舊 API；BFF 的 VS 照樣 revert，讓下一輪從休息開始。
- **新前端壞（①③）：** 先 revert BFF 的 VS。③ 再改 API 的 VS（拿掉規則，或把 `default` 改回 blue）。① 的 API 整輪沒動，revert BFF 的 VS 就夠了。
- 兩步之間是「新前端 ＋ 舊 API」的窗口（③），兩個 VS 在不同 repo，間隔要盡量短。

**三種情境的差別**

| | ① 只上前端 | ② 只上後端 | ③ 前後端都進版 |
|---|---|---|---|
| BFF green 的 image | 新版 | 與 blue 相同（不重 build） | 新版 |
| API green | 不動 | 部署新版 | 部署新版 |
| API 的 VS | 整輪不動（只有 `default`） | 準備時加 `bff-green-to-api-green`，觀察期後收回 | 同 ② |
| 進階段 1 之前要確認 | BFF green 的 pod Ready | API green Ready **而且**規則已加。沒有規則：pilot 落到 `default`（舊 API），驗不到新後端；有規則但 API green 沒 Ready：空 subset → 503 | 同 ②，加上 BFF green 的 pod Ready |
| pilot 驗的組合 | 新前端 ＋ 正式 API | 現行前端 ＋ 新 API | 新前端 ＋ 新 API（不成對的組合驗不到） |
| pilot 驗收證據 | `x-app-track: green`；`x-api-track: blue`（API 正式色） | `x-app-track: green`；`x-api-track: green`（API 新色） | 同 ② |
| 觀察期後 | API 不動 | `default` → green 並拿掉規則（**必要**：下一輪的開工檢查靠它） | 同 ② |
| 回滾 | revert BFF VS | 先拿掉 API 的規則，再 revert BFF VS | 看哪一邊壞（上方） |
| 後端要相容 | 沒有額外要求 | 前端沒變，沒有額外要求 | 新 API 相容上一版前端（觀察期後的舊頁面、開過整輪的分頁）；舊 API 要能承受新前端（回滾） |

**一列一個 commit（以 ② 只上後端為例）**

| # | 動作 | 改哪裡 | 驗收 | 壞了怎麼辦 |
|---|---|---|---|---|
| 0 | 開工：確認 API 的 VS 只剩 `default`，填四格表 | — | 有殘留的 `bff-*-to-api-*` → 先做完上一輪的收尾 | — |
| 1 | 部署 API green（新版 image） | 後端 repo：API green 的 Deployment | Pod Ready；API 的 VS 還沒有規則指向 green | revert 這個 commit |
| 2 | API 的 VS 加 `bff-green-to-api-green` | 後端 repo：API 的 VS，單獨一個 commit | curl 帶 `x-track: green` → `x-api-track: green`；不帶 → `blue` | 拿掉這個 commit |
| 3 | 部署 BFF green（② 與 blue 相同的 image；③ 新版） | dev/k8s：`21-deployment-green.yaml` 的 image tag（改 ConfigMap 的話跑 `sync-config-hash.sh`） | Pod Ready；`validate.sh` ALL PASS | revert 這個 commit |
| 4 | 階段 1 pilot：加 `to-green`、`pin-green` | dev/k8s：`30-virtualservice.yaml` | pilot 開 `?track=green`：`x-app-track: green`、`x-api-track: green` | 先拿掉第 2 步的規則，再 revert BFF 的 VS |
| 5 | 階段 2：`split` 90/10 → 50/50，每一檔一個 commit | dev/k8s | 並排比 API blue／green 的 5xx 比例與 p95 | 同上 |
| 6 | 階段 2.9：`split` 0/100，照 5.4 至少等 28800 秒 | dev/k8s | 同上 | 同上 |
| 7 | 階段 3：`primary`、`default` → green | dev/k8s | `x-app-track: green` 的比例到 100% | 同上 |
| 8 | 觀察期 | — | 監控；兩色的 Deployment 都保留 | 同上 |
| 9 | API 收尾：`default` → green，同一個 commit 拿掉規則 | 後端 repo：API 的 VS | 不帶 header → `x-api-track: green`；API 的 VS 只剩 `default` | 把 `default` 改回 blue |
| 10 | 下一輪：照第 0 步 | — | BFF、API 的正式色都是 green | — |

- **① 只上前端：** 跳過第 1、2、9 步；第 3 步換新版 image；第 4 步驗收 `x-api-track: blue`（API 正式色）；回滾只要 revert BFF 的 VS。
- **③ 前後端都進版：** 同 ②，第 3 步換新版 image；回滾看哪一邊壞（新前端壞：先 revert BFF 的 VS，再拿掉 API 的規則）。
- **第 2 步一定在第 4 步之前。** 反過來的話，pilot 帶 `x-track: green` 沒有規則接，落到 `default`（舊 API）。
- **兩邊新色不同時**照 §1.4，步驟一樣，只是規則名稱與 `subset` 不同。

**跟 After（§3）的差別**

| | (b′) | After |
|---|---|---|
| 後端的顏色從哪來 | 頁面的 `pageTrack`（前端帶 `x-track`） | BFF 那一色 ConfigMap 的 `track`（SCG 帶 `x-track`） |
| 不經過 axios 的請求 | 要經過 `withTrack()` | 不需要（都經過 BFF） |
| 不成對的窗口 | 回滾、觀察期後的舊頁面、開過整輪的分頁、漏掉 `withTrack()` 的請求（§1.2） | 回滾 |
| cookie 到期（8h） | 401 → 重新載入 → 靜默登入；階段 2／2.9 可能換色（§1.6） | 同左（BFF 的 VS 一樣） |
| 一樣的地方 | BFF 的 VS 照 3.4；API 的 VS 只在 ②③ 加一條、觀察期後收回；回滾看哪一邊壞 | 同左 |

### 1.6 `epmm-track` cookie 到期會怎樣（例外情況）

- 圖：`tasks/bff-cookie-expiry-cases.excalidraw`。
- 這一節講的是 BFF 的 VS 種的 `epmm-track`（3.4），(b) 的 `epmm-track-prd` 放在最後一小段。
- 一句話：**cookie 到期本身不報錯，它只決定使用者下一個請求被送到哪一色。** 使用者真正感覺得到的，是那一刻 session 還在不在。

**四個時鐘（照時間順序）**

| 時鐘 | 長度 | 從什麼時候算 | 會不會因為使用者還在操作而延長 | 來源 |
|---|---|---|---|---|
| `epmm-track` 的 `Max-Age` | 28800 秒（8h） | VS 發出 `Set-Cookie` 的那一刻 | **不會**：pin 規則不重發 | 3.4 |
| `epmm-affinity`（DR 親和 cookie）的 `ttl` | 28800s（8h） | Envoy 產生它的那一刻 | **不會**：請求帶著它就不重發 | 3.3 |
| servlet session timeout | 8h | 最後一個請求 | **會**：這是「閒置」上限 | 3.5 |
| Keycloak SSO Session Idle／Max | 10h／12–14h | Idle：最後一次活動；Max：登入那一刻 | Idle 會，Max 不會 | 後端 repo `docs/keycloak-realm-checklist.md` |

所以 idle 超過 8 小時回來時，前三個通常**同時**已經沒了；連續操作超過 8 小時的人則是 cookie 到期、session 還活著。

**按下按鈕之後的共同路徑**

1. 按鈕送出 XHR 到 BFF 的 `/rs/**`，請求裡沒有 `epmm-track`，`pin-green`／`pin-blue` 都比對不到，落到哪一條規則看**當下**的階段（下表）。
2. 落到的那一色、那一個 pod 上**沒有他的 session**（閒置過期；或換了色、換了 pod）→ BFF 對 `/rs/**` 回 **401**（`HttpStatusEntryPoint`，不是 302，見後端 repo `SecurityConfig`）。
3. SPA 收到 401 → 整頁導回目前網址（`window.location.assign(location.href)`，後端 repo `docs/auth-workflow.md`）→ 302 到 Keycloak：
   - SSO 還活著（10h 內）→ `prompt=none` 靜默登入，使用者只看到一下跳轉。
   - SSO 已過期或碰到 Max → 出現登入畫面。
4. 頁面重新載入，拿到這一色的 `index.html`；user info 的 `x-app-track` 重新設定 `pageTrack`（(b′)），之後的 `x-track` 跟著新頁面色。
5. **代價：** 還沒存的表單內容會不見。前端沒照 401 約定實作的話，按鈕只會報錯、不會重新登入。

**例外情況**

| # | 情況 | 當下階段 | 沒有 cookie 的請求落到 | 結果 | 使用者看到 |
|---|---|---|---|---|---|
| A | idle 超過 8h | 休息、階段 1、階段 3 | `primary`／`default` | 正式色；session 已過期 → 401 | 靜默重新登入（10h 內） |
| B | idle 超過 8h | 階段 2、2.9 | `split` 重抽，種下抽到那一色的 cookie | **可能換色**；session 已過期 → 401 | 靜默重新登入，之後在新的顏色 |
| C | idle 期間已經進到階段 3 | 階段 3 | `default` | 新的正式色；頁面重新載入後前後端成對 | 靜默重新登入，拿到新版頁面 |
| D | 階段 1 的 pilot | 階段 1 | XHR 不帶 `?track=green`，`to-green` 比對不到 → `primary` | **掉回正式色（blue）** | 靜默重新登入，但已經不在 green；要重新開一次 `?track=green` |
| E | **連續操作**超過 8h（session 還活著） | 階段 2、2.9 | `split` 重抽 | 換色就落到沒有 session 的 pod → 401 | 「被登出一下又回來」（3.4 殘餘風險第 2 點） |
| F | 連續操作超過 8h | 其他階段 | 同一色 | 但 `epmm-affinity` 也到期 → 可能換到同色另一個 pod → 401 | 同上（3.3 殘餘風險） |
| G | 回來時超過 SSO Idle 10h，或碰到 SSO Max | 任何階段 | 同 A–F | 401 → Keycloak 要求輸入帳密 | 登入畫面 |

**(b) 與 (b′) 在這件事上的差別**

- **(b′)：** API 的顏色跟著 `pageTrack`。頁面沒重新載入之前，`pageTrack` 不變，按鈕打 API 的請求照舊色走（就算 BFF 那邊已經換色）；401 → 重新載入之後才跟著新的頁面色。
- **(b)：** API 也靠 cookie（`epmm-track-prd`，同樣 `Max-Age=28800`）。到期後打 API 的請求沒有 cookie → 落到 API 的 `default`（API 正式色）；在頁面重新載入之前，可能是「BFF 舊色頁面 ＋ API 正式色」（§1.1「不成對的時間窗」）。

**對發布流程的意義**

- **2.9 至少等 28800 秒才進階段 3**，就是在等所有帶 blue cookie 的人自然過期；等滿之後 `pin-blue` 不再留人，拿掉它不會讓任何人換色（3.4、5.4）。
- A–F 都靠「401 → 整頁重新載入 → 靜默登入」收回來，所以前端的 401 處理是必要項目（現在的約定見後端 repo `docs/auth-workflow.md`；After 版加上標記 header、避免無限 reload，見 §2.7、§8）。
- E、F 的根本解是 Spring Session ＋ Redis（session 不再綁 pod），不在這次範圍。

## 2. After（目標）

### 2.1 流量路徑

```
瀏覽器 ─ 同 origin：${prefix}/rs/api/**（__Host-JSESSIONID、X-XSRF-TOKEN；不需要 CORS）
  → Istio gateway → BFF VS（3.4 的規則與階段不變，只改 retry 政策，見 2.5）→ BFF blue／green
BFF（Spring Cloud Gateway Server WebMVC）
  → SetRequestHeader x-track ← app.downstream.track（每色 ConfigMap）
  → RemoveRequestHeader Cookie、Authorization；RemoveResponseHeader Set-Cookie
  → TokenRelay（既有的 OAuth2AuthorizedClientManager）
  → https://orders.internal.example.com → 內部 gateway → API VS（依 x-track）→ API blue／green
API：resource server，驗 iss ＋ aud；sidecar 掛 RequestAuthentication ＋ AuthorizationPolicy
```

### 2.2 路由（BFF 兩色 ConfigMap 的 application.yml，只有 track 不同）

```yaml
spring:
  cloud:
    gateway:
      server:
        webmvc:
          routes:
            - id: orders
              uri: ${app.downstream.base-url}
              predicates:
                - Path=${app.context-prefix}/rs/api/orders/**
              filters:
                - StripPrefix=3                         # 去掉 gui_epmmFormQuery、rs、api → API 收到 /orders/**
                - SetRequestHeader=x-track, ${app.downstream.track}
                - RemoveRequestHeader=Cookie            # BFF 的 session cookie 不送給 API，也不進 API 的 log
                - RemoveRequestHeader=Authorization     # 瀏覽器帶來的不可信；由 TokenRelay 重新設定
                - RemoveResponseHeader=Set-Cookie       # API 不能替 BFF 的網域發 cookie
                - TokenRelay=keycloak                   # registration id（application.yml:149）
app:
  downstream:
    base-url: https://orders.internal.example.com      # 兩色同一個字面值
    track: green                                        # 必填、沒有預設值；只能是 blue 或 green
```

設定的理由：
- **路徑放在 `/rs/api/**`**：直接沿用現有的 401 契約和 CSRF。放在 `/api/**` 的話，session 失效時會回 302，fetch 跟不了。
- **`SetRequestHeader`**：一次完成「移除舊值、加上新值」，所以瀏覽器偽造的 `x-track` 不會被帶下去，filter 順序變了也不會出現重複的 header。
- **`X-Forwarded-*`**：要嘛也移除，要嘛 API 不信任它。
- **SCG 的版本**：artifact（`spring-cloud-starter-gateway-server-webmvc`）和屬性前綴要先在 start.spring.io 確認，挑跟 Boot 4.2 相容的 Spring Cloud release train。
- **退路**：自己寫 proxy controller，搭配既有的 `ServletOAuth2AuthorizedClientExchangeFilterFunction`。上面每個 filter 的語意都要自己實作。

### 2.3 選色：成對換色（header 版）

- **單一 host。** 兩色 ConfigMap 的 `base-url` 相同，只有 `app.downstream.track` 不同。
- **track 直接寫 API 的顏色**（不是 BFF 的顏色）：BFF 那一色的 ConfigMap 自己就完成了「BFF 色 → API 色」的翻譯，所以 API 的 VS 不需要配對表。
- **每一色的 track 怎麼填：**
  - ① 只上前端：兩色都填 API 正式色。
  - ②③：BFF 新色填 **API 新色**。顏色交錯時（例如 BFF 新色 green、API 新色 blue）就填 blue。
- **每一輪角色對調時都要重填 track**，這一步要寫進 SOP。validate 只擋得了格式，看不到 API 那邊實際的版本。
  - 執行期的證據：API VS 在回應帶上 `x-api-track`，pilot 在 DevTools 看 `/rs/api` 的回應。
- **為什麼「舊 JS 打新 BFF」不用相容：**
  - session 在記憶體、兩色各自獨立。使用者被換到另一色後，第一個 `/rs/api` 就會拿到 401。
  - 前端看到帶標記的 401 就整頁 reload，reload 之後拿到的是新色的 bundle。
  - 所以「舊 JS 打新 BFF」在第一個請求就被擋下。
- **API 仍要相容上一版：** 回滾時兩個 VS 不在同一個 repo，先改 API 的那段時間，新色 BFF 的請求會打到舊 API（或先改 BFF 時反過來）。這個窗口任何藍綠都避不開（同 §1.2「不成對的窗口」）。觀察期後把 API 的 `default` 換成新色的那一刻則沒有人受影響：階段 3 之後 BFF 舊色已經沒有流量（`pin-blue` 在階段 3 就拿掉了）。共用 DB 仍然要 expand／contract。

### 2.4 API 的 VS（後端 repo，綁內部 gateway）

跟過渡期同一個原則：**平常只有 `default`；有新後端的那一輪（②③）才加一條 `to-<API 新色>`，觀察期後同一個 commit 把 `default` 換成新色並拿掉它；任何規則都不准指向舊版 API。**

| 狀態 | API 的 VS |
|---|---|
| 休息（每一輪結束後） | **只有** `default → API 正式色` |
| ① 只上前端 | **不動**：BFF 兩色的 track 都是 API 正式色，沒有規則接 → `default` |
| ②③ 有新後端（準備） | API 新色 Ready 後，加**一條** `to-<API 新色>`（單獨一個 commit） |
| ②③ 觀察期後 | `default → API 新色`，同一個 commit 拿掉 `to-*` |

範例：API 正式色 blue，這一輪 API 新色 green。

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata: { name: orders }
spec:
  hosts: [orders.internal.example.com]
  gateways: [<internal-gateway>]          # 名字未定，不要猜
  http:
    - name: to-green                       # 只在 ②③；觀察期後拿掉
      match: [{ headers: { x-track: { exact: green } } }]
      route:
        - destination: { host: orders.ns.svc.cluster.local, subset: green }
          headers: { response: { set: { x-api-track: green } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
    # 不寫 to-blue：track 是 blue（API 正式色）的請求走 default 就到 blue
    - name: default                        # 沒有規則接的 x-track、沒帶 x-track → 正式色
      route:
        - destination: { host: orders.ns.svc.cluster.local, subset: blue }
          headers: { response: { set: { x-api-track: blue } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
```

每條規則都明寫 `retries`。沒寫的話會套用 Istio 的預設重試。

**為什麼不能讓 `to-green`、`to-blue` 兩條永遠都在：** 閒置的那一色就是**舊版**。BFF 某一色的 ConfigMap 只要 track 寫錯或忘了改（例如上一輪留下的值），就會被規則帶去舊 API，而且沒有錯誤訊息。只留 `default` 加上最多一條指向**新版**的規則，寫錯的 track 最多落到 `default`（正式色）。這跟 §1.1、`design-backend-to-backend.md` 是同一個原則。

### 2.5 重試與 timeout：寫入不能被重送

- **問題：** 3.4 的每條規則都是 `perTryTimeout: 4s`，而且 `retryOn` 含 `reset`。BFF 開始轉發寫入之後，一個超過 4 秒的 POST 最多可能被送到 API 三次。
- **作法：** 不另外加 `api` 規則，改 3.4 **全部規則**的 retry 政策：
  - `retryOn: "connect-failure,refused-stream"`，拿掉 `reset`。這兩種都發生在請求送進 app 之前，重送是安全的。
  - `perTryTimeout: 15s`，等於 `timeout`。
- **為什麼不加 `api` 規則：**
  - 一條規則不可能同時把人 pin 在兩色。
  - 要做就得在每個階段複製 to-／pin-／split 的 api 版本，還會撞到 [12] 的 prefix 檢查和 [17] 的依名稱分階段。
  - 改 retry 政策的話，規則名稱、prefix、序列都不變，[12] 和 [17] 的結構不用動。
- **timeout 梯度：** BFF VS 15s ＞ SCG 對下游的 read timeout 約 11s ＞ API VS 10s。
  - SCG 要預留時間，因為 TokenRelay 有時會先向 Keycloak refresh token。
  - SCG 的屬性名稱要依 release train 確認。

### 2.6 安全

- **token audience**
  - 在 Keycloak 給**只掛在 BFF client 上的專用 client scope** 加 audience mapper，讓 token 的 `aud` 包含 API。不能設成 realm 的預設 scope，否則每個 client 的 token 都會帶這個 `aud`。
  - API 要驗 `aud`，只驗 `azp` 不夠。
  - **這一步要在 BFF 開始轉發之前完成**（遷移第 0 步）。
- **防止 `x-track` 被偽造：** 放在 API 的 sidecar 上做。
  - JWT 是端到端帶過去的，所以不受 gateway 影響。
  - 只靠「API 只掛在內部 gateway」擋不住：經過 gateway 之後，API 看到的身分是 gateway。

```yaml
apiVersion: security.istio.io/v1
kind: RequestAuthentication
metadata: { name: orders-keycloak }
spec:
  selector: { matchLabels: { app: orders } }
  jwtRules:
    - issuer: "<keycloak-issuer>"
      jwksUri: "<keycloak-issuer>/protocol/openid-connect/certs"
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata: { name: orders-x-track-bff-only }
spec:
  selector: { matchLabels: { app: orders } }
  action: DENY
  rules:
    - when:
        - key: request.headers[x-track]
          values: ["*"]
        - key: request.auth.claims[azp]
          notValues: ["<bff-client-id>"]
```

- **跟後端打後端的關係：** 這條 DENY 只讓 BFF 帶 `x-track`。其他後端如果也照 `design-backend-to-backend.md` 帶 `x-track` 打這支 API，要把它們的 client id 一起加進 `notValues`（同那份 §7.8 的允許清單），否則會被 403。
- **待確認：** 「帶 `x-track` 但沒有 JWT」的請求會不會被這條 DENY 擋下，要在叢集實測。Security reviewer 依 Istio 對 negated condition 的語意判斷會被擋，但沒有對照官方文件。
- **cookie 和 token 不外流：** Cookie 和 Set-Cookie 都不轉送；token 只在 BFF 與 API 之間傳遞，不經過瀏覽器。
- **CSRF：** `/rs/api` 已經由 Spring 預設強制。axios 1.x 只在**同 origin** 時自動帶 `X-XSRF-TOKEN`，After 正好是同 origin，前端驗收要寫明 axios 版本。
- **token refresh：**
  - TokenRelay 必須用既有的 `OAuth2AuthorizedClientManager`，不能另外建一個。
  - 若 Keycloak 開了 refresh token rotation，要確認 reuse 設定，避免多個 refresher 同時刷新、互相作廢對方的 token。

### 2.7 401 與 reload（避免無限迴圈）

- BFF 的 `/rs/**` 401 entry point 加上標記 header `X-BFF-Session: expired`。
- SPA 只在看到這個標記時才整頁 reload，而且 30 秒內最多 reload 一次。
- API 自己回的 401（例如 aud 沒設好），SCG 改成 502、不帶標記。不然 BFF 的 session 明明有效，SPA 卻會無限 reload。

## 3. 上線步驟 × 三種情境

(b′) 過渡期的版本見 §1.5。

**After 架構下，分流只在 BFF 的 VS 做。** BFF 的 VS 照 3.4 走完整套階段；API 的 VS（後端 repo）只在 ②③ 加一條 `to-<API 新色>`、觀察期後收回，① 完全不動（§2.4）。
- 後端的顏色由 BFF 那一色 ConfigMap 的 `track` 決定，透過 SCG 帶 `x-track` 給 API。
- 三種情境走同一套階段（3.4；規則序列與 validate [17] 一致），差別只在「準備」那一步，也就是 BFF green 裝了什麼。

| 階段（一個階段一個 commit） | BFF VS 規則（依序） | 誰到哪裡 |
|---|---|---|
| 準備／休息 | `primary` → blue、`default` → blue | 所有人 → BFF blue。BFF green 已部署新版、track 已填好，但沒有人進得去 |
| 1 pilot | `to-green`（`?track=green`，add Set-Cookie `epmm-track=green`）、`pin-green`、`primary` → blue、`default` → blue | 只有開過 `?track=green` 的人進 BFF green（靠 cookie 黏住）；其他所有人完全導向 blue |
| 2 分流 | `to-green`（保留）、`pin-green`、`pin-blue`、`split` 90/10（每個 destination 各自 add 自己顏色的 cookie）、`default` → blue | 沒有 cookie 的人依權重分色，拿到 cookie 後就固定；pilot 入口照舊 |
| 2.9 排空 | 同 2，`split` 改成 0/100 | 新使用者全部進 green；帶 `epmm-track=blue` 的人由 `pin-blue` 留在 blue，到 cookie 到期（8h） |
| 3 完成 | `primary`、`default` → green（拿掉 to-、pin-、split） | 所有人進 green（新的休息狀態，角色對調） |
| 回滾 | `git revert` 這一輪所有 BFF VS commit，回到休息 | 所有人回 BFF blue。blue 的 track 是 blue，沒有規則接 → `default`（API blue），API 的 VS 不用動。**已經做完 API 收尾（`default` → green）的話**，要先把 API 的 `default` 改回 blue，再 revert BFF VS |

還在 `pin-blue` 上的人進到階段 3 會被換到 green。這時 BFF green 沒有他的 session，第一個 `/rs/api` 會拿到帶標記的 401，前端整頁 reload 後就是新色的 bundle。

| | ① 只上前端 | ② 只上後端 | ③ 前後端都進版 |
|---|---|---|---|
| BFF green 的 image | 新版 | 與 blue 相同（不重 build） | 新版 |
| BFF green 的 `track` | blue（正式 API） | green | green |
| API green | 不動 | 部署新版，Ready 後 API VS 加 `to-green`（後端 repo，單獨 commit） | 同 ② |
| 進階段 1 前要確認 | BFF green 的 pod Ready | API green Ready 才進階段 1（反過來 pilot 會打到空 subset → 503） | 同 ② |
| pilot 驗的組合 | 新前端 ＋ 正式 API | 現行前端 ＋ 新 API | 新前端 ＋ 新 API（成對） |
| pilot 驗收證據 | `x-app-track: green` | `x-app-track: green` ＋ `/rs/api` 回應帶 `x-api-track: green` | 同 ② |
| 階段 3 之後 | API 不動 | 觀察期後，API VS 的 `default` → green，同一個 commit 拿掉 `to-green`（**必要步驟**：回到「只有 `default`」，下一輪才不會留著指向舊版的規則） | 同 ② |
| 回滾 | revert BFF VS | revert BFF VS → 自動回到 API blue | 同 ② |

**階段 1 的 `to-green`（After 版 retry）：**

```yaml
- name: to-green
  match:
    - uri: { prefix: /gui_epmmFormQuery }
      queryParams:
        track: { exact: green }
  route:
    - destination:
        host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
        subset: green
        port: { number: 8080 }
  headers:
    response:
      set: { x-app-track: "green" }
      add:
        Set-Cookie: "epmm-track=green; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
  timeout: 15s
  retries:
    attempts: 3
    perTryTimeout: 15s                          # 原本 4s
    retryOn: "connect-failure,refused-stream"   # 拿掉 reset
```

其餘規則（pin-、split、primary）照 3.4 的範本，只改同樣的兩個欄位。

## 4. 遷移步驟（每一步都能單獨回滾）

| 步驟 | 做什麼 | 回滾 |
|---|---|---|
| 0 基礎設施（後端 repo／平台） | 內部 gateway、`orders.internal` 的 DNS／TLS、API VS（§2.4，初始只有 `default`）、API 的 DR subset、Keycloak audience mapper（只掛 BFF client 專用 scope） | 刪除（這時還沒有流量） |
| 1 API | resource server 的 JWT 驗證先只記 log；掛 RequestAuthentication，先不掛 DENY | 移除 RA、關掉 log（RA 本身就會擋無效的 JWT） |
| 2 BFF | 加 SCG ＋ `/rs/api/**` 路由（兩色 track 都填正式色）；BFF VS 改 retry 政策（§2.5）；401 加標記（§2.7）。照 3.4 發布 | 照 3.4 revert（舊路由沒有人呼叫） |
| 3 前端 | axios baseURL 改成相對路徑 `${prefix}/rs/api`；只在看到標記的 401 才 reload。照 3.4 發布 | revert（API 仍掛在外部 gateway，舊前端照用） |
| 4a 盤點 | 查外部 gateway 上打 API、沒帶 Authorization 的請求（access log、`istio_requests_total`） | —（唯讀） |
| 4b 撤下外部入口 | 連續 7 天都沒有 4a 那種請求，才把 API 從外部 gateway 撤下 | 重新掛回外部 gateway |
| 4c 強制驗證 | JWT 強制驗 iss ＋ aud；掛上 AP 的 DENY | 拿掉 DENY 與 RA |
| 5 之後的發布 | ①②③ 都照 §3 | revert BFF VS |

- 第 4 步的閘門是**量得到的流量**，不是「舊色退場」：依 [13b]，兩色會一直保留 `replicas ≥ 2`。
- 4b 之前不能 revert 第 3 步。
- 之後若要讓後端獨立發布、不跟著 BFF 換色：加一個自訂 filter，讀 `orders-track` cookie，白名單只接受 `blue`／`green`，再 SetRequestHeader（照 `design-bff-code-and-direct-api.md` 的設計 A）。

## 5. After 的坑

- **BFF 成為熱路徑：** 要處理容量、HPA、連線池。
- **session 在記憶體：** pod 重啟或換色時使用者都要重新登入。目前靠 3.3 的 `epmm-affinity` 維持黏著；之後考慮 Spring Session（Redis）。
- **大檔、串流、WebSocket：** SCG WebMVC 要逐項確認，body 大小限制也要調整。
- **觀測：** BFF 的 log 記錄 `x-track`；用 `istio_requests_total{destination_version}` 比對兩色。

## 6. 還沒決定、要問的事

> 後端打後端（API 以 FQDN 呼叫另一支 API）的作法與情境，另見 `tasks/design-backend-to-backend.md`。

- **兩個 gateway 的名字：**
  - 內部 gateway 的名字。
  - BFF VS 的 `gateways` 目前仍綁 `istio-system/my-gateway`（已知過時，見 CLAUDE.md）。
  - 兩者都先問，不要自己猜。
- **SCG 的 release train、屬性前綴、read timeout 的屬性名稱。**
- **Keycloak 的 refresh token rotation 和 reuse 設定。**
- **§2.6 的 DENY 對「沒有 JWT」的請求是否成立**，要在叢集實測。
- **過渡期 (b)（§1.1）：**
  - **`<shared-parent>` 的實際值**：BFF 和 API 兩個 host 最窄的共同上層。值沒定之前，3.4 範本過不了 [17]。
  - **`<env>` 從哪裡來**：這套 manifest 只代表一個環境，還是 dev／stg 也從這裡部署？如果是後者，要先做分環境的 overlay，cookie 名稱才可能每個環境不同。
  - **API 的 VS 綁哪個 gateway**（`<api-gateway>`）。

## 7. dev/k8s 落地時要改的東西（另開一輪）

- **兩份 ConfigMap：**
  - 加 SCG 路由和 `app.downstream.track`。
  - `base-url` 改成兩色相同的字面值。
  - 跑 `scripts/sync-config-hash.sh`。
  - ConfigMap、Deployment 和檢查放在同一個 commit。
- **`30-virtualservice.yaml`：** 每條規則的 `retryOn` 拿掉 `reset`，`perTryTimeout` 改成 15s。VS 和 [12] 的修改放在同一個 commit。
- **`scripts/validate.sh`**，每一項都要反向測試：
  - **[12]：** 改 `WANT` 集合，加上 perTryTimeout 的期望值（3.4 先改）。
  - **新檢查：**
    - track 只能是 `blue` 或 `green`，而且不能含 `${`。
    - 路由存在，而且 `Path` 的前綴等於 `app.context-prefix`。
    - filters 必須有 `SetRequestHeader=x-track`、`RemoveRequestHeader=Cookie`、`RemoveRequestHeader=Authorization`、`RemoveResponseHeader=Set-Cookie`、`TokenRelay`。
  - **[8]：** 改寫成白名單：只有 `app.downstream.track`（以及 3.5.1 其餘允許的 key）可以不同，`base-url` 從白名單移除。
- **`CANARY-COMPLETE.md`：**
  - 3.4：全部範本的 retry、殘餘風險的說明。
  - 3.5.1：track 可以不同，base-url 必須相同。
  - 附錄 C：新增必填 key `app.downstream.track`。
  - 附錄 A.1／A.3：改成同 origin、不需要 CORS。
  - 第 5 章：track 的填寫與 `x-api-track` 驗收。
  - 第 8 章：回滾。
- **[18] SOP 檢查、[19] 流程圖：** 如果第 5／8 章的步驟或圖上的參數有變，一起改。
- **`CLAUDE.md`：**
  - track-a 不變式清單裡的 retryOn／perTryTimeout 描述。
  - 「已知過時」清單加上：上層 `dev/CLAUDE.md` 寫的 Boot 版本是 3.4.5，實際是 4.2.0。
- **後端 repo（不在這裡）：** API VS、DR、RequestAuthentication、AuthorizationPolicy、內部 gateway。

## 8. 前端要做的事（驗收項目）

- axios baseURL 改成 `${prefix}/rs/api`（相對路徑），拿掉 `api.example.com`。
- 401 只在帶 `X-BFF-Session: expired` 時才整頁 reload，30 秒內最多一次。
- 使用 axios 1.x，同 origin 時自動帶 `X-XSRF-TOKEN`。

## 9. Review 紀錄

**第一輪**（4 票 REJECT），修正如下：
- **Critical：**
  - SCG 會把 Cookie 轉送給 API → 加上 `RemoveRequestHeader=Cookie` 和 `RemoveResponseHeader=Set-Cookie`。
  - `/api/**` 不在 401 契約裡 → 改成 `/rs/api/**`。
- **Important：**
  - 改成驗 aud，並在第 0 步設定 audience mapper。
  - `x-track` 防偽造改在 API sidecar 上用 RequestAuthentication 加 azp 檢查。
  - 修正 token 存放位置的前提（不在 session 裡）。
  - API VS 補上 retries。
  - StripPrefix 寫明數值。
  - 補上第 0 步。
  - 寫明 N-1 的前提。
  - 寫明過渡期 (a) 的期間後端沒有 pilot。
  - 補上 dev/k8s 的落地清單。
  - 寫明取代了哪些舊的 design 文件。

**第二輪**（Security APPROVE，其餘 REJECT），修正如下：
- **只加一條 `api` 規則擋不住寫入重送，還會撞 [12]、[17]**（Correctness、Adversary、Repo rules 都提出）→ 改成修改 3.4 全部規則的 retry 政策（§2.5）。
- **reload-on-401 可能無限迴圈** → 401 加標記 header、reload 加上限、API 的 401 改成 502（§2.7）。
- **第 4 步的閘門放錯位置，也沒辦法驗證** → 拆成 4a／4b／4c，閘門改用量得到的流量。
- **忘記改 track，validate 抓不到** → API 回應帶 `x-api-track`，第 5 章加驗收步驟。
- **CLAUDE.md 的不變式清單要一起改**，VS 和檢查要放在同一個 commit。
- **Nit（都已處理）：**
  - audience mapper 只掛 BFF 專用 scope。
  - 移除瀏覽器帶來的 Authorization。
  - validate 補上 Set-Cookie／x-track 的檢查。
  - AP 寫出完整 YAML。
  - 第 1 步的回滾要連 RA 一起移除。
  - SCG timeout 預留 refresh 的時間。
  - `:317` 早就涵蓋 `/rs/api`。
