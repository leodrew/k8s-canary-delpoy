# 設計：axios 直接打 API（B，現況）與改 BFF 程式（A）

> **過渡期文件（2026-12-05）：** 目標架構是 Spring Boot BFF Gateway（瀏覽器不再直打 API），見 `tasks/design-bff-gateway-before-after.md`。
> 本文的 B（axios 直打）與 §1.0 cookie 版只在 After 上線前適用，After 上線後整套拆掉。
> **已過時（2026-12-06）：** 過渡期已選定 (b) cookie 版，見 `design-bff-gateway-before-after.md` §1.1；(b) 與 (b′) 的對照見 §1.3。
> 本文的「推薦 (a) 不做」、§1.0「首選」、API VS 同時有 `cookie-green` 與 `cookie-blue`、休息時保留 `to-green`、「同一個分頁整個生命週期都打同一色的 API」都已不適用：
> API 的 VS 平常只有 `default`，有新後端的那一輪才加一條「BFF 新色 → API 新色」，任何規則都不准指向舊版 API。

**狀態：** 設計，尚未落地。

這份設計經過一輪 agent-team-review（Correctness、Adversary、Security、Repo rules）。第一版四票全是 REJECT，修正已併入本文，紀錄見 §4。

- 圖：`tasks/bluegreen-bff-code-and-direct-api.excalidraw`
- 前一份設計：`tasks/design-paired-colour-release.md`（成對換色）
- 事實依據：`canary-manual/CANARY-COMPLETE.md` 3.4、附錄 A.1／A.3

## 0. 先釐清：B 才是現況

- BFF 的 `/rs/**` 目前一個 controller 都沒有（附錄 A.3）。瀏覽器的 API 呼叫全部是 React 的 axios 直接打出去。
- 這種跨 origin 的 XHR 不會帶 `epmm-track`。那顆 cookie 是 `Path=/gui_epmmFormQuery` 加 `SameSite=Lax`。
- 所以今天的 pilot 驗到的是「新前端 ＋ 正式 API」，也就是 A.3 後果 #1。

A（改 BFF 程式）有一個前提：先把外部呼叫收回 BFF，也就是 PRD 階段 4 的 proxy。

**範圍：** BFF 與前端的程式在 `dev/spring_oauth2_backend`，API 的 manifest 在後端 repo。dev/k8s 只放 BFF 的 VS、validate 和文件，這裡寫的程式碼都只是規格。

## 1. B：axios 直接打 API

### 1.0 前端不改程式的版本（cookie）：首選

> **本節是第一版（review 判 BLOCK）。修正版見 `tasks/design-bff-gateway-before-after.md` §1.1，圖 `tasks/bff-gateway-interim-cookie.excalidraw`；本節的圖 `bluegreen-direct-api-cookie.excalidraw` 已過時。**

圖：`tasks/bluegreen-direct-api-cookie.excalidraw`

**現況（使用者確認，2026-12-05）**
- axios 打 API 時**沒有**帶 Bearer JWT。
- 前端載入時呼叫的 user info 走 **BFF（同 origin）**。
- API 和 BFF 在**同一個主網域底下的不同子網域**（same-site）。

**結論**
- 前端不改的話，axios 只會帶瀏覽器自動附上的東西，所以能用的只有 cookie。
- 做法是把 3.4 本來就會發的 `epmm-track` 改成 `Domain=.example.com; Path=/`。這樣瀏覽器打 `api.example.com` 時也會自動帶上，API 的 VS 再依照配對表選色。
- 不需要第二顆 cookie，也不需要 `x-api-track`。第二顆 cookie 本來就做不到：`headers.response.add` 是 `map<string,string>`，同一個 destination 只能 add 一次 `Set-Cookie`；放到 route 層的話，split 的兩個 destination 會拿到同一個值。

**前提：axios 必須帶 credentials**
- 跨 origin 的 XHR 預設不送 cookie。就算 same-site、就算是 `SameSite=Lax`，也一樣不送。
- 確認方法：DevTools 的 Network 分頁，看打 `api.example.com` 的請求，Request Headers 裡有沒有 `Cookie`。
- 結果分三種：
  - **有** → 前端完全不用改。
  - **沒有，但前端可以改一行** → 加 `axios.defaults.withCredentials = true`。API 的 CORS 要加 `Allow-Credentials: true`，`Allow-Origin` 要寫明確的 origin。
  - **完全不能改** → API 的請求裡沒有任何使用者資訊，只能逐請求依權重 split。這樣沒有 pilot、沒有黏著，API 必須同時相容兩版前端。

**BFF 的 VS（dev/k8s；跟 3.4 範本只差 cookie 屬性）**
```yaml
- name: to-green
  match: [{ uri: { prefix: /gui_epmmFormQuery }, queryParams: { track: { exact: green } } }]
  route:
    - destination:
        host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
        subset: green
        port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: green }
          add:
            # 3.4 原本是 Path=/gui_epmmFormQuery：打 api.example.com/... 時路徑不符，瀏覽器不送
            Set-Cookie: "epmm-track=green; Domain=.example.com; Path=/; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
# split 的每個 destination 都同樣改 cookie 屬性；primary、pin-blue、pin-green 不變（照 3.4 不發 cookie）
```

**API 的 VS（後端 repo；`api.example.com`；跟 BFF 共用 gateway）**
```yaml
hosts: [api.example.com]
gateways: [<bff-gateway>]          # 名字還沒定，不要猜
http:
  # 配對表：BFF 色 → API 色。這是 ②③ 的寫法；① 只改前端時，cookie-green 改指 blue（或刪掉）
  - name: cookie-green
    match: [{ headers: { cookie: { regex: "^(.*;\\s*)?epmm-track=green(\\s*;.*)?$" } } }]
    route: [{ destination: { host: api.ns.svc.cluster.local, subset: green } }]
    timeout: 10s
  - name: cookie-blue
    match: [{ headers: { cookie: { regex: "^(.*;\\s*)?epmm-track=blue(\\s*;.*)?$" } } }]
    route: [{ destination: { host: api.ns.svc.cluster.local, subset: blue } }]
    timeout: 10s
  - name: default                  # 沒有 cookie（包括 preflight）→ 正式色
    route: [{ destination: { host: api.ns.svc.cluster.local, subset: blue } }]
    timeout: 10s
```

**流程**
1. 使用者帶 `?track=green` 開 index.html，或在階段 2 被 split 分到 green。BFF 的 VS 這時發出 cookie（Domain 是 `.example.com`）。
2. 前端打 user info（同 origin）時帶著這顆 cookie，被 pin-green 導到 BFF green。user info 本身不用改。
3. axios 打 `api.example.com` 時，瀏覽器自動帶上 `Cookie: epmm-track=green`，被 cookie-green 導到 API green。

**上線順序與回滾**
- 上線：API green 和它的 `cookie-green` 規則要先上，BFF 的 VS 才能進階段 1。順序反過來的話，pilot 會打到空的 subset，拿到 503。
- 回滾：先把 API VS 的 `cookie-green` 改指正式色，手上已經有 cookie 的使用者會立刻回到舊 API。然後再 revert BFF 的 VS 回休息狀態。

**坑**
- **Domain=.example.com 的影響範圍**：所有子網域都會收到這顆 cookie。任何子網域也都能寫它，等於可以讓人進入 pilot，這跟已經接受的 `?track=green` 是同一級風險。
- **pin 不會重發 cookie**：8h 的殘餘風險 #2 照舊存在。
- **CORS**：preflight 不帶 cookie，會落到 default，所以兩色 API 的 CORS 設定必須一致。

**之後落地（dev/k8s）**
- 3.4 的 cookie 屬性
- [17] 對 cookie 屬性的斷言
- 第 5 章用 curl 驗 cookie 的步驟
- [19] 的流程圖

下面 1.1 到 1.5 的 ping 加 interceptor 版本，降為替代做法：只在前端可以改、而且不想用 credentials 時才用。

### 1.1 機制（替代：前端加 ping 探測 ＋ axios interceptor）

1. **BFF 的 VS 在每條規則上加一個 header。**
   - 範圍：primary、to-、pin-，以及 split 的每個 destination。
   - 除了原本的 `x-app-track`，再加 `response.set x-api-track: <配對的 API 色>`。
   - 配對方式：① 只改前端時，兩色都配正式 API 色；②③ 時，BFF green 配 API green。
   - BFF 程式不用改。
2. **前端在頁面載入時探測一次。**
   - 呼叫 `fetch('<prefix>/rs/gui/ping', {cache: 'no-store'})`。
   - 這條路徑是 permitAll，不會被 302 導去 Keycloak。目前它回 404，但 404 一樣會帶 VS 設的 header。
   - 同 origin，所以可以直接讀 `x-api-track`。
3. **axios interceptor 在每個請求帶 `x-track: <值>`。**
   - 讀不到值就不帶。
   - 讀不到時，畫面角落要顯示 `API: unknown`，讓 pilot 知道自己沒在驗新版 API。
4. **API 的 VS 只看 header 選色。**
   - 規則：`to-green`、`to-blue`，其餘走 `default` → 正式色。
   - API 無狀態，配對由前端決定，所以**不需要 pin，也不需要 split**。放量跟著 BFF 的 split 走。
   - 同一個分頁整個生命週期都打同一色的 API，這正是版本配對要的效果。

### 1.2 上線順序（跨 repo）

1. API repo：API green 和 API VS 的 `to-green` 先上線。
2. dev/k8s：BFF VS 進階段 1（BFF green 帶 `x-api-track: green`）。
3. 階段 2 → 2.9 → 3。
4. API repo：API 的 default → green。API blue 留到下一輪，因為舊分頁還帶 `x-track: blue`。

### 1.3 回滾

步驟一定要先 API、後 BFF：
1. 先把 API VS 的 `to-green` 改指正式色。已經開著的分頁會立刻回到舊 API。
2. 再 revert BFF VS 回休息狀態。

為什麼不能反過來：已開的分頁在載入時就讀好了值，只 revert BFF 的 VS 影響不到它們。另外，API 的休息狀態要保留 `to-green`（指向正式色），帶著舊 header 的請求才不會落空。

### 1.4 坑

- **CORS：** 兩色 API 的 `Access-Control-Allow-Headers` 都要包含 `x-track`，而且兩色設定一致，因為 preflight 會落到 default。只能加 header，不能放寬 origin，也不能開 `*` 加 credentials。
- **配對看的是「回 ping 的那一色」，不是分頁實際在跑的 bundle。**
  - 沒有 cookie 的使用者，同時發出的請求可能分到兩色（3.4 殘餘風險 #1）。
  - `main.dart.js` 被快取也會不一致，要用 `no-cache` 加檔名帶 hash 解決。
- **spoof：** 任何人都能用 devtools 帶 `x-track: green`。這跟已接受的 `?track=green` 是同一級風險。
  - 前提是 API green 和 blue 有同樣的 JWT 驗證，這要寫進 SOP 的簽核項。
- **`x-app-track`、`x-api-track` 從除錯用變成正式依賴。**

### 1.5 落地時要改的東西（dev/k8s）

- `30-virtualservice.yaml` 與 3.4 的四個階段範本都加上 `x-api-track`。
- validate [17]：目前要求 `set` 只能有 `x-app-track`（`validate.sh` 的 `wantSet`），要改寫成也允許 `x-api-track`，並檢查值屬於 blue／green，而且掛在每個 destination 上。
- 3.4 的「header 各由誰負責」表、階段 3 的對調表、第 5 章的 `hdr` 驗收、[18]、附錄 A.3 後果 #1。

## 2. A：改 BFF 程式（前提：`/rs/**` proxy 已存在）

### 2.1 能多做到什麼

後端有自己的 pilot 入口（`?orders-track=green`）和自己的 split，跟 BFF 的發布脫鉤。一支 BFF 打多個後端時，每個後端可以各自放量。

### 2.2 機制

1. **`OncePerRequestFilter`：**
   - 只接受 `?orders-track=blue|green|clear`。
   - 寫入 cookie：`orders-track=<值>; Path=/gui_epmmFormQuery; HttpOnly; Secure; SameSite=Lax; Max-Age=28800`。
   - 用 cookie 不用 session：BFF 換色時 session 會重建，cookie 不會。
2. **proxy controller：** 在 servlet 執行緒讀 cookie，用 `.attributes(a -> a.put("ordersTrack", v))` 交給 WebClient。
3. **`ExchangeFilterFunction`：** 有值才帶 `x-track`，不轉送瀏覽器自己帶來的 `x-track`。
4. **回寫 cookie：**
   - 後端 VS **只在 split 的 destination 上**設 `x-app-track`。
   - controller 拿到結果後，三個條件都成立才在同一個 servlet response 加 `Set-Cookie`：使用者原本沒有 cookie、回應有帶這個 header、值是 blue 或 green。
   - 時機是寫 body 之前，這時 response 還沒 commit。
   - 這樣休息和階段 1 不會把所有人釘在 blue 8 小時，對應 3.4「primary 不發 cookie」。

```java
// controller（servlet 執行緒）
String t = readCookie(req, "orders-track");                 // 只認 blue|green
ResponseEntity<String> r = ordersClient.get().uri(path)
    .attributes(a -> { if (t != null) a.put("ordersTrack", t); })
    .retrieve().toEntity(String.class).block();
String got = r.getHeaders().getFirst("x-app-track");
if (t == null && ("blue".equals(got) || "green".equals(got)))
    res.addHeader("Set-Cookie", "orders-track=" + got
        + "; Path=/gui_epmmFormQuery; HttpOnly; Secure; SameSite=Lax; Max-Age=28800");

// ExchangeFilterFunction
(req, next) -> req.attribute("ordersTrack")
    .map(v -> next.exchange(ClientRequest.from(req).header("x-track", (String) v).build()))
    .orElseGet(() -> next.exchange(req))
```

### 2.3 orders 的 VS（後端 repo，單一 host `orders.internal`）

| 階段 | 規則（依序） |
|---|---|
| 休息 | `to-green`、`to-blue` → 正式色；`default` → 正式色 |
| 1 | `to-green` → green、`to-blue` → blue、`default` → blue |
| 2 | `to-green`、`to-blue`，最後一條是 `split` 90/10（每個 destination 都 set `x-app-track`），之後不再加 default |
| 2.9 | split 0/100；`to-blue` 保留到 cookie 到期 |
| 3 | `default` → green；`to-blue` 保留到舊色退場 |
| 回滾 | revert 回休息狀態：to- 兩條都指正式色，持有 green cookie 的人也回到舊版 |

休息狀態的 `to-green` 指的是正式色，跟 3.4 的規則名稱語意相反。要在 VS 裡寫清楚，或改名成 `hdr-green`。

### 2.4 風險與限制

- **並行請求：** 同一頁並行發出的第一批請求可能各抽一色，瀏覽器會留下最後一顆 cookie。這跟 3.4 殘餘風險 #1 同級，接受。
- **spoof：** 不做 header 層級的 DENY。
  - 原因：gateway 一般的 TLS listener 上，BFF 沒有 mTLS principal，用 `notPrincipals` 擋會連 BFF 自己都擋掉；這條規則也會擋掉 B 的瀏覽器請求。
  - 前提：orders green 和 blue 有同樣的 JWT 驗證。
  - 如果真的要擋：開一個 `ISTIO_MUTUAL` 的內部 listener，AP 用 `to.hosts` 限定範圍。
- **Max-Age 要手動對齊。** 它寫在 BFF 程式裡，[13] 管不到，改 `server.servlet.session.timeout` 時要一起改。
- **跟成對換色擇一。** A 用單一 host 加 header，不需要每色一個 host。
- **③ 前後端一起改：**
  - pilot 用 `?track=green&orders-track=green`。
  - 放量時兩邊各自 split，所以新 BFF 可能配到舊後端。後端要對 BFF 做到 N-1 相容，否則就先放後端、再放前端。

## 3. 怎麼選

| 現況 | 建議 |
|---|---|
| API 是 axios 直接打（今天） | B；或者先做 proxy，把呼叫收回 BFF |
| 已收回 BFF，只有一個後端，常常前後端一起改 | 成對換色（不用改程式） |
| 已收回 BFF，後端要獨立發布，或打多個後端 | A |

## 4. Review 修正紀錄（第一版 → 本版）

- A 原本沒有掛載點，現在明確寫出前提是 proxy 已存在。
- 原本 BFF 在任何階段都會回寫 cookie，休息狀態會把所有人釘在 blue。改成只有 split 的回應才會觸發回寫。
- 原本的 gateway DENY 會擋到 BFF 自己，也會擋到 B 的請求，已拿掉。
- 原本寫「第一個回來的值獲勝」，但每個請求的 attribute 是各自獨立的，做不到。改成接受「瀏覽器留最後一顆 cookie」。
- 白名單也套用到 `x-app-track` 的值。
- B 的 HEAD 探測會被 302 導走，改成打 permitAll 的 ping。
- B 讀不到值時原本沒有任何提示，改成畫面要顯示出來。
- B 的回滾原本碰不到已開的分頁，改成先動 API VS。
- 補上跨 repo 的上線順序。
- [17] 要改寫的地方，以及完整的落地清單都已補上。
- 修正階段 2 的表格：原本 split 後面還有一條永遠到不了的 default。
