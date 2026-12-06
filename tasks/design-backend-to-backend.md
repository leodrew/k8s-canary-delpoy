# 設計：後端打後端（A 以 FQDN 呼叫 B）的藍綠作法與情境

圖：`tasks/bluegreen-backend-to-backend.excalidraw`。這份文件**還沒經過 review**。

**兩種情境**
- **情境一：A、B 都是自家的 service**（A 能改 code、也有 green）：§1–§6。
- **情境二：A 是別人家的 service**（不能改 code、沒有藍綠）：§7。

**前提與用語**
- A 是呼叫端的 API（例如 epmm 的後端），B 是被呼叫的另一支 API。
- **A 打 B 走 FQDN**，例如 `https://b.example.com`，經過 B 的 Istio gateway。這是我們主要的呼叫方式；直接打叢集內 host（`b.ns.svc.cluster.local`）比較少見，放在附錄 A。
- 「正式色」「新色」的意思同 `design-bff-gateway-before-after.md` §1。A 和 B 的正式色各自獨立。
- 前後端的部分見 `design-bff-gateway-before-after.md` §1.1／§1.2。

## 1. 打 FQDN 帶來的關鍵差異

- **路由發生在 B 的 gateway，不在 A 的 sidecar。** 這跟「瀏覽器打 API」一樣：B 的 VirtualService 綁 B 的 gateway，用 `hosts: [b.example.com]` 比對。不需要綁 `mesh`。
- **顏色只能靠 A 自己帶出去。** 請求到了 B 的 gateway，gateway 只看得到 HTTP 本身（host、path、header），看不到 A 是哪一色的 pod。
  - 所以附錄 A 的 `sourceLabels` 在這條路上用不了：官方說明的意思是限制規則只套用到帶這些 label 的 client workload（改述，原句見附錄 A），而在 gateway 上套用規則的是 gateway 自己，不是 A（後半句是推論）。
- **A 的 mesh 身分（mTLS）傳不到 B。** A → LB → B 的 gateway 這一段等於離開 mesh 再回來，B 的 AuthorizationPolicy 不能用 service account principal 認出 A。要認 A，就用 JWT（client credentials），也就是 After 的 RequestAuthentication 那一套（`design-bff-gateway-before-after.md` §2）。
- **A 的 sidecar 看到的是對外部 host 的連線。**
  - mesh 的 `outboundTrafficPolicy` 如果是 `REGISTRY_ONLY`，要先為 `b.example.com` 加 ServiceEntry，否則 A 根本出不去。
  - 用 HTTPS 時，A 的 sidecar 只轉送加密的連線，看不到 header；header 要到 B 的 gateway 解開 TLS 之後才被比對。這正是我們要的。
- **前面定下的原則照樣適用：B 的 VS 不准有指向舊版 B 的規則。** 平常只有 `default → B 正式色`；只有要 pilot B 新版的那一輪，才加**一條**指向 B 新色的規則；結束時把 `default` 換成新色，拿掉那條規則。

**這其實就是 After 的模式。** After 裡 BFF 打 API 也是走 FQDN（`orders.internal.example.com`），顏色由 BFF 那一色 ConfigMap 的 `app.downstream.track` 決定，由 SCG 帶成 `x-track`。這份設計是把同一個模式推廣到每一支後端。

## 2. 推薦作法：A 那一色的設定決定 B 的顏色，帶 `x-track`

### 2.1 A：每一色的 ConfigMap 多一個 key

```yaml
# A 的 green ConfigMap（application.yml 的片段）
app:
  downstream:
    b:
      base-url: https://b.example.com   # 兩色相同
      track: green                      # 必填、沒有預設值；只能是 blue | green
```

- `track` 漏寫要讓 A **啟動失敗**（Spring 用 `@Validated` ＋ `@Pattern`，或啟動時檢查），不能悄悄退回某一色。
- 改這個值等於改 A 的設定：A 的 ConfigMap 和 Deployment 的 `config-hash` 要在同一個 commit（跟本 repo 的規則一樣），A 的 pod 才會滾動重啟、讀到新值。

### 2.2 A：一個共用 interceptor

```java
// 每個打 B 的 client 掛一次；值來自 A 自己這一色的設定，不轉送上游傳來的 x-track
@Bean
RestTemplateCustomizer trackHeader(@Value("${app.downstream.b.track}") String track) {
  return rt -> rt.getInterceptors().add((req, body, ex) -> {
    req.getHeaders().set("x-track", track);   // set，不是 add：覆蓋任何上游帶進來的值
    return ex.execute(req, body);
  });
}
```

- `WebClient` 用 `ExchangeFilterFunction`，Feign 用 `RequestInterceptor`，寫法相同。A 打 B 的 client 有幾種，就要掛幾處（見 §6 待決事項）。
- 直接 `new RestTemplate()` 的地方不會經過 customizer，要改成注入 Spring 建好的 bean。

### 2.3 B：gateway 上的 VS

範例：B 的正式色是 blue，這一輪要 pilot B green：

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: b
spec:
  hosts: [b.example.com]
  gateways: [<b-gateway>]                 # 名字未定，不要猜
  http:
    - name: track-green                   # 只在要 pilot B 新版的那一輪才有；結束時拿掉
      match:
        - headers: { x-track: { exact: green } }
      route:
        - destination: { host: b.ns.svc.cluster.local, subset: green }
          headers: { response: { set: { x-b-track: green } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # 明寫；不寫會套用 Istio 預設重試（見 §7.5）
    # 不寫 track-blue：沒有對到規則的請求走 default 就是 B 正式色
    - name: default                       # 沒帶 x-track、或帶的值沒有規則接 → B 正式色
      route:
        - destination: { host: b.ns.svc.cluster.local, subset: blue }
          headers: { response: { set: { x-b-track: blue } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # 明寫；不寫會套用 Istio 預設重試（見 §7.5）
```

- **`x-track` 的值在這裡代表「A 想打 B 的哪一色」**，跟 After 的 SCG 同一個語意，所以 B 的規則是「`x-track` 是哪一色就送哪一色」，B 不需要配對表。**但 A 的 ConfigMap 要寫的是 B 的新色，不一定等於 A 自己的顏色**，見 §2.6。
  - 注意：(b′) 前端小改版裡的 `x-track`（header，以及 `withTrack()` 帶的 `?x-track` query）代表「頁面的顏色」，語意不同。如果 B 將來也直接被 (b′) 的瀏覽器呼叫，(b′) 那邊要改用別的 header 名稱。目前選定的是 (b) cookie 版，所以這裡只是提醒。
- B 端要有 `blue`／`green` subset 的 DestinationRule，pod template 也要帶 `version` label，缺了會 503。
- **A 的設定忘了改：不會打到舊版，但會讓 B 跳過 pilot。** B 的 VS 不留指向舊版的規則，所以 A 不管寫哪一色，最壞只會落到 `default`（B 正式色）或 B 的新版。問題是只有兩個顏色：A 正式色留著舊的 `track: green`，等哪一輪 B 的新色又是 green，B 的 VS 一加上 `track-green`，**A 正式色的全部流量**就直接進了還沒驗過的 B 新版。pilot 等於被跳過，而驗收只看 A 新色的 log，看不出來。所以**每一輪 B 開工前都要檢查 A 正式色的 `track`**（§2.4 第 0 步；閒置色在第 3 步會重寫）：它必須寫 B 正式色，不能等於這一輪的 B 新色。

### 2.4 一輪 pilot B 的步驟（B 改版、A 沒動）

**A 是 API，它自己沒有分流。** 使用者進到 A 的哪一色，是由 API 的 VS 跟著頁面（BFF）的顏色決定的（`design-bff-gateway-before-after.md` §1.3：split 和 pin 只在 BFF 的 VS 做）。所以要讓 pilot 使用者經過 A 新色打到 B 新色，要動的是：BFF 跑一輪、API 的 VS 加一條、A 新色的設定指向 B 新色。

範例：BFF、A、B 的正式色都是 blue，新色都是 green。顏色不一致時見 §2.6。

0. **開工檢查：** B 的 VS 只有 `default`；A **正式色**（現在接流量的那一色）ConfigMap 的 `app.downstream.b.track` 是 B 正式色（blue），**不能**等於這一輪的 B 新色（green）。寫著 green 的（前幾輪留下的舊值）先改成 blue、部署、確認 `x-b-track: blue`，再開始。否則第 2 步一加 `track-green`，A 正式色的全部流量就跳過 pilot 進了 B 新版。A 的閒置色寫什麼都可以，第 3 步會重寫。
1. **B：** 部署 B green（新版），確認 Ready。
2. **B：** B 的 VS 加 `track-green`（B 的 repo，單獨一個 commit）。
3. **A：** A green 用跟 A 正式色**相同的 image**，只把 green 的 ConfigMap 改成 `app.downstream.b.track: green`（B 新色），部署、Ready。
4. **API 的 VS（A 的）：** 加 `bff-green-to-api-green`（BFF 新色 → A 新色），單獨一個 commit。
5. **BFF：** 跑一輪「② 只上後端」（BFF green 也用相同的 image），照 3.4 走階段 1 → 2 → 2.9 → 3。
   - pilot 使用者 → BFF green → A green → B green。
   - 其他人 → BFF blue → A `default`（blue）→ B `default`（blue）。
   - 放量看的是 **BFF 的 `split`**：A green、B green 拿到的比例都跟著它。
6. **驗收：** pilot 頁面的 API 回應 `x-api-track: green`；A 的 log 裡，A green 的請求收到的 `x-b-track` 是 green，A blue 的是 blue。
7. **收尾：先 A 後 B，各自一個 commit。** A 的收尾時間點跟著過渡期用的版本走（`design-bff-gateway-before-after.md` §1.1／§1.2）：
   - **(b) cookie 版（已選定）：** 2.9 等滿 28800 秒之後、BFF 進階段 3 **之前**。太晚改的話，階段 3 新載入的頁面沒有 cookie（`primary` 不發），會落到 A `default`（blue）→ B blue，pilot 過的組合被撤下；情境 3 還會變成「新前端 ＋ 舊 A」。
   - **(b′) header 版、After：** BFF 階段 3 之後的觀察期後。
   - B 的收尾在 A 之後，可以等觀察期。
   - A：API 的 VS `default` → A green，拿掉 `bff-green-to-api-green`。從這時起所有 A 的請求都來自 A green，都帶 `track: green` → B green。
   - B：B 的 VS `default` → green，拿掉 `track-green`。
   - 順序反過來的話，B 換 `default` 的那一刻，還在跑的 A blue 會打到 B 新版。
   - 收尾後 A 正式色（green）的 `track: green` 剛好等於 B 正式色。下一輪照第 0 步再檢查一次。

不需要 pilot 的話，B 自己用權重放量就好（B 的 VS `default` 寫兩個 destination 的權重），A、BFF、API 的 VS 都不用動。

### 2.5 替代作法：「下一版」專用的 FQDN（不改程式）

- 多一個 FQDN，例如 `b-next.example.com`。B 的 VS 在 pilot 那一輪把它導到 B 新色，其他時候導到 B 正式色（**不准**導到舊版）。
- A green 的 ConfigMap 只要把 `base-url` 換成 `https://b-next.example.com`，不需要 interceptor。
- 代價：要多申請 DNS、憑證（SAN 或 wildcard）、gateway 的 `hosts`；每支後端都要一個 `-next`。
- **只在「改不了 A 的程式」時用。** 能改程式的話，用 `x-track` 比較一致，跟 After 是同一套。

### 2.6 顏色交錯時：A 的 `track` 寫的是 B 的新色

A 的 `app.downstream.b.track` 是**直接語意**：寫的就是「要打 B 的哪一色」，跟 A 自己是哪一色無關。三者的顏色各自獨立，所以每一輪開工前先填一張表。

範例：

| | 正式色 | 這一輪的新色 |
|---|---|---|
| BFF | blue | green |
| A（API） | green | blue |
| B | blue | green |

| 要改的地方 | 寫什麼 |
|---|---|
| API 的 VS（A 的） | `bff-green-to-api-blue`：比對 BFF 新色，送到 A 新色（`design-bff-gateway-before-after.md` §1.2「顏色交錯時」） |
| A 新色（blue）的 ConfigMap | `app.downstream.b.track: green`（**B 新色**，不是 A 自己的 blue） |
| A 正式色（green）的 ConfigMap | `app.downstream.b.track: blue`（B 正式色）。**必須**是 B 正式色：寫成 green（B 新色）的話，`track-green` 一加上，A 正式色的全部流量就跳過 pilot 進了 B 新版（§2.4 第 0 步） |
| B 的 VS | `track-green` |

- **驗收：** pilot 頁面的 API 回應 `x-api-track: blue`（A 新色）；A blue 的 log 裡 `x-b-track: green`（B 新色）。
- **最常見的錯誤：** 把 A 自己的顏色寫進 `track`（例如 A blue 寫 `track: blue`）。這一輪 B blue 是正式色，A 新版會打到 B 正式版而不是 B 新版，pilot 驗到的是「A 新 ＋ B 舊」，沒有錯誤訊息；只有 `x-b-track` 抓得到。
- **收尾：** 先 A（API 的 VS `default` → blue），再 B（B 的 VS `default` → green）。A 的時間點同 §2.4 第 7 步：(b) 在 2.9 結尾、BFF 進階段 3 之前；(b′)／After 在觀察期後。

### 2.7 三跳的完整路徑：顏色怎麼一路傳下去

| 一跳 | 誰決定顏色 | 靠什麼 |
|---|---|---|
| 瀏覽器 → BFF | BFF 的 VS（3.4） | 第一次載入時 `split` 抽色、種 `epmm-track` cookie；之後由 `pin-*` 留在同一色 |
| 瀏覽器 → A（API） | API 的 VS | 頁面的顏色（(b) cookie；(b′) `x-track` header 或 query）。規則把「BFF 新色」翻譯成「A 新色」，其他都落到 `default` |
| A → B | A 那一色的 ConfigMap | `app.downstream.b.track`，由 interceptor 帶成 `x-track`（直接是 B 的顏色）；B 的 VS 只有 `default` 加最多一條 `track-<B 新色>` |

- **分流只發生在第一跳。** 後面每一跳都是「跟著上一跳的顏色走」，所以 A、B 新色拿到的比例都等於 BFF `split` 的權重。
- **每一跳都不轉送上游的顏色：** A 不把瀏覽器帶來的 `x-track` 轉給 B（§2.2 用 `set` 覆蓋），B 打 C 也一樣（§3 情境 4）。
- **每一跳各有一個驗收 header：** `x-app-track`（BFF）、`x-api-track`（A）、`x-b-track`（B）。

## 3. 可能的情境

| # | 情境 | 建議 |
|---|---|---|
| 1 | A 改版、B 沒動 | 什麼都不用做，A 兩色都落到 B 的 `default` |
| 2 | B 改版、A 沒動，要 pilot B | 見 §2.4：BFF 跑一輪「② 只上後端」、API 的 VS 加一條「BFF 新色 → A 新色」、A 新色的 ConfigMap 寫 `track: <B 新色>`；B 的 VS 加 `track-<B 新色>`。不需要 pilot 的話，B 自己做權重放量 |
| 3 | A、B 一起改版，而且綁在一起（A 新版需要 B 新版） | 同 §2.4，只是 A 新色是新版 image：A 新色的 ConfigMap 寫 `track: <B 新色>`，A 正式色寫 B 正式色 → B `default`，正常流程都成對。收尾照 §2.4 先 A 後 B（A 的時間點依過渡期版本，(b) 在 2.9 結尾）；回滾、或 B 先換 `default` 的那一刻，A 舊版會打到 B 新版（或反過來），所以 B 新版要相容 A 舊版 |
| 4 | 多跳 A → B → C | 每一跳都一樣：B 用自己那一色的 `app.downstream.c.track` 決定打 C 的哪一色，**不轉送** A 傳來的 `x-track` |
| 5 | 非同步（Kafka／MQ） | VS 管不到 queue。兩色的 consumer 讀同一個 queue，訊息格式要向前、向後都相容（expand／contract）。不建議每一色各一個 topic |
| 6 | 排程／批次打 B | 不帶 `x-track` → B `default`（正式色）。排程本身只能跑一份：放在 CronJob，或只讓正式色那一份跑，否則兩色會各跑一次 |
| 7 | 共用資料庫 | 跟路由無關：schema 一律 expand／contract，破壞性的 migration 要等舊版完全下線 |
| 8 | 外部系統也打同一個 FQDN | 不帶 header → `default`。外部可以自己加 `x-track: green` 指定新版，跟已接受的 `?track=green` 同一級的風險。要擋的話，在 B 的 gateway 用 AuthorizationPolicy 規定「帶 `x-track` 的請求，JWT 的 `azp` 必須在允許清單」（測試 client ＋ §2 的內部呼叫者，見 §7.8）。只要求「合法的 JWT」不夠：任何 Keycloak client 都能自己選色 |
| 9 | 重試／timeout | B 的 VS `retryOn` 不含 5xx、寫入不重送：每條規則明寫 `retries`，`retryOn` 只留 `connect-failure,refused-stream`（§7.5；CANARY-COMPLETE.md 3.4 仍含 `reset`，擋不住寫入被重送）。`perTryTimeout` 等於 `timeout`（只重送「還沒進 app」的失敗）。A 的 client timeout 要**大於** B 的 VS timeout，否則 A 先放棄重送，B 那邊其實還在做 |
| 10 | 回滾 | B 新版壞了：拿掉 B VS 的 `track-<新色>`，或把已經換掉的 `default` 改回；A 的 ConfigMap 不用急著改（§2.3）。A 新版壞了：拿掉 API 的 VS 那條「BFF 新色 → A 新色」（或把已經換掉的 `default` 改回 A 舊正式色），再 revert BFF 的 VS（`design-bff-gateway-before-after.md` §1.2「回滾」）。**先動被呼叫的那一方，再動呼叫方** |
| 11 | 權限 | 經過 B 的 gateway 就沒有 mesh 身分，要用 JWT（client credentials ＋ B 的 RequestAuthentication），不能靠 SA principal |
| 12 | A 的 sidecar 出不去 | `outboundTrafficPolicy` 是 `REGISTRY_ONLY` 時，要為 `b.example.com` 加 ServiceEntry |
| 13 | B 也被叢集內直接呼叫（少數） | B 的 VS `gateways` 同時列出 B 的 gateway 和 `mesh`，`x-track` 的規則兩邊都適用。詳見附錄 A |

## 4. 驗收

- B 的每條規則都在回應裡 `set x-b-track: <色>`。A 把它記進 log（或 trace 的 tag），pilot 時就能確認 A green 的請求打到預期那一色的 B。
- B 的 VS 在後端 repo 手寫，dev/k8s 的 validate.sh 看不到它，`x-b-track` 是「規則沒改對」唯一的攔截點。
- A 的 `app.downstream.b.track` 在 A 的 ConfigMap 裡。如果 A 也是用本 repo 這一套 manifest，可以照 `assert_cm_key` 的方式在 validate.sh 加檢查：key 必須存在、值只能是 `blue`／`green`。

## 5. 跟前後端規則的對照

| | 前後端（§1.1／§1.2） | 後端打後端（FQDN） |
|---|---|---|
| 顏色從哪來 | 頁面（BFF）的顏色：cookie 或 `x-track` | A 那一色的 ConfigMap：`app.downstream.b.track` |
| 顏色的意思 | 頁面是哪一色，由 API 的 VS 翻譯成 API 的顏色 | 直接就是「要打 B 的哪一色」 |
| 路由在哪裡發生 | API 的外部 gateway | B 的 gateway（同左） |
| VS 的規則 | 平常只有 `default`；pilot 那一輪加一條指向新版 | 情境一同左；情境二一輪裡有一條指向新版的 `track-green`，鏡像階段另有一條 `mirror-reads`（例外與理由見 §7.2-4） |
| 不准有的規則 | 指向舊版 API | 指向舊版 B |
| 驗收 | `x-api-track` | `x-b-track` |
| 跟 After 的關係 | After 改成由 BFF 帶 `x-track` | 就是 After 的模式 |

## 6. 待決事項

- B 是否也是藍綠（兩份 Deployment ＋ DR subset），還是只有一份？只有一份的話，A 不用帶顏色，B 自己做權重放量。
- B 的 VS 與 gateway 由誰維護？`<b-gateway>` 的名字是什麼？
- A 打 B 的 client 有幾種（`RestTemplate`、`WebClient`、Feign…），interceptor 要掛在哪幾處。
- mesh 的 `outboundTrafficPolicy` 是 `ALLOW_ANY` 還是 `REGISTRY_ONLY`。
- B 目前怎麼認 A（沒有驗證？API key？JWT？）。
- 有沒有非同步的呼叫（情境 5），以及排程放在哪裡（情境 6）。

## 7. 情境二：A 是別人家的 service（不能改 code、沒有藍綠）

圖：`tasks/bluegreen-external-caller.excalidraw`。

### 7.1 前提（使用者確認，2026-12-06）

- A 用 FQDN 打 B，請求裡**沒有顏色**，A 也不會配合帶。
- A 只有一份（沒有 blue／green）。
- **A 目前沒有帶任何身分**（沒有 JWT、沒有 API key）。之後會帶 Keycloak 的 JWT，那時的作法見 7.8。
- **A 的請求幾乎都是讀取，但「讀取」不全是 GET：** 前人寫的查詢 API 有一部分用 POST。
- **外部呼叫者有好幾個，一律不能改 code，也不要求他們改設定。** 整輪發布不需要外部呼叫者配合任何事。
- 我們能動的只有自己這邊：B 的 gateway VS、B 的 Deployment／DestinationRule、B 的監控。
- **用語：** 「正式色」＝VS `default` 現在指向的顏色（第 5 步收尾後就變成新色）。「**舊正式色**」＝這一輪開始時 `default` 指向的顏色，回滾回的是它（同 CANARY-COMPLETE.md 8.1 的用詞）。

### 7.2 核心原則

1. **契約相容是硬性要求。** 外部呼叫者不會配合改版，所以 B 新版必須維持他們用到的 API 契約：只做向後相容的改動；破壞性的改動走新路徑（例如 `/v2`），舊路徑保留到呼叫者自己遷移完成。
2. **「查詢」與「寫入」分開處理，依據是 B 自己列的清單，不是 HTTP method：**
   - **查詢清單**＝**用路徑列出**的白名單，GET 和 POST 都一樣：只列沒有副作用的查詢路徑（使用者決定，2026-12-06）。不寫「所有 GET」這種全收的條目：新版新增的 GET 不會自動被鏡像，也不需要另一條「排除有副作用的 GET」的規則。有副作用的 GET（寫稽核紀錄、累加計數、呼叫外部、發 MQ）不列進來就好。
   - **判斷依據是新色（這一輪要上線的版本）的程式**：鏡像與回放跑的是新色的程式。由 B 的團隊每一輪開始前重新確認；這一輪的 diff 有動到白名單裡任何一條路徑的，要逐條看有沒有新增寫入。
   - **查詢**：用真實流量驗。從 access log 取樣查詢清單裡的請求回放到新色，比對回應結構；再用鏡像（7.3 a）看新色在真實流量下的錯誤率和延遲。回放的資料要去掉個資，**也要去掉 `Authorization` 等憑證**（有 JWT 之後，log 裡的 bearer token 可以被重放）。
   - **寫入**（查詢清單以外的一切）：**不回放、不鏡像**。新色和正式色共用同一個 DB，寫入被鏡像就一定重複寫入（每次都會發生，不是機率）。寫入在 pilot 時只用測試 client 打在測試資料上，真實的寫入流量要等第 4 步的權重放量才進新色。
3. **pilot run 由我們自己的測試 client 來做。** 測試 client 帶 `x-track: <新色>`（§2.3 的規則），打遍所有 API。
   - **使用者接受的風險（2026-12-06）：** B 的 gateway 對外，任何人帶 `x-track: <新色>` 都能打到還沒上線的新色，包括寫入。等級比照 `?track=green`。A 帶上 Keycloak JWT 之後，改成「帶 `x-track` 的請求，JWT 的 `azp` 必須在允許清單裡（測試 client ＋ 自己帶 `x-track` 的內部呼叫者）」（7.8）。
   - 回應的 `x-b-track` 也會讓外部知道現在由哪一色回應、是否正在發布。資訊量小，一併接受；不想外露的話，只在 `track-green` 上設，其他規則拿掉 `set x-b-track`（7.5 的範例為了驗收方便，每條都設了）。
4. **跟「`default` 加上最多一條指向新版的規則」的關係（情境二的例外）。** 情境一（§1–§6）只需要一條；情境二在鏡像階段會同時有 `track-green`（指向新色）和 `mirror-reads` 兩條暫時規則。這樣做仍然守住原本那條原則真正要防的事：
   - `track-green` 指向**新色**，收尾後新色就是正式色，就算漏拿掉也不會把人送回舊版；但規則留著，下一輪的新色會被它搶先接走，所以收尾仍然要拿掉。
   - **`default` 以外，唯一寫死 `subset: <舊正式色>` 的暫時規則是 `mirror-reads`**（route 到舊正式色、鏡像到新色）。收尾後舊正式色就是舊版，它要是留著就會把查詢送回舊版，所以它只在第 3 步存在，結束時**單獨一個 commit 拿掉**，不能拖到收尾。
   - 收尾後 VS 只剩一條 `default → 新色`，收尾 commit 要逐條確認。
5. **每一步一個 commit。** 回滾不是「revert 上一個 commit」，而是**一個 commit 回到這一輪開始前的休息狀態**：照 CANARY-COMPLETE.md 8.1 的作法，把這一輪的每個階段 commit 用 `git revert --no-commit` 一起 revert，再做成一個 commit。結果是 `default` 指回舊正式色 100%，`track-green`、`mirror-reads` 全部不見。
6. **觀察期結束之前，舊正式色的 Deployment 都要保留**，回滾才有地方回。
7. **溝通是唯一的緩衝。** 事先跟每個外部呼叫者約好：發布時間窗、變更通知、出事時的聯絡窗口。

### 7.3 讓外部流量進來的方式（依序：先鏡像，再權重）

| 方式 | 怎麼做 | 呼叫者要做什麼 | 限制 |
|---|---|---|---|
| **a. 鏡像查詢** | 一條暫時規則：查詢清單（GET 與 POST 都用路徑白名單）裡的請求照常回正式色，同時複製一份到新色（`mirror` ＋ `mirrorPercentage`）。比例由小到大：1% → 10% → 100%，每一檔一個 commit | 什麼都不用 | 只鏡像查詢清單（7.2-2）。鏡像的回應會被丟掉，所以只看得到錯誤率與延遲，回應結構要靠 7.2 的回放比對。鏡像 100% 時新色要承受全部查詢量，先把新色的 replicas／HPA 調到跟正式色一樣 |
| **b. 權重放量（`default` 本身帶權重）** | `default` 改成兩個 destination：正式色 99／新色 1 → 90／10 → 50／50；收尾時改成單一 destination（新色） | 什麼都不用 | **套用到所有呼叫者、所有請求（包括寫入）**：沒有身分就沒辦法只挑某一個呼叫者。同一個呼叫者的每個請求都可能打到不同版本，沒有黏著（呼叫者不帶 cookie），所以 B 新舊版的行為必須一致、無狀態 |

- **為什麼不用「pilot 專用 FQDN」（`b-next.example.com`）：** 使用者決定（2026-12-06）不採用。它要外部呼叫者改設定、每一輪要申請與撤掉 DNS／憑證、還要協調對方改回，不實際。情境一（§2.5）是自家的 A，仍可以用。
- 權重直接寫在 `default` 上，不另外加一條權重規則：這樣收尾時只要把 `default` 改成新色 100%，不會留下一條寫死 `subset: <正式色>` 的權重規則。
- `mirror-reads` **不能和帶權重的 `default` 同時存在**：它會先接走所有查詢（留在正式色），權重就只剩寫入在分，跟「查詢先、寫入後」正好相反。所以第 3 步結束時先單獨拿掉 `mirror-reads`，第 4 步才開始調權重。
- **查詢白名單列不出來時的退路**（不當預設）：B 新版收到 Host 帶 `-shadow` 的請求時拒絕寫入（7.4：鏡像的請求 Host 會被加上 `-shadow`）。**只能看原始的 `Host`／`:authority` header**，不能用 Spring 解析過的 server name：如果 B 跟本 repo 一樣設 `forward-headers-strategy: framework`，那個值會取自外部可以自己帶的 `X-Forwarded-Host`，鏡像的寫入就可能通過檢查。測試時要包含「呼叫者自己帶 `X-Forwarded-Host`」的情況。這要改 B 的程式，而且要先測過；在那之前，列不進白名單的 POST 一律不鏡像。

### 7.4 Istio 的依據

- **鏡像的回應會被丟掉。** Istio 的 mirroring 任務頁："Also, it is important to note that these requests are mirrored as “fire and forget”, which means that the responses are discarded."
- **鏡像的請求 Host 會變。** 同一頁："When traffic gets mirrored, the requests are sent to the mirrored service with their Host/Authority headers appended with `-shadow`." 新色如果用 Host 組網址或依 Host 判斷，鏡像時的行為會跟正式流量不同。
- **鏡像會原樣帶著請求的 header 與 body**（包括 `Authorization` 和任何個資；這句是推論）。所以新色的 log 設定（等級、遮罩、保存期限）必須跟正式色一致，不能因為「只是鏡像」就開 debug log。
- 範例用的是 `mirror`（單一目的地）。Istio 較新的版本另有 `mirrors`（可列多個）；實際用哪一個，要看叢集的 Istio 版本（待決）。

### 7.5 B 的 gateway VS 範例

範例：舊正式色 blue、新色 green。**這是把所有規則列在一起的示意，三條不會同時存在**：依 7.6 的步驟，每一步只會出現其中一部分（`mirror-reads` 只在第 3 步，帶權重的 `default` 只在第 4 步）。

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: b
spec:
  hosts: [b.example.com]
  gateways: [<b-gateway>]                 # 名字未定，不要猜
  http:
    - name: track-green                   # 測試 client（7.2-3）；第 2 步加，收尾拿掉
      match:
        - headers: { x-track: { exact: green } }
      route:
        - destination: { host: b.ns.svc.cluster.local, subset: green }
          headers: { response: { set: { x-b-track: green } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
    - name: mirror-reads                  # 7.3 a；只在第 3 步；不可與帶權重的 default 同時存在
      match:                              # 多個條目＝OR；只列查詢清單（7.2-2），GET 和 POST 都用路徑
        - method: { exact: GET }          # 查詢用 GET 白名單：一條路徑一個條目
          uri: { exact: /api/orders }
        - method: { exact: GET }
          uri: { exact: /api/products }
        - method: { exact: POST }         # 查詢用 POST 白名單
          uri: { exact: /api/orders/search }
        - method: { exact: POST }
          uri: { exact: /api/reports/query }
      route:
        - destination: { host: b.ns.svc.cluster.local, subset: blue }
          headers: { response: { set: { x-b-track: blue } } }
      mirror: { host: b.ns.svc.cluster.local, subset: green }
      mirrorPercentage: { value: 1.0 }    # 1 → 10 → 100，每一檔一個 commit
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
    - name: default                       # 7.3 b：權重放量時帶兩個 destination
      route:
        - destination: { host: b.ns.svc.cluster.local, subset: blue }
          weight: 99
          headers: { response: { set: { x-b-track: blue } } }
        - destination: { host: b.ns.svc.cluster.local, subset: green }
          weight: 1
          headers: { response: { set: { x-b-track: green } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
```

- 白名單的路徑（`/api/orders`、`/api/orders/search` 等）只是範例；實際清單由 B 的團隊提供。路徑有變數時改用 `prefix` 或 `regex`，但要確認沒有連帶比對到會寫入的路徑。
- **只列白名單，不寫排除規則：** 有副作用的 GET 不列進 `match` 就不會被鏡像，所以 VS 裡不需要第二條 route 到舊正式色的規則，也不需要在新色關掉任何副作用（關掉了要記得在第 4 步前開回來，否則新色會在少寫稽核、計數、MQ 的狀態下變成正式色）。
- **每條規則都要明寫 `retries`。** 不寫就會套用 Istio 的預設重試，寫入也會被重送。`retryOn` 只留 `connect-failure,refused-stream`（請求還沒送進 app 就失敗的情況），跟 `design-bff-gateway-before-after.md` §2.5 的修正相同；CANARY-COMPLETE.md 3.4 目前仍含 `reset`，那一條擋不住寫入被重送。`perTryTimeout` 要等於 `timeout`（§2.5 的修正：`retryOn` 不含逾時，`perTryTimeout` 比較短的話，請求會在 `perTryTimeout` 就被切斷，而不是 `timeout`）；`attempts` 與 `timeout` 的數字只是範例值。
- 外部呼叫者自己的 client timeout 要大於 B 的 VS `timeout`，否則他們先放棄重試，B 還在做。這一點我們無法控制，只能在對外文件寫明 B 的 timeout。

### 7.6 一輪的步驟（每一步一個 commit）

| 步驟 | B 的 VS | 驗什麼 | 繼續的條件 |
|---|---|---|---|
| 0 準備 | 只有 `default → 正式色 100%` | 監控已就緒（見 7.7）；**查詢清單已依新色的程式確認**（GET、POST 的路徑白名單） | — |
| 1 部署 | 不動；新色 Deployment Ready | — | 新色 pod Ready |
| 2 pilot run | 加 `track-green` | 測試 client 打遍所有 API（寫入打測試資料）；查詢回放比對回應結構 | 全部通過 |
| 3 鏡像查詢 | 加 `mirror-reads`，`mirrorPercentage` 1 → 10 → 100（每一檔一個 commit）；階段結束時**單獨一個 commit 拿掉** | 新色的錯誤率、延遲。比較對象是**正式色的同類請求**（查詢清單），不是正式色的全部流量（見 7.7） | 每一檔都不比正式色的同類請求差（門檻見 7.7） |
| 4 權重放量 | `default` 改成 正式色 99／新色 1 → 90／10 → 50／50（每一檔一個 commit） | 每一檔都比較新色與正式色；這是**真實寫入第一次進新色**，特別看寫入的錯誤率；**B 的 log 確認請求真的由新色處理**（`x-b-track` 是 gateway 依選到的 destination 設的，不是 pod 自己設的，證明不了是哪個 pod 處理）。比較時要排除測試 client 的流量（`track-green` 這時還在），否則測試寫入會混進新色的指標 | 每一檔都不比正式色差 |
| 5 收尾 | `default → 新色 100%`，拿掉 `default` 以外的**所有**規則 | 確認 VS 只剩一條 `default` | — |
| 6 觀察期 | 不動；舊正式色 Deployment 保留 | 新色（現在的正式色）單獨承擔全部流量 | 觀察期結束後，舊正式色才變成閒置色 |
| 回滾（任何一步） | **一個 commit**（7.2-5，CANARY-COMPLETE.md 8.1 的作法）：`default → 舊正式色 100%`，`track-green`、`mirror-reads` 全部拿掉（`mirror-reads` 雖然 route 指向舊正式色，鏡像仍在打新色，也要拿掉） | 新色的流量歸零 | 第 4 步以後，呼叫者會看到出事那段時間的錯誤。**回滾不會撤銷新色已經寫進共用 DB 的資料**：schema 要照 §3 第 7 列 expand／contract，新色寫的資料舊版也要讀得懂 |

### 7.7 監控（沒有呼叫者身分時，只能按「版本」分）

- **來源**：Istio 的標準指標 `istio_requests_total`、`istio_request_duration_milliseconds`，以 `destination_version`（＝ pod 的 `version` label）區分新色和正式色。
- **比較方式**：同一段時間裡，新色和正式色並排比較 5xx 比例和 p95 延遲。第 3 步新色只收查詢清單，正式色那一側也要只看同樣的請求才能比。Istio 標準指標預設**沒有** HTTP method 與路徑這兩個維度，要從 access log 算，或在 Istio 的 Telemetry 設定加維度（未查證，待決）。
- **門檻、每一步至少觀察多久**：待決（7.9）。沒有門檻，「沒有變差」就沒有意義。
- **B 自己記 log**：每個請求記下自己的顏色（B 知道自己是哪一色）。這不靠外部呼叫者配合，是確認「流量真的進了新色」的依據。

### 7.8 之後：外部呼叫者帶上 Keycloak JWT

到那時可以**依呼叫者整批切換**，比權重更好判斷（「A 從幾點起在新色」）：

```yaml
    - name: caller-a-green                # 依 JWT claim 整批切；收尾拿掉
      match:
        - headers:
            "@request.auth.claims.azp": { exact: <A 的 client id> }
      route:
        - destination: { host: b.ns.svc.cluster.local, subset: green }
          headers: { response: { set: { x-b-track: green } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }
```

- Istio 的 JWT claim based routing 任務頁："Note: this feature only supports Istio ingress gateway and requires the use of both request authentication and virtual service to properly validate and route based on JWT claims." 同一頁也寫："This feature is targeted at developers / expert users and is considered Alpha."
- 範例比對的是保留的 header 名稱，任務頁寫："The virtual service uses the reserved header `"@request.auth.claims.groups"` to match with the JWT claim `groups`." 用哪一個 claim（`azp`、`client_id`…）要看 Keycloak 發的 token。
- 任務頁也寫："Note: the request authentication will only check the JWT if it exists in the request." 所以（推論）沒帶 JWT 的請求會略過 claim 規則、落到 `default`；要強制帶 JWT，另外加 AuthorizationPolicy。
- RequestAuthentication 要把 `issuer`／`jwksUri` 釘在我們的 Keycloak。它是套在 gateway 的 workload 上，**同一個 gateway 底下的所有 host 都會受影響**（帶了無效 JWT 的請求會被拒）；gateway 是共用的話要先確認。
- 有 JWT 之後，`track-green` 改成要求帶我們測試 client 的 JWT（AuthorizationPolicy），收回 7.2-3 的風險接受。
- 這條 AuthorizationPolicy 跟 RequestAuthentication 一樣套在 gateway 的 workload 上，**要寫成 `action: DENY`**：條件是「host 是 B、帶了 `x-track`、但 JWT 的 `azp` 不在允許清單」。允許清單＝測試 client **加上 §2 那些自己帶 `x-track` 的內部呼叫者**（每個內部 A 各自的 client id）：§2.2 的 interceptor 每一次呼叫都 `set` `x-track`，清單只寫測試 client 的話，打同一個 B 的內部呼叫會全部 403。新增內部呼叫者時要先加進清單。**上線前提：** 清單上每一個內部 A 都已經帶上自己的 Keycloak JWT（client credentials）；還沒帶的呼叫者沒有 `azp`，DENY 一套上就全部 403。寫成 ALLOW 的話，同一個 gateway workload 上沒對到任何 ALLOW 規則的請求都會被拒，不管是哪個 host，用 `to.operation.hosts` 限定也擋不住；DENY 加上 `to.operation.hosts` 才只影響 B。
- **確認呼叫者真的切過去**：B 的 log 同時記下呼叫者的 client id 和自己的顏色。不能只靠 VS 寫了規則就算數：claim 名稱寫錯的話，規則永遠對不到，呼叫者會一直留在正式色，而觀察期的「沒有變差」也一定會通過。
- 不建議改用 API key 比對：key 會以明碼寫進 VS，也就是進了 git。

### 7.9 待決事項

- 每一步的監控門檻（5xx 比例、p95 延遲容許多少差距）與至少觀察多久。
- 叢集的 Istio 版本（`mirror` 還是 `mirrors`）。
- **查詢清單由誰維護**：查詢用 POST 的白名單、有副作用的 GET；每一輪開始前由 B 的團隊確認。
- 怎麼按 HTTP method／路徑分開看正式色的指標（access log 或 Telemetry 加維度）。
- B 的 gateway 名稱。
- 有哪些外部呼叫者、聯絡窗口。
- B 的 access log 有沒有記自己的顏色。

### 7.10 Review 紀錄（agent-team-review）

- **第一輪：** Correctness、Adversary、Security、Repo rules 四位，0/4 APPROVE，12 項 Important。
- **使用者的回答（2026-12-06，第一輪後）：** 呼叫者目前沒有身分（之後會有 Keycloak JWT）、幾乎都是讀取、接受 `x-track` 的風險、有的呼叫者能改設定（「能改設定」這條在第三次修改後已不再用到：整輪不需要呼叫者配合）。
- 依此改寫：
  - 回滾改成一個 commit 回到休息狀態。
  - 收尾拿掉 `default` 以外的所有規則；權重放在 `default` 上；`mirror-reads` 在鏡像階段結束時單獨拿掉。
  - 每條規則明寫 `retries`。
  - 寫入不回放、不鏡像；鏡像只看錯誤率與延遲。
  - 鏡像的 GET 要先確認沒有副作用；新色的 log 設定比照正式色。
  - 監控改用 `destination_version`，B 自己記顏色。
  - `x-track` 的風險寫成使用者接受的風險。
  - API key 比對改列為不建議。
  - 官方引文改成完整句子；每一步一個 commit。
- **第二輪：** 1/4 APPROVE（Correctness），6 項 Important。依使用者決定與 review 修正：回放的副作用與憑證、7.2-4 的例外與理由、「舊正式色」與 8.1 的回滾作法、附錄 A 的 `retries`、第 3 步的比較對象、以 B 的 log 確認、推論標成推論。
- **第三次修改（使用者決定，2026-12-06，沒有再跑 review）：**
  - 拿掉 pilot 專用 FQDN（`b-next.example.com`），整輪不需要外部呼叫者配合。
  - 查詢 API 有的用 POST，所以鏡像範圍改成「沒有副作用的 GET ＋ 查詢用 POST 白名單」；會寫入的 POST 仍然不鏡像。
  - 順序：pilot run（測試 client）→ 鏡像 1 → 10 → 100% → 權重 99/1 → 90/10 → 50/50 → 收尾。
- **第三輪（使用者要求加跑）：** 1/4 APPROVE（Repo rules），7 項 Important。使用者決定（2026-12-06）：GET 也用路徑白名單。依此修正：
  - 鏡像的 `match` 改成 GET、POST 都用路徑白名單，拿掉「排除有副作用的 GET」規則與「新色關掉副作用」的作法；判斷依據是新色的程式，每一輪重新確認。
  - `perTryTimeout` 改成等於 `timeout`（§2.3、§7、附錄 A 全部）。
  - `-shadow` 退路只看原始 `Host`／`:authority`；7.8 的 AuthorizationPolicy 寫成 DENY。
  - Nit：`x-b-track` 的說明、7.2-4 的用詞、鏡像容量、第 4 步排除測試流量、回滾不撤銷 DB 資料、第 19 行的改述標示。
- **這一版沒有再經過 review。**

## 附錄 A：直接打叢集內 host（少數情況）

A 打 `b.ns.svc.cluster.local` 時，路由發生在 **A 的 sidecar**，有兩點不同：

- B 的 VS 要讓 sidecar 套用：`gateways` 要包含保留字 `mesh`，或者不寫 `gateways`（預設就是 `mesh`）。只綁外部 gateway 的 VS 對叢集內呼叫完全沒作用（`canary.sh verify` 不能證明路由有效，就是這個原因）。
- 多了一個不改程式的選項：`HTTPMatchRequest.sourceLabels`。官方說明的開頭是："One or more labels that constrain the applicability of a rule to source (client) workloads"；同一段接著寫：如果 VS 有寫頂層的 `gateways`，裡面必須包含 `mesh`，這個欄位才會生效（後半為改述，原文見參考來源）。

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: b-mesh
spec:
  hosts: [b.ns.svc.cluster.local]
  gateways: [mesh]                        # 一定要有 mesh，sourceLabels 才會生效
  http:
    - name: from-a-green                  # 只在要 pilot B 新版的那一輪才有
      match:
        - sourceLabels: { app: a, version: green }   # app 與 version 都要比對：兩色共用 app label
      route:
        - destination: { host: b.ns.svc.cluster.local, subset: green }
          headers: { response: { set: { x-b-track: green } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # 明寫；不寫會套用 Istio 預設重試（見 §7.5）
    - name: default
      route:
        - destination: { host: b.ns.svc.cluster.local, subset: blue }
          headers: { response: { set: { x-b-track: blue } } }
      timeout: 10s
      retries: { attempts: 2, perTryTimeout: 10s, retryOn: "connect-failure,refused-stream" }   # 明寫；不寫會套用 Istio 預設重試（見 §7.5）
```

- 限制：只看得到上一跳（B 再打 C 時，C 看到的是 B 的 label），多跳時改用 §2 的 `x-track`。
- 叢集內呼叫有 mTLS，B 的 AuthorizationPolicy 可以用 A 的 SA principal 認 A；A 的兩色要用**同一個** SA，政策才會同時涵蓋兩色（跟本 repo 的 `base/06-authorizationpolicy.yaml` 同一個道理）。
- B 同時被 FQDN 和叢集內呼叫時，用一份 VS、`gateways` 同時列出 B 的 gateway 和 `mesh`，用 §2 的 `x-track` 規則即可，兩邊都適用。

## 參考來源

- Istio 流量鏡像（mirroring）任務頁：https://istio.io/latest/docs/tasks/traffic-management/mirroring/
- Istio JWT claim based routing 任務頁：https://istio.io/latest/docs/tasks/security/authentication/jwt-route/
- Istio `VirtualService` 參考文件（`HTTPMatchRequest.sourceLabels`、`gateways`）：https://istio.io/latest/docs/reference/config/networking/virtual-service/
- 欄位說明的原始定義（`source_labels`、`gateways` 的註解）：https://github.com/istio/api/blob/master/networking/v1alpha3/virtual_service.proto
