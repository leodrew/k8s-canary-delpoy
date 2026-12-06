# 設計：前端／後端／前後端進版，共用一套 VS 階段發布（成對換色）

> **已被部分取代（2026-12-05）：** 目標架構改成 Spring Boot BFF Gateway，見 `tasks/design-bff-gateway-before-after.md`。
> 本文的「每色一個專屬 host」（§3 第 2 條）、「base-url 配對」與 §7 的 base-url 檢查，改成單一 host ＋ `app.downstream.track`（x-track）。
> 「BFF 的顏色決定後端的顏色」這個核心不變。
> **已過時（2026-12-06）：** §3 的「前後端版本永遠成對、不需要 N-1 相容」不成立。正常流程成對，但回滾、觀察期後還開著的舊頁面一定有不成對的窗口，後端每一輪都要相容上一版前端，見 `design-bff-gateway-before-after.md` §1.2「不成對的窗口」與 §2.3。

狀態：**設計，尚未落地。**
- 經過 agent-team-review 一輪：正確性、對抗、安全、repo 規則四個面向，4 票都是 REJECT。修正都已併入本文。
- 圖：`tasks/bluegreen-paired-colour-release.excalidraw`
- 事實依據：`canary-manual/CANARY-COMPLETE.md` 3.4（階段、cookie、pin）、3.5.1（兩色 ConfigMap 可以不同的 key）、5.1、8.1。

## 1. 問題

| 情境 | 要的效果 |
|---|---|
| ① 只改前端（BFF：Spring ＋ Dart，同一個 pod） | 照 3.4 分階段上線 |
| ② 只改後端（BFF 呼叫的 downstream） | 流量先固定在 backend blue，讓一般瀏覽器使用者當 pilot；確認後再逐步切 |
| ③ 前後端一起改 | 同上：先 `?track=` pilot，再 split |

**限制：**
- 瀏覽器不能像 Postman 那樣自己加 header。
- 所有呼叫都走 VS host（gateway）。
- 後端是另一個 repo。

## 2. 核心：BFF 的顏色決定後端的顏色

**為什麼要這樣設計：**
- 瀏覽器帶進來的 query／cookie，和 BFF 打後端的請求，是兩個獨立的請求，Istio 無法把兩者關聯起來。
- 要關聯只有兩條路：
  - BFF 改程式，自己轉送 header。
  - 讓「BFF 是哪一色」直接決定後端是哪一色。
- 本設計走後者。3.5.1 本來就允許新版色的 `app.downstream.base-url`「可以指向新版後端」。

**這樣做的結果：**
- **發布只有一個旋鈕：BFF 的 VS。** 照 3.4 走：休息 → 1 → 2 → 2.9 → 3。後端的 VS 每色一個 host，發布期間不動。
- **pilot 不需要任何 header。** 使用者在網址加 `?track=green`，就會進 BFF green，連帶打到 backend green。
- **前後端版本永遠成對。** 舊 BFF 只打舊後端，新 BFF 只打新後端，所以不需要 N-1 相容。共用 DB 仍要 expand／contract，見 §4。

| 情境 | BFF green 的 image | BFF green 的 base-url | backend green |
|---|---|---|---|
| ① 只改前端 | 新版 | **正式後端色**的專屬 host | 不動 |
| ② 只改後端 | 與 blue 相同 | `orders-green` | 新版 |
| ③ 前後端 | 新版 | `orders-green` | 新版 |

## 3. 規則

1. **base-url 寫字面值，不用 placeholder。**
   - 現況：兩份 ConfigMap 都是 `${DOWNSTREAM_API_URL:http://internal-api:8080}`（`10-configmap-blue.yaml`、`11-configmap-green.yaml`）。
   - 問題：兩色共用同一個 Secret 的 `envFrom`。只要 Secret 設了這個 env，兩色就都被蓋掉，pilot 會靜悄悄地仍然打 blue。
2. **每色 BFF 只指向某一色的專屬 host**（`orders-blue.internal`／`orders-green.internal`），永遠不指向 `orders.internal`。
   - `orders.internal` 會跟著後端的 default 走。default 一切換，舊 BFF 就會打到新後端。
3. **後端每一色一份 VS**：只有一個 host、一條 route，不用 `authority` 在同一份 VS 裡比對。
   - 用 `authority` 比對時，Host 帶 port 會比對不到，請求掉進 default 走 blue，而且沒有任何錯誤。
   - 每色一份 VS，host 不對就直接 404。
4. **存取控制做在 gateway，不做在後端。**
   - 為什麼不能做在後端：經過 gateway 之後，後端只看得到 gateway 的身分。
   - gateway 收到的是 BFF sidecar 的 mTLS，所以在 gateway 用 AP 判斷：打每色專屬 host 的請求，`notPrincipals` 不是 BFF 的 SA 就 DENY。外網請求沒有 principal，會被擋。
   - 每色的 host 跟 BFF 共用同一個 gateway，這條是唯一的防線。
   - 兩色 BFF 共用同一個 SA，所以這條只分得出「是不是 BFF」，分不出是哪一色。
5. **timeout：** 後端 VS 的 timeout（範本是 10s）要小於 BFF route 的 15s。
6. **前置條件：**
   - gateway 解析得到這些 host 的 DNS。
   - 三個 host 的 TLS 憑證（wildcard 或 SAN），gateway 用 SIMPLE 模式，不能用 PASSTHROUGH。
   - BFF 的 egress 若是 REGISTRY_ONLY，要加 ServiceEntry。

## 4. 已知風險與限制

- **pilot 入口維持 3.4 現狀（使用者決定，2026-12-05）。**
  - 登入的人都能用 `?track=green` 進來。在 ② 和 ③，這代表會碰到未驗證的後端與共用 DB。
  - 所以後端的 schema、訊息、cache 都必須走 expand／contract。
  - 這條要寫進 3.4 的殘餘風險。
- **2.9 的殘餘風險 #1 一樣存在。** 沒有 `epmm-track` cookie 的舊使用者會立刻進 green，等於 session 進行到一半換了後端。
- **2.9 排空期間 backend blue 不能縮。** 要等 BFF blue 的 session 全部到期（8h）。舊色保留到下一輪。
- **下一輪：**
  - 新版色的 `data:` 從正式色複製（5.1），base-url 要重填。
  - validate 只擋得了配對寫錯，看不到後端跑的是哪個 image。
  - 所以 SOP 要加一步：確認 `orders-<色>` 跑的是簽核過的版本。
- **不適用的情況：** 一支 BFF 打兩個後端，而且兩個後端要各自放量。這時要退回 session 版（`?orders-track` ＋ BFF interceptor），需要改 BFF 程式。

## 5. 階段表（② ③；① 與 3.4 相同，後端不動）

| 階段 | BFF 的 VS | 一般使用者 | pilot | 其他呼叫端（`orders.internal`） |
|---|---|---|---|---|
| 休息 | default → BFF blue | blue → be blue | — | be blue |
| 1 | ＋to-green、pin-blue、pin-green | blue → be blue | green → be green | be blue |
| 2 | ＋split 90/10 | 90%：blue→blue，10%：green→green | green→green | be blue |
| 2.9 | split 0/100，pin-blue 留到 cookie 到期 | 新 session 進 green；舊 session 留 blue；沒有 cookie 的舊使用者立刻進 green | green→green | be blue |
| 3 | primary、default → BFF green；拿掉 to-、pin-、split | green → be green | — | be blue |
| 第二輪 | 不動 | green→green | — | default → green（單獨一個 commit，單獨 revert） |
| 回滾 | revert 這一輪所有 VS commit（8.1） | blue → be blue | blue → be blue | 不受影響 |

**完成分兩輪：**
- 第一輪：BFF 這一輪。
- 第二輪：觀察期過了之後，才切後端的 default。後端沒有其他呼叫端就不需要第二輪。
- 8.1 要補一列：第二輪的 commit 要單獨 revert。

## 6. 範本

**dev/k8s（BFF green 的 ConfigMap）：**
```yaml
app:
  downstream:
    base-url: https://orders-green.internal.example.com   # 字面值，見 §3.1
```

**後端 repo：每色一份 VS**（`<bff-gateway>` 名字未定，不要猜）
```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata: { name: orders-green }
spec:
  hosts: [orders-green.internal.example.com]
  gateways: [<bff-gateway>]
  http:
    - route: [{ destination: { host: orders.ns.svc.cluster.local, subset: green } }]
      timeout: 10s
```

**後端 repo：gateway 的 AuthorizationPolicy**
```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata: { name: orders-colour-hosts-bff-only }
spec:
  selector: { matchLabels: { istio: ingressgateway } }
  action: DENY
  rules:
    - to:
        - operation:
            hosts: ["orders-blue.internal.example.com", "orders-blue.internal.example.com:*",
                    "orders-green.internal.example.com", "orders-green.internal.example.com:*"]
      from:
        - source:
            notPrincipals: ["cluster.local/ns/ea-pmc/sa/pmc-epmmformquerygui"]
```

## 7. 落地時要改的東西（另開一輪，dev/k8s 範圍）

- **兩份 ConfigMap：** base-url 改成字面值，然後跑 `scripts/sync-config-hash.sh`。
- **validate.sh：**
  - [8] 從「兩份 `application.yml` 逐字相同」改寫成「只有 3.5.1 的 key 可以不同」。
  - 新增檢查：base-url 不得含 `${`，且 host 與 ConfigMap 的 `labels.track` 配對要一致。
  - 依 5.1／2.2，這些改動和 ConfigMap 放在同一個 commit。
  - 每一項都要反向測試。
- **CANARY-COMPLETE.md：**
  - 3.4 加「成對換色」一節，殘餘風險加 pilot 會碰到 DB。
  - 3.5.1 補 base-url 的規則。
  - 第 5 章 SOP 加「確認 orders-<色> 的版本」。
  - 8.1 加第二輪的回滾。
- **[18] SOP 檢查、[19] 流程圖**：一起更新。
- **後端的 manifest**（每色 VS、DR、兩份 Deployment、gateway AP）：在後端 repo，不在這裡。
