# Canary 完整手冊 — 寫 YAML → 上線 → 測試 → 維運 → 排錯

> **這份取代了什麼**
>
> | 舊文件 | 狀態 |
> |---|---|
> | `README.md` | 已被取代（設計理由仍可讀，操作步驟以本文為準） |
> | `SOP.md` | 已被取代（需要完整 kubectl 權限的版本） |
> | `SOP-apply-only.md` | 已被取代（apply-only 的版本） |
> | `canary-ops-runbook.md` | 已被取代（併入第 7–9 章） |
> | `pilot-run-guide.md` | **保留** —— 讀者是驗證人員，不是維運，維持獨立入口 |
>
> 相關但不重複的文件：
> `../k8s-ecosystem-guide.md` Part 14/15（設計原理）、
> `../bffautocanarydesign.md`（BFF 自動分流的設計提案）、
> `../tasks/prd-bff-canary-static-assets.md`（靜態資源那一層的 PRD）、
> `../tasks/prd-canary-configmap-split-and-hardening.md`（本文所列修正的實作 PRD）。

---

## 0. 這套機制在做什麼

> **物件用顏色命名：`blue` / `green`（第 2 章）。顏色不代表新舊，正式色由 VirtualService 決定。**
> 目前的正式色是 `blue`。

**app 層的 pilot 名單機制已停用（3.8）。** 進新版的入口只在 VirtualService（3.4）；app 不再依名單
發 `canary=always` cookie，VS 也不比對它。目前 VS 只有指向正式色的規則，新版那一色接不到
gateway 流量。

> 發布走第 5 章、回滾走第 8 章。**⚠ 第 6.2、6.4、6.5 節與第 7 章仍是舊的 pilot 流程（stable ＝ 正式色、
> canary ＝ 另一色），尚未改寫，不要照著做。** 第 1 章第 ② 層、第 9、10 章與附錄 A 裡提到 pilot 名單、
> cookie 分流、驅逐的段落同樣是舊機制的描述；`pilot-run-guide.md` 也已失效。

```
   所有使用者 ──────▶ VirtualService ──────▶ blue（正式色）
                                             green（部署新版的那一色，目前沒有入口）
```

### 適用範圍

- namespace `ea-pmc`、app `pmc-epmmformquerygui`
- CD 只能 `kubectl apply`（不能 patch / scale / delete）
- Track A（純 Deployment + Istio）。Track B（Argo Rollouts）目前**沒有跟上自動分流**，見第 10 章。

---

## 1. 心智模型：四層

排錯的第一件事是**定位在哪一層**。四層各自獨立壞掉，症狀卻很像。

| 層 | 誰負責 | 壞掉的樣子 | 用什麼看 |
|---|---|---|---|
| **① Istio 路由** | `base/` 的 Service / DestinationRule、`release/` 的 VirtualService | 503（`UH` / `NC`）、帶 cookie 還是進 stable | 回應的 `x-app-track`、`istioctl proxy-config` |
| **② BFF 決策** | `canary/` 套件（發 cookie / 趕人 / 逃生門） | 在名單裡卻沒被切過去、被踢來踢去 | pod log 的 `roster reloaded` 與 `canary EVICT_TO_STABLE` |
| **③ 應用設定載入** | Deployment 的 `SPRING_CONFIG_LOCATION` + ConfigMap | **CrashLoopBackOff**，或更糟：起得來但一堆設定悄悄變成 Java 預設 | `kubectl logs` 的啟動例外、`/actuator/env` |
| **④ 瀏覽器快取** | `WebAppConfig` 的 `noCache()` + content ETag | 白畫面、靜默混版（看起來像新版 bug，其實不存在） | F12 Network 的 `ETag` / `Cache-Control` |

> **第 ③ 層是這份手冊新增的。** 之前的 runbook 只有三層，
> 但實際上最容易一次弄死整個環境的就是這一層 —— 見第 3.1 節。

---

## 2. 檔案分層與命名規則

```
track-a/
├── base/          變更頻率：極低（網路設定）      → 單獨 stage，額外簽核
│   ├── 00-serviceaccount.yaml
│   ├── 01-service.yaml
│   ├── 02-destinationrule.yaml
│   ├── 04-poddisruptionbudget.yaml
│   ├── 05-peerauthentication.yaml     mTLS 模式（附錄 B.3）
│   └── 06-authorizationpolicy.yaml    只允許 ingress gateway（附錄 B.3）
└── release/       變更頻率：每次發布              → 發布 pipeline
    ├── 10-configmap-blue.yaml
    ├── 11-configmap-green.yaml
    ├── 20-deployment-blue.yaml
    ├── 21-deployment-green.yaml
    └── 30-virtualservice.yaml         路由規則（哪一色是正式色）
```

**VirtualService 屬於 `release/`，不屬於 `base/`。** 它不是「建一次就不動」的網路設定：分階段發布的
每一步都是改它的規則（3.4）。跟 Deployment 放同一層，規則與 workload 走同一條 pipeline，
`git revert` 一次就能回滾兩者；放在 `base/` 的話每個階段與每次緊急回滾都要走單獨 stage 與額外簽核。
`base/` 的 `03-` 編號留空，不要拿來放別的東西。

原本還有一層 `runtime/`（pilot 名單 ConfigMap，不經過發布流程）。pilot 名單機制停用後整個
目錄移除（3.8）。

`kubectl apply -f <dir>/` 依**檔名順序**套用，所以 ConfigMap（`10-`/`11-`）一定先於
workload（`20-`/`21-`）建立。順序反了 pod 會卡在 `ContainerCreating`。VirtualService（`30-`）排在
最後：先有 pod 才導流量。但 apply 只決定送出順序、**不會等 pod Ready**，所以「部署新版」與
「把流量指過去」要分成兩次發布，後者等 `rollout status` 完成才做。

### 命名規則：固定 `-blue` / `-green`，不帶版本號

**顏色不代表新舊。** `blue` 與 `green` 是兩個規格對稱的位置（`replicas` 相等且 ≥ 2），
哪一色是正式版**只由 VirtualService 決定**（目前是 `blue`）。每發布一輪角色對調：新版部署到
上一輪的另一色，切換完成後它就是正式色。物件名稱、subset、label 永遠不用跟著改。
需要說「哪一份是新版」時看 VS，不要從名字猜。

| 物件 | 名稱 | 帶版本號？ |
|---|---|---|
| Deployment | `pmc-epmmformquerygui-blue` / `-green` | ✗ |
| ConfigMap（應用設定） | `pmc-epmmformquery-config-blue` / `-green` | ✗ |
| DestinationRule subset／pod template `version` label | `blue` / `green` | ✗ |
| Service / DestinationRule / VirtualService / ServiceAccount | 單一物件，兩色共用 | ✗ |
| **container image** | `your-registry/pmc-epmmformquerygui:1.3.0` | **✓ 唯一一處** |

> **改動重點：整個 repo 只剩 image tag 一處帶版本號。**
> 舊做法有「三處版本號」（image、`configMap.name`、`config-version` annotation）要人工同步，
> 少改一處就是「新版程式配舊版設定」。現在 ConfigMap 名稱固定，annotation 改成
> **內容雜湊**（第 2.2 節），所以只剩一處需要人工維護。

### 2.1 為什麼 ConfigMap 拆成兩份

一份共用 ConfigMap 有三個具體問題：

1. **CSP / 外部 API URL 這類設定改不動。** 新版的前端要多一個 `connect-src` origin，
   或要指向不同的 `DOWNSTREAM_API_URL`，你必須改到正式色也在讀的那份 → 連正式色一起滾動。
2. **要讓兩色設定不同時**，共用一份就得靠 env 覆蓋，
   而 env 覆蓋在 `SPRING_CONFIG_LOCATION` 的 replace 語意下容易看不出全貌。
3. **版本化命名 + cleanup 會互咬。** 舊做法把 ConfigMap 命名成 `...-config-1.2.3` 並保留舊版供回滾，
   但 `scripts/canary.sh cleanup` 預設只留 3 個。回滾超過 3 版 → ConfigMap 不存在 →
   pod 卡在 `ContainerCreating`。這正是「回滾時找不到檔案」。

### 2.2 拆分之後放棄了什麼

固定名稱的 ConfigMap 是**可變**的（必須拿掉 `immutable: true`，否則 `kubectl apply` 會噴
`field is immutable`）。代價是：

> **`kubectl rollout undo` 不再會回滾設定。**
> 它還原 pod template（含舊的 `config-hash` annotation），但 ConfigMap 的內容已經是新的 ——
> pod 用舊 annotation 重啟、掛到**新**設定。這是靜默的 code/config 錯配，沒有任何錯誤訊息。

用三條規則補回來：

| # | 規則 |
|---|---|
| 1 | **ConfigMap 與 Deployment 的改動必須在同一個 commit。** 回滾一律 `git revert <該 commit>` → 重跑 apply |
| 2 | **`kubectl rollout undo` 列入禁止動作**（跟 `replicas: 0` 並列，見第 8 章） |
| 3 | `config-hash` 由 `scripts/sync-config-hash.sh` 計算回寫，**再加 CI 檢查**確認一致 —— hash 過期不會報錯，只會安靜地不重啟 |

---

## 3. 怎麼寫這些 YAML

以下是**修正後**的版本。跟目前 repo 裡的 `track-a/` 有差異的地方都標了 `【修正】`。
本文件不會替你套用 —— 確認過再自己改。

### 3.1 【先讀這一節】設定是怎麼載入的

這是整套機制最容易一次弄死整個環境的地方，而且錯誤訊息不會指向真正的原因。

```
image 的 Dockerfile:120     ENV SPRING_CONFIG_LOCATION=file:/config/application.yaml
Deployment 的 env           SPRING_CONFIG_ADDITIONAL_LOCATION=file:/app/config/application.yml
ConfigMap 掛載點            /app/config
```

三個值互不相容：

| 問題 | 後果 |
|---|---|
| 沒有任何東西掛在 `/config/application.yaml` | Spring Boot 2.4+ 對非 `optional:` 且找不到的 `spring.config.location` 丟 `ConfigDataLocationNotFoundException` → **CrashLoopBackOff** |
| `SPRING_CONFIG_LOCATION` 是 **replace** 語意，不是 merge | jar 裡的 `application.yml` **完全不會載入**。ConfigMap 沒寫的每一個 key 都退回 Java 的 `@Value` 預設 |

`【修正】` **Deployment 改用 `SPRING_CONFIG_LOCATION`，路徑對上 mount 點：**

```yaml
            - name: SPRING_CONFIG_LOCATION
              value: "file:/app/config/application.yml"
```

Deployment 的 `env` 會覆蓋 image 的 `ENV`，所以**不需要重建 image**。
replace 語意維持不變，代價是 **ConfigMap 必須真的完整** —— 完整的定義見附錄 C。

> 目前的 ConfigMap **不完整**，而且缺的三個 key 會直接讓 pod 起不來：
>
> | 缺的 key | Java 端 | 後果 |
> |---|---|---|
> | `spring...provider.keycloak.issuer-uri` | 無預設（在 jar 的 `!test` profile document，replace 語意下不載入） | OAuth2 client 建不起來 → **啟動失敗** |
> | `app.post-logout-redirect-uri` | `@Value("${app.post-logout-redirect-uri}")` **沒有預設值** | `Could not resolve placeholder` → **啟動失敗** |
> | `spring...registration.keycloak.redirect-uri` | Spring 預設 `{baseUrl}/login/oauth2/code/{registrationId}`（**沒有 `/gui_epmmFormQuery` 前綴**） | 跟 `redirectionEndpoint.baseUri` 對不上 → callback 進不來 / Keycloak 回 redirect_uri 不符 |

### 3.2 `base/01-service.yaml`

不變。三個關鍵：

```yaml
spec:
  type: ClusterIP
  selector:
    app: pmc-epmmformquerygui     # (1) 只比對 app —— 兩軌的 pod 都要被選中
  ports:                          #     多寫 version 會讓另一個 subset 沒有 endpoint → 503 UH
    - name: http                  # (2) 必要：Istio 靠它判定 L7 協定
      port: 8080
      targetPort: 8080
      protocol: TCP
      appProtocol: http           # (3) 比 port 命名更明確，兩個都寫
```

**不要加 `sessionAffinity: ClientIP`** —— 那是 kube-proxy 的功能，mesh 內的流量由 sidecar
直送 Pod IP，繞過 kube-proxy，設了也不會生效。黏著交給 DestinationRule。

### 3.3 `base/02-destinationrule.yaml`

```yaml
spec:
  host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
  trafficPolicy:
    loadBalancer:
      consistentHash:
        httpCookie:
          name: epmm-affinity     # 【修正】原本是 JSESSIONID
          ttl: 28800s             # 【修正】原本是 10800s；必須 ≥ server.servlet.session.timeout（8h）
    connectionPool:
      tcp:  { maxConnections: 100, connectTimeout: 3s }
      http: { http1MaxPendingRequests: 100, maxRequestsPerConnection: 0 }
    outlierDetection:
      consecutive5xxErrors: 5
      interval: 10s
      baseEjectionTime: 30s
      maxEjectionPercent: 50
  subsets:
    - name: blue
      labels: { version: blue }
    - name: green
      labels: { version: green }
```

subset 名稱就是顏色，集合必須等於兩份 Deployment 的 pod template `version` label
（validate.sh 檢查 [13b]）：對不上的 subset 沒有 endpoint → `503 UH`。顏色不代表新舊，
正式色由 VS 決定（第 2 章）。上面的 `consistentHash` 寫在 `spec.trafficPolicy`、subset 不覆寫，
兩色都套用。

`【修正】` **親和 cookie 改名 `epmm-affinity`。** Envoy 對這顆 cookie 的行為是
「請求裡沒有就自己發一顆」，所以名字若跟應用的 session cookie 撞在一起，
就會有**兩個系統寫同一個名字**。

風險路徑很具體：ConfigMap 若沒寫 `server.servlet.session.cookie.name`，
Spring 會退回預設的 `JSESSIONID` —— 正好就是舊設定裡叫 Envoy 管的那個名字。
`spring_oauth2_backend/docs/istio-stickiness.md` 本來就寫 `epmm-affinity`，兩邊對齊即可。

`【修正】` **`ttl` 由 `10800s`（3 小時）改成 `28800s`（8 小時），對齊 `server.servlet.session.timeout: 8h`**
（3.5；使用者 2026-11-28 確認對齊 8h）。這顆 cookie 只在「請求裡沒有」時才由 Envoy 產生，
產生時帶上 `ttl` 當有效期限 —— Istio 對 `ttl` 的說明是 *"Lifetime of the cookie. If specified,
a cookie with the TTL will be generated if the cookie is not present."*

**TTL 短於 session timeout 的後果：** session 是 in-memory 的，只存在當初建立它的那一個 pod。
親和 cookie 一過期，下一個請求就沒有它 → Envoy 重新產生一顆、重新雜湊 → 每一色有 2 個 pod，
可能落到**沒有這個 session 的 pod** → 那個 pod 把他當成未登入，重走一次登入流程。servlet session 明明還活著
（沒到 8h），卻在親和 cookie 到期（舊值是 3 小時）時被「靜默登出」，沒有任何錯誤訊息。
所以 `ttl` 必須 **≥** 每一份 track-a ConfigMap 的 `server.servlet.session.timeout`；validate.sh
的檢查 [13] 拿兩邊互相對照（改了 ConfigMap 的 timeout 卻沒回頭改 DR，一樣 FAIL）。

> **殘餘風險（TTL 對齊也擋不住的那一段）：** 親和 cookie 的期限從「產生的那一刻」起算，之後只要
> 請求裡還帶著它就不會重發，所以不會因為使用者持續操作而延長；servlet 的 session timeout 則是
> 兩次請求之間的閒置上限（Jakarta Servlet `HttpSession.setMaxInactiveInterval`：*"Specifies the time,
> in seconds, between client requests before the servlet container will invalidate this session."*）。連續操作超過 8 小時的使用者，在親和 cookie 到期的那一刻仍可能被
> 換到另一個 pod。根本解是 Spring Session ＋ Redis（不在這次範圍）。

> **`maxEjectionPercent: 50`**：每一色 2 個 pod，熔斷最多踢掉其中 1 個。被踢掉的 pod 上的
> in-memory session 一樣會掉。

### 3.4 `release/30-virtualservice.yaml`

放在 `release/` 是因為每次發布都會改它（理由見第 2 章）。一次發布就是讓這份 VS 依序走過幾個階段，
每個階段一個 commit。match 是 first-match-wins，**表中規則的順序就是檔案裡的順序**。
下表與範本以 `blue` 為正式色、`green` 為新色；下一輪角色對調，顏色整組互換。

| 階段 | 規則（依序，寫的是 `name`） | 誰進新色 |
|---|---|---|
| 休息 | `primary`、`default` | 沒有人。平常狀態，也是回滾的目標 |
| 1 人工驗證 | `to-green`、`pin-green`、`primary`、`default` | 開過 `?track=green` 的瀏覽器 |
| 2 權重放量 | `to-green`、`pin-green`、`pin-blue`、`split`、`default` | 另加依權重分到新色的使用者 |
| 2.9 排空 | 同階段 2，`split` 是新色 100／正式色 0 | 所有新使用者；帶著 `epmm-track=blue` cookie 的人由 `pin-blue` 留在舊色到 cookie 到期 |
| 3 完成 | `primary`、`default` 都指向 `green` | 所有人（＝新的休息狀態，`green` 成為正式色） |

#### 規則命名規則

validate.sh 的檢查 [12]、[17] 靠 `name` 判斷 VS 處於哪個階段，歸不到上表任何一列就 FAIL。

| `name` | match | 送去哪裡 |
|---|---|---|
| `to-<色>` | `uri.prefix` ＋ `queryParams.track.exact: <色>` | 該色（一定是新色） |
| `pin-<色>` | `uri.prefix` ＋ cookie `epmm-track=<色>` | 該色 |
| `split` | `uri.prefix` | 依權重分到兩色，各自發自己那色的 cookie（只在階段 2／2.9） |
| `primary` | `uri.prefix` | 正式色（休息與階段 1；階段 2／2.9 由 `split` 取代） |
| `default` | 無（catch-all，一定放最後） | 正式色。**正式色是哪一色就看這條** |

除了 `default`，每條規則的 match 都要帶 `uri.prefix`，值等於 ConfigMap 的 `app.context-prefix`。
同一條規則只寫一個 match，而且只放上表列的條件：多一個條件，比對到的請求就跟規則名稱說的不一樣。

#### 休息（resting）

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: app-routing
  namespace: ea-pmc
spec:
  hosts:
    - myapp.example.com           # 【修正】不再列內部 FQDN，理由見下方
  gateways:
    - istio-system/my-gateway     # 【修正】不含 mesh：只納管經 gateway 進來的流量
  http:
    # ===== 正式流量 =====
    - name: primary
      match:
        - uri: { prefix: /gui_epmmFormQuery }     # = app.context-prefix
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue                        # 目前的正式色
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "blue" }  # 除錯 header，不是 cookie；值要等於 subset
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"   # 【修正】拿掉 5xx

    # catch-all，一定放最後
    - name: default
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue
            port: { number: 8080 }
      timeout: 15s                              # 【修正】原本沒有 timeout
```

#### 階段 1：人工驗證

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: app-routing
  namespace: ea-pmc
spec:
  hosts:
    - myapp.example.com           # 【修正】不再列內部 FQDN，理由見下方
  gateways:
    - istio-system/my-gateway     # 【修正】不含 mesh：只納管經 gateway 進來的流量
  http:
    # ===== 人工入口：?track=green → 新色，同時種下黏著 cookie =====
    - name: to-green
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          queryParams:
            track: { exact: green }
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: green                       # 新色
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "green" }  # 除錯 header，不是 cookie；值要等於 subset
          add:                                  # 一定是 add，不可寫在 set
            Set-Cookie: "epmm-track=green; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # ===== pin：帶著 cookie 的後續請求（JS、XHR、OIDC callback）留在新色 =====
    - name: pin-green
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          headers:
            cookie:
              regex: "^(.*;\\s*)?epmm-track=green(\\s*;.*)?$"
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: green
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "green" }  # 除錯 header，不是 cookie；值要等於 subset
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # ===== 其餘所有人 → 正式色（跟休息狀態相同） =====
    - name: primary
      match:
        - uri: { prefix: /gui_epmmFormQuery }     # = app.context-prefix
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue                        # 目前的正式色
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "blue" }  # 除錯 header，不是 cookie；值要等於 subset
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"   # 【修正】拿掉 5xx

    # catch-all，一定放最後
    - name: default
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue
            port: { number: 8080 }
      timeout: 15s                              # 【修正】原本沒有 timeout
```

測試人員開 `https://myapp.example.com/gui_epmmFormQuery/?track=green` 進新色。

**階段 1 為什麼一定要 pin 新色。** 只有 `to-green` 的話，只有網址帶 `?track=green` 的那一個請求進新色。
SPA 之後載入的 JS／XHR 不帶這個參數；更關鍵的是 **OIDC callback**：Keycloak 登入完導回的是
app 設定的 redirect URI，那個網址沒有 `?track`。登入從新色開始（OAuth2 `state` 存在新色 pod 的記憶體裡），
callback 卻落到正式色，`state` 對不上 → **登入必定失敗**。`pin-green` 靠瀏覽器自動帶上的 cookie 把這些請求
留在同一色。pin 的 regex 是全字串比對，前後的 `(.*;\s*)?`、`(\s*;.*)?` 兩組讓同一個
`Cookie` header 裡還有別顆 cookie 時照樣比對得到，同時要求這顆的前後是 `;` 邊界：整組拿掉的話
`a=1; epmm-track=green` 這種請求比對不到（pin 失效）；換成寬鬆的 `.*`，`xepmm-track=green`、
`epmm-track=greenx` 又會被當成這顆 cookie。validate.sh 要求 regex 就是範本的形式（只換顏色）。

**回應裡的 header 各由誰負責。** `headers.response.set` 和 `add` 是 Envoy 對**回應 header** 的兩種寫法：
`set` 會蓋掉同名的 header，`add` 則是再多加一行。它們不是「設定 cookie」的指令，只有 header 名稱是
`Set-Cookie` 時才跟 cookie 有關。

| 回應 header | 誰發的 | 用途 |
|---|---|---|
| `x-app-track: <色>`（寫在 `set`） | VS | 除錯用，**不是 cookie**。在 F12 看這個請求落在哪一色，值要等於該 route 的 `subset` |
| `Set-Cookie: epmm-track=<色>; …`（寫在 `add`） | VS | VS **只會發這一顆 cookie**，pin 規則靠它決定要送去哪一色 |
| `Set-Cookie: __Host-JSESSIONID=…`、`XSRF-TOKEN` 等 | Spring（app） | session 與 CSRF。VS 不碰這些 cookie，也**不需要補發**。app 在哪一色的 pod 建立 session，就由那個 pod 發 |

同一個回應裡可以有好幾行 `Set-Cookie`，瀏覽器會把每一行各自存成一顆 cookie。
所以 `epmm-track` 用 `add` 加上去之後，app 的 `__Host-JSESSIONID` 仍然原封不動。

**`Set-Cookie` 一律寫在 `headers.response.add`，不可寫在 `set`。** Istio 對 `set` 的說明是
*"Overwrite the headers specified by key with the given values"*：app 回應裡的 session cookie 會被蓋掉，
登入壞掉。上線進到階段 1 時用 `curl -i` 確認回應裡 app 自己的 `set-cookie` 與 `epmm-track` 各自完整。

| cookie 屬性 | 為什麼 |
|---|---|
| `Path=/gui_epmmFormQuery` | ＝ `app.context-prefix`：只有這支 app 的請求帶它 |
| `Max-Age=28800` | 必須 ≥ `server.servlet.session.timeout`（8h）：cookie 先過期，session 還在的使用者就被換色、等於被登出。期限從發出時起算 |
| `HttpOnly` | 前端程式不需要讀它 |
| `Secure` | 只經 HTTPS 送出 |
| `SameSite=Lax` | **必須是 Lax。** Keycloak 導回是跨站的 top-level GET，`Strict` 不帶 cookie → callback 換邊 → 登入失敗 |

#### 階段 2：權重放量

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: app-routing
  namespace: ea-pmc
spec:
  hosts:
    - myapp.example.com           # 【修正】不再列內部 FQDN，理由見下方
  gateways:
    - istio-system/my-gateway     # 【修正】不含 mesh：只納管經 gateway 進來的流量
  http:
    # ===== 人工入口：?track=green → 新色，同時種下黏著 cookie =====
    - name: to-green
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          queryParams:
            track: { exact: green }
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: green                       # 新色
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "green" }  # 除錯 header，不是 cookie；值要等於 subset
          add:                                  # 一定是 add，不可寫在 set
            Set-Cookie: "epmm-track=green; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # ===== pin：帶著 cookie 的後續請求（JS、XHR、OIDC callback）留在新色 =====
    - name: pin-green
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          headers:
            cookie:
              regex: "^(.*;\\s*)?epmm-track=green(\\s*;.*)?$"
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: green
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "green" }  # 除錯 header，不是 cookie；值要等於 subset
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # ===== pin：已經分到正式色的人留在正式色 =====
    - name: pin-blue
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          headers:
            cookie:
              regex: "^(.*;\\s*)?epmm-track=blue(\\s*;.*)?$"
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "blue" }  # 除錯 header，不是 cookie；值要等於 subset
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # ===== 沒有 cookie 的請求依權重分色，並種下所分到那一色的 cookie =====
    - name: split
      match:
        - uri: { prefix: /gui_epmmFormQuery }
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue
            port: { number: 8080 }
          weight: 90
          headers:                                  # 寫在這個 destination 上，不是規則上
            response:
              set: { x-app-track: "blue" }  # 除錯 header，不是 cookie；值要等於 subset
              add:
                Set-Cookie: "epmm-track=blue; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: green
            port: { number: 8080 }
          weight: 10
          headers:                                  # 寫在這個 destination 上，不是規則上
            response:
              set: { x-app-track: "green" }  # 除錯 header，不是 cookie；值要等於 subset
              add:
                Set-Cookie: "epmm-track=green; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # catch-all，一定放最後
    - name: default
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue
            port: { number: 8080 }
      timeout: 15s                              # 【修正】原本沒有 timeout
```

放量就是改 `split` 的兩個 `weight`（兩者都要寫，加起來 100），每改一次一個 commit。

- **`x-app-track` 與 `Set-Cookie` 寫在各個 destination 自己的 `headers`。** 規則層級的 `headers.response`
  套用到整條 route，兩色回來的回應會被貼上同一個值：分到新色的人拿到正式色的 cookie（下一個請求就換色），
  `x-app-track` 也跟著說謊。每個 destination 的 cookie 顏色要等於它自己的 `subset`。
- **兩色的 pin 都要有，而且排在 `split` 之前。** 少了 `pin-blue`（或排在 `split` 之後），已經分到正式色、
  帶著 `epmm-track=blue` 的使用者每個請求都重新抽一次，抽到新色就落到沒有他 session 的 pod。
- **DestinationRule 的 `consistentHash` 取代不了 pin。** 順序是 VS 的權重先替這個請求選 subset
  （Envoy 裡每個 subset 是一個 cluster，依權重挑一個），挑定之後 DR 的 `consistentHash` 才在**那個 subset 裡面**
  選 pod。`epmm-affinity` 影響不了前一步。
- `to-green` 照舊：帶著 `epmm-track=blue` 的測試人員開 `?track=green`，仍然進新色並換掉 cookie。
- 階段 2 沒有 `primary`，它的位置由 `split` 取代；`default` 仍指向正式色。

> **殘餘風險（pin 擋不住的兩種換色）：**
> 1. **進階段 2 之前就登入、瀏覽器裡沒有 `epmm-track` 的使用者。** 休息與階段 1 的 `primary` 不發這顆
>    cookie，所以他們的下一個請求落到 `split`，依權重可能分到新色 —— 那一次等於重新登入。拿到 cookie
>    之後才固定下來；拿到之前同時送出的多個請求也可能各自分到不同色。
> 2. **cookie 的期限從發出時起算，pin 規則不重發。** 連續操作超過 `Max-Age`（8h）的使用者，cookie
>    到期後的下一個請求回到 `split`，可能換色（跟 3.3 親和 cookie 的殘餘風險同一類）。

#### 階段 2.9：排空

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: app-routing
  namespace: ea-pmc
spec:
  hosts:
    - myapp.example.com           # 【修正】不再列內部 FQDN，理由見下方
  gateways:
    - istio-system/my-gateway     # 【修正】不含 mesh：只納管經 gateway 進來的流量
  http:
    # ===== 人工入口：?track=green → 新色，同時種下黏著 cookie =====
    - name: to-green
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          queryParams:
            track: { exact: green }
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: green                       # 新色
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "green" }  # 除錯 header，不是 cookie；值要等於 subset
          add:                                  # 一定是 add，不可寫在 set
            Set-Cookie: "epmm-track=green; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # ===== pin：帶著 cookie 的後續請求（JS、XHR、OIDC callback）留在新色 =====
    - name: pin-green
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          headers:
            cookie:
              regex: "^(.*;\\s*)?epmm-track=green(\\s*;.*)?$"
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: green
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "green" }  # 除錯 header，不是 cookie；值要等於 subset
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # ===== pin：已經分到正式色的人留在正式色 =====
    - name: pin-blue
      match:
        - uri: { prefix: /gui_epmmFormQuery }
          headers:
            cookie:
              regex: "^(.*;\\s*)?epmm-track=blue(\\s*;.*)?$"
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue
            port: { number: 8080 }
      headers:
        response:
          set: { x-app-track: "blue" }  # 除錯 header，不是 cookie；值要等於 subset
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # ===== 新使用者全部去新色；舊色的 destination 權重 0，但仍列在這裡 =====
    - name: split
      match:
        - uri: { prefix: /gui_epmmFormQuery }
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue
            port: { number: 8080 }
          weight: 0
          headers:                                  # 寫在這個 destination 上，不是規則上
            response:
              set: { x-app-track: "blue" }  # 除錯 header，不是 cookie；值要等於 subset
              add:
                Set-Cookie: "epmm-track=blue; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: green
            port: { number: 8080 }
          weight: 100
          headers:                                  # 寫在這個 destination 上，不是規則上
            response:
              set: { x-app-track: "green" }  # 除錯 header，不是 cookie；值要等於 subset
              add:
                Set-Cookie: "epmm-track=green; Path=/gui_epmmFormQuery; Max-Age=28800; HttpOnly; Secure; SameSite=Lax"
      timeout: 15s
      retries:
        attempts: 3
        perTryTimeout: 4s
        retryOn: "reset,connect-failure,refused-stream"

    # catch-all，一定放最後
    - name: default
      route:
        - destination:
            host: pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local
            subset: blue
            port: { number: 8080 }
      timeout: 15s                              # 【修正】原本沒有 timeout
```

跟階段 2 只差 `split` 的權重：新色 100、正式色 0。權重 0 的 destination 收不到流量，所以不會再發出
`epmm-track=blue`。

- **`pin-blue` 一定要留著。** 帶著 `epmm-track=blue` 的人在舊色還有 in-memory session；現在拿掉 pin，
  他們的下一個請求全部落到 `split` → 100% 新色 → 當場被登出。
- **至少等 `Max-Age`（28800 秒 ＝ `server.servlet.session.timeout` 8h）才進階段 3**，從 2.9 套用到叢集
  那一刻起算：最後一顆 `epmm-track=blue` 最晚在那之前一刻發出，等滿之後瀏覽器都不再帶它。
- 瀏覽器裡沒有 `epmm-track` 的舊色使用者（上面殘餘風險第 1 種）在 2.9 的下一個請求就進新色。
- default 仍指向舊的正式色（`blue`）；它只接 `uri.prefix` 以外的請求。進階段 3 才改成 `green`。

#### 回滾與設計理由

回滾＝ `git revert` 回到休息狀態。舊的 `epmm-track` cookie 沒有任何規則比對，自然失效；
原本在新色上的人會重新登入一次。

修正的理由：

**`【修正】` `gateways` 拿掉 `mesh`、`hosts` 拿掉內部 FQDN。**
原本的寫法是「寫了 gateway 就不含 mesh，要顯式加回來」，用意是讓 mesh 內部對
`pmc-epmmformquerygui-svc` 的呼叫也套用這裡的路由，否則內部呼叫會在兩色的
pod 之間隨機分配。那個風險是真的，但使用者 2026-11-28 確認公司叢集的
VirtualService 都沒有綁 `mesh` —— 沒有任何 mesh 內的呼叫需要靠這支 VS 分軌。
所以解法改成**讓內部呼叫根本進不來**：附錄 B.3 的 AuthorizationPolicy（US-108 落地）只允許
ingress gateway 的 principal 打 BFF，繞過 gateway 的呼叫會被 403，自然也不會
「隨機打到新版那一色」；VS 只負責 gateway 進來的流量。例外：這個環境的 gateway 用
`ea-pmc` 的 SA `default`，同 namespace 裡同樣用 `default` 跑的 pod 身分相同、會被
放行（見 B.3 的說明）。反過來說，**要加回 `mesh` 之前必須先改那份
AuthorizationPolicy**，否則 mesh 內呼叫照樣被 403。

**沒有比對 `canary=always` 的規則。** 原本排在最前面的 `pilot-run` 規則隨 pilot 名單機制一起
拿掉（3.8）；加回來會多出第二個進新版的入口（validate.sh 檢查 [12]）。

**`【修正】` `primary` 拿掉 `weight: 0` 的第二個 destination。**
規則層級的 `headers.response.set` 是整條 **route** 的，不是 destination 層級。原本那條 route
同時含正式色(100) 與新版色(0)，兩個 destination 回來的東西都會被貼上
同一個 `x-app-track`。weight 是 0 時看不出來，但**任何人一放量，
驗證訊號就開始說謊**。真要分流時，header 要改寫在各個 destination 自己身上。

**`【修正】` `retryOn` 拿掉 `5xx`。** Istio 的 HTTPRetry **沒有依 HTTP method 過濾的欄位**。
`5xx` 會讓一個失敗的 `POST` 表單最多重送 3 次。只留連線層級的重試
（`reset` / `connect-failure` / `refused-stream`）。
`connect-failure` 與 `refused-stream` 發生在請求送到 app 之前，重送安全；`reset` 則**不完全**是 ——
Envoy 的 `reset` 也涵蓋「app 已經收到請求、但沒回應就斷線／逾時」，那種情況 `POST`
仍可能被重送。要完全排除，得改用 Envoy 的 `reset-before-request`（只重試還沒送到
upstream 的請求）；目前的目標刻意維持 `reset`，這是已知的殘餘風險。

### 3.5 `release/10-configmap-blue.yaml` 與 `11-configmap-green.yaml`

兩份的差異**只有 `metadata.name`、`labels.track`，以及第 3.5.1 節列的那幾個 key**。
其餘逐字相同。

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: pmc-epmmformquery-config-blue       # green 版：...-config-green
  namespace: ea-pmc
  labels:
    app: pmc-epmmformquerygui
    track: blue                             # green 版：green
# 【修正】沒有 immutable: true —— 固定名稱的 ConfigMap 必須可以 apply 覆寫，
#         留著 immutable 會讓 kubectl apply 直接噴 "field is immutable"
data:
  application.yml: |
    # =========================================================================
    # 【重要】Deployment 用 SPRING_CONFIG_LOCATION（replace 語意）載入這一份，
    # jar 內的 application.yml 完全不會被讀到。這裡漏掉的每一個 key 都會
    # 退回 Java 的 @Value 預設值 —— 完整清單見手冊附錄 C。
    # =========================================================================
    server:
      port: 8080
      # 載重設定：TLS 在 Istio 終止，沒有這行 Tomcat 看到的是 http，
      # OAuth2 redirect-uri 會解析成 http:// 而在 Keycloak 比對失敗，HSTS 也不會送
      forward-headers-strategy: framework
      servlet:
        session:
          timeout: 8h                    # 【修正】缺這行會退回 30 分鐘
          cookie:
            name: __Host-JSESSIONID      # 【修正】缺這行會退回 JSESSIONID，
            same-site: lax               #         跟 Envoy 的親和 cookie 撞名
            secure: true
            http-only: true

    spring:
      application:
        name: pmc-epmmformquerygui
      task:
        scheduling:
          pool:
            size: 2                      # 【修正】預設 1：Keycloak token refresh 跟 jar 的
                                         # 名單 reload 排程（停用後照跑）擠在一條執行緒
      security:
        oauth2:
          client:
            registration:
              keycloak:
                client-id: ${KEYCLOAK_CLIENT_ID}
                client-secret: ${KEYCLOAK_CLIENT_SECRET}
                authorization-grant-type: authorization_code
                scope: [openid, profile, email]
                # 【修正】缺這行會退回 Spring 預設（沒有 /gui_epmmFormQuery 前綴），
                # 跟 redirectionEndpoint.baseUri 對不上
                redirect-uri: "{baseUrl}/gui_epmmFormQuery/login/oauth2/code/{registrationId}"
            provider:
              keycloak:
                issuer-uri: ${KEYCLOAK_ISSUER_URI}   # 【修正】被誤刪過，缺了直接啟動失敗
                # 【修正】原本寫 preferred_username —— 那會覆蓋 jar 裡刻意設定的 sub。
                # InMemoryOAuth2AuthorizedClientService 以 Authentication.getName() 當 key，
                # OIDC 不保證 preferred_username 穩定或唯一，帳號被回收重用時
                # 會解析到前一個人的 token（review F15）。必須是 sub。
                user-name-attribute: sub

    app:
      context-prefix: /gui_epmmFormQuery

      # 【修正】原本這裡有一整塊 app.cors.* —— 後端沒有任何一行程式讀它，已刪除。
      # BFF 是同源架構，刻意不設 CORS（SecurityConfig 的 // No .cors()，review F4）。
      # 詳見手冊附錄 A。

      # 【修正】原本寫成 app.sso.post-logout-redirect-uri（錯的 key 路徑）。
      # 正確的 key 沒有 Java 預設值，缺了會 Could not resolve placeholder → 啟動失敗。
      post-logout-redirect-uri: ${POST_LOGOUT_REDIRECT_URI:{baseUrl}/gui_epmmFormQuery/page/logged-out}

      security:
        # 【修正】缺這兩行 → @Value 拿到空字串 → 連 Report-Only 的 header 都不會送出去
        csp-policy: "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'"
        csp-report-only: true
        required-role: ""

      token-refresh:
        enabled: true
        skew-seconds: 60
        schedule-rate-ms: 60000

      silent-auth:
        enabled: true                    # 註：目前沒有程式讀這個 toggle
        hint-cookie-name: ea_login_hint
        hint-cookie-max-age-seconds: 2592000
        cookie-secure: true

      downstream:
        base-url: ${DOWNSTREAM_API_URL:http://internal-api:8080}
      third-party:
        base-url: ${THIRD_PARTY_API_URL:https://partner.example.com}

      privilege:
        enabled: ${PRIVILEGE_CHECK_ENABLED:false}   # true 目前會 fail closed（全部 503）

      frontend:
        url-prefix: /gui_epmmFormQuery/web
        resource-location: classpath:/gui_epmmFormQuery/web/
        index-path: /gui_epmmFormQuery/web/index.html
        classpath-base: gui_epmmFormQuery/web

      canary:                            # pilot 名單機制已停用（3.8）；key 仍要留（附錄 C）
        enabled: ${APP_CANARY_ENABLED:false}
        track: ${APP_TRACK:stable}
        cookie-max-age: 8h
        # 【關鍵】Java 預設是 "/" —— 漏掉這行 canary cookie 會變成 host-wide，
        # 而且之後 CanaryCookies.clear() 清不掉（Set-Cookie 要 name/Path/Domain 全對）
        cookie-path: /gui_epmmFormQuery
        roster-file: /app/canary/pilot-users.txt
        roster-reload-ms: 30000
        entry-path: /gui_epmmFormQuery/web/
        # 【修正】原本缺這行。這個值同時被 CanaryLeaveController 的 @GetMapping、
        # SecurityConfig 的 permitAll、CanaryEvictionFilter 的 pass-through 讀取，
        # 三處只要有一處不同步就會靜默失效
        leave-path: /gui_epmmFormQuery/canary/leave

    logging:
      pattern:
        console: "%d{HH:mm:ss.SSS} [%X{traceId:-}] %-5level %logger{36} - %msg%n"
      level:
        com.example.epmmformquery: INFO
        org.springframework.security.oauth2.client: INFO

    management:
      endpoints:
        web:
          base-path: /gui_epmmFormQuery/actuator
          exposure:
            include: health,info
      endpoint:
        health:
          show-details: when-authorized
          probes:
            enabled: true                # liveness / readiness 兩個獨立群組
```

#### 3.5.1 兩份 ConfigMap 唯一該不同的地方

下表的「正式色」「新版色」是**角色**不是物件：目前正式色是 `blue`、新版部署在 `green`，下一輪對調。

| key | 正式色 | 新版色 | 為什麼 |
|---|---|---|---|
| `metadata.name` | `...-config-<色>` | `...-config-<另一色>` | 各自掛載（這一列與下一列跟角色無關） |
| `metadata.labels.track` | 自己的顏色 | 自己的顏色 | 方便 `kubectl get cm -l track=green` |
| `app.security.csp-policy` | 現行政策 | **可以先加新 origin** | 新版前端要多打一個外部服務時，不必動到正式色 |
| `app.downstream.base-url` / `app.third-party.base-url` | 正式後端 | **可以指向新版後端** | 這是拆兩份之後才做得到的事，見附錄 A |
| `logging.level.*` | INFO | 可以開 DEBUG | 新版只有少數使用者，log 量可控 |

**除了這幾行，其他每一個字都必須相同。** 下一輪發布時角色對調，新版色的 `data:` 是從正式色
整段複製過來再改的 —— 差異越少，複製時越不容易出事。

> `APP_CANARY_ENABLED` / `APP_TRACK` **不要寫死在 ConfigMap 裡**，維持用 Deployment 的 env 注入
> （兩色的值相同，見 3.8）。

### 3.6 `release/20-deployment-blue.yaml`

只列跟現況不同的部分，其餘（securityContext、topologySpreadConstraints、preStop、
`holdApplicationUntilProxyStarts`）維持原樣 —— 那些寫得很好，不要動。

```yaml
spec:
  replicas: 2            # 兩色相等且 ≥ 2（3.7）
  template:
    metadata:
      labels:
        app: pmc-epmmformquerygui
        version: blue    # 顏色，不代表新舊
      annotations:
        # 【修正】原本是 config-version: "1.2.3"。
        # 改成 ConfigMap data 區塊的 sha256 前 8 碼，由 scripts/sync-config-hash.sh 回寫。
        # 改設定內容 → hash 變 → pod template 變 → 觸發滾動更新。
        config-hash: "a1b2c3d4"
        proxy.istio.io/config: '{"holdApplicationUntilProxyStarts": true}'
    spec:
      containers:
        - name: app
          image: your-registry/pmc-epmmformquerygui:1.2.3   # 唯一帶版本號的地方
          env:
            # 【修正】原本是 SPRING_CONFIG_ADDITIONAL_LOCATION 且路徑指向 /config/
            - name: SPRING_CONFIG_LOCATION
              value: "file:/app/config/application.yml"
            - name: APP_TRACK
              value: "stable"        # app 的角色名稱，不是顏色；兩色相同（3.8）
            - name: APP_CANARY_ENABLED
              value: "false"         # pilot 名單機制已停用（3.8）
            - name: POD_NAME
              valueFrom: { fieldRef: { fieldPath: metadata.name } }

          # 【修正】liveness 與 readiness 分開，不要共用同一個端點。
          # 前提：SecurityConfig 的 permitAll 要加上帶前綴的路徑（見下方警告）
          startupProbe:
            httpGet: { path: /gui_epmmFormQuery/actuator/health/readiness, port: 8080 }
            failureThreshold: 30
            periodSeconds: 10
          readinessProbe:
            httpGet: { path: /gui_epmmFormQuery/actuator/health/readiness, port: 8080 }
            periodSeconds: 10
            timeoutSeconds: 3
            failureThreshold: 3
          livenessProbe:
            httpGet: { path: /gui_epmmFormQuery/actuator/health/liveness, port: 8080 }
            periodSeconds: 30
            timeoutSeconds: 5
            failureThreshold: 3

          volumeMounts:
            - name: config
              mountPath: /app/config
              readOnly: true
            - name: tmp
              mountPath: /tmp                 # readOnlyRootFilesystem: true 需要
      volumes:
        - name: config
          configMap:
            name: pmc-epmmformquery-config-blue      # 【修正】固定名稱，不帶版本號
        - name: tmp
          emptyDir: {}
```

> **⚠ 探針目前是假的，YAML 改不掉。**
>
> `SecurityConfig` 的 permitAll 清單裡只有**沒有前綴**的 `/actuator/health`、`/actuator/health/**`，
> 但 ConfigMap 的 `management.endpoints.web.base-path` 把 actuator 搬到
> `/gui_epmmFormQuery/actuator`。前綴路徑落在 `anyRequest().authenticated()` → 回 **302**。
>
> **kubelet 把 2xx 和 3xx 都算成功**，所以 startup / readiness / liveness 三個探針
> **無條件通過** —— app 完全壞掉也偵測不到，`maxUnavailable: 0` 的保護一起失效。
>
> 還有一個附帶損害：kubelet 會跟著同 host 的 302 走到
> `/gui_epmmFormQuery/oauth2/authorization/keycloak`，而那個端點會**建立一個 HttpSession**
> 來存 in-flight 的 OAuth2 `state`。三個探針 × 每 10 秒 × 每個 pod，
> 等於持續製造沒有人用的 session，每個活到 `session.timeout`（8 小時）才消失。
>
> 修法是後端加一行（PRD 階段 1）：
> ```java
> a.requestMatchers(
>         "/actuator/health", "/actuator/health/**",
>         contextPrefix + "/actuator/health",          // 新增
>         contextPrefix + "/actuator/health/**",       // 新增
>         ...
> ).permitAll();
> ```
> **在那行上線之前，不要相信探針的綠燈。**

### 3.7 `release/21-deployment-green.yaml`

規格跟 `blue` **對稱**。差異只有：

| 欄位 | 值 |
|---|---|
| `metadata.name` | `pmc-epmmformquerygui-green` |
| `labels` / `selector` / template labels（含 `topologySpreadConstraints`）的 `version` | `green` |
| `volumes[config].configMap.name` | `pmc-epmmformquery-config-green` |

`env` 兩色相同。

**`replicas` 兩色相等且 ≥ 2**（validate.sh 檢查 [13b]）。任何一色都可能是正式色，所以不是
正式色的時候也**不縮容**：它是下一次切換的目標，或上一版的 rollback 目標。

in-flight 的 OAuth2 `state`、`HttpSession`、authorized-client token 全部在 pod 記憶體裡，
2 個 pod 靠的是 3.3 的 `consistentHash`（兩個 subset 都套用）把同一個使用者固定在同一個 pod。
pod 數量變動（`maxSurge: 1` 的滾動更新、node drain）時仍可能有人被換 pod 而要重新登入。

### 3.8 pilot 名單（`runtime/05-configmap-canary-pilot.yaml`）—— 已停用

原本由 app 依一份 pilot 名單 ConfigMap 發 `canary=always` cookie、VS 比對它把人送進新版。
這套機制已停用：**進新版的入口只在 VirtualService**（`?track=` 規則），兩個來源並存時，
「誰會進新版」要同時看名單、app 的開關、VS 三處，而且名單那條路不受發布階段控制。

| 項目 | 現在 |
|---|---|
| `runtime/` 與名單 ConfigMap | 刪除；兩份 Deployment 不再有 `canary-pilot` volume／volumeMount |
| `APP_CANARY_ENABLED` | 兩色明寫 `"false"`（env 優先於 ConfigMap 的 `app.canary.enabled`） |
| `APP_TRACK` | 兩色都是 `"stable"` |
| ConfigMap 的 `app.canary.*` | 保留（jar 仍綁定這些 key，replace 語意下不能省，附錄 C） |
| VS | 沒有比對 `canary=always` 的規則 |

**`APP_TRACK` 不能是 `canary`。** 後端 `CanaryTrackDecider` 在 `enabled=false` 時並非完全不作用：
`APP_TRACK=canary` 的 pod 仍會把帶著舊 `canary=always` cookie 的已登入頁面導航 302 轉址並清 cookie。
`stable` ＋ `false` 才是不發 cookie、不轉址。名單檔不存在時 app 照常啟動
（`CanaryPilotRoster.reload()` 先檢查 `Files.exists`，不存在就維持空名單）。

validate.sh 的檢查 [12]、[12b] 擋名單 ConfigMap／volume 復活、開關打開、VS 比對舊 cookie。
`kubectl apply` 不會刪除叢集裡已經存在的名單 ConfigMap（4.4 第 6 步清掉）。後端的 `canary`
套件還在 jar 裡，清理是另一個 repo 的後續工作。

### 3.9 【新增】`base/04-poddisruptionbudget.yaml`

沒有 PDB 時，node drain 可能一次拿掉正式色的兩個 pod。所以**兩色各一份 PDB**，各自
`maxUnavailable: 1`、只選自己顏色：同一色同一時間最多只有一個 pod 因 drain 而不在。

- **切換時不用改 PDB。** 哪一色是正式色只由 VS 決定，而兩份 PDB 不看 VS：不論流量在哪一色、
  正在分流或已經切完，兩色都受同樣的保護。這份檔案因此不必出現在任何發布或回滾的 commit 裡。
- **selector 是 `app` ＋ 各自的 `version`。** 少了 `version`，兩份 PDB 都會選到兩色的 pod；官方：
  “Do not use overlapping PDB selectors that select the same Pod. If a Pod matches more than one
  PodDisruptionBudget, the eviction API rejects eviction of that Pod.” —— drain 直接卡住。
  少了 `app` 則會把同 namespace 裡別的應用中帶同一個 `version` 值的 pod 一起算進來。
- **`maxUnavailable` 要大於 0、小於該色的 `replicas`。** 官方：
  “If you set `maxUnavailable` to 0% or 0, or you set `minAvailable` to 100% or the number of replicas,
  you are requiring zero voluntary evictions.”（這時 drain 不完）。反過來，`maxUnavailable` 大到等於
  `replicas`，PDB 就允許一次驅逐掉整個顏色，等於沒寫。
  （[Specifying a Disruption Budget for your Application](https://kubernetes.io/docs/tasks/run-application/configure-pdb/)）
- **它擋不住的：** 非自願中斷（node 當機）與 Deployment 的滾動更新 ——
  “workload resources (such as Deployment and StatefulSet) are not limited by PDBs when doing
  rolling upgrades.”（[Disruptions](https://kubernetes.io/docs/concepts/workloads/pods/disruptions/)）。
  發布期間的可用性靠 3.6 的 `maxUnavailable: 0`。
- `scripts/validate.sh` 的檢查 [14] 從 `TRACK_A_DEPLOYMENTS` 讀每一色的 pod template labels 與
  `replicas`，要求每一色恰好一份 PDB、符合上面三條。

```yaml
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: pmc-epmmformquerygui-blue-pdb
  namespace: ea-pmc
spec:
  maxUnavailable: 1
  selector:
    matchLabels:
      app: pmc-epmmformquerygui
      version: blue
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: pmc-epmmformquerygui-green-pdb
  namespace: ea-pmc
spec:
  maxUnavailable: 1
  selector:
    matchLabels:
      app: pmc-epmmformquerygui
      version: green
```

---

## 4. 首次上線

### 4.1 前置檢查（沒過就不要往下走）

```bash
NS=ea-pmc

# (1) sidecar 有沒有注入？沒有的話 Istio 什麼都管不到
kubectl get ns $NS --show-labels | grep istio-injection
kubectl -n $NS get pod -l app=pmc-epmmformquerygui \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[*].name}{"\n"}{end}'
# 每個 pod 都要看到 istio-proxy

# (2) 叢集有沒有裝 istio-cni？（決定 namespace 能不能上 restricted PSS，見附錄 B）
kubectl -n istio-system get daemonset | grep -i cni || echo "  沒有 istio-cni"

# (3) Service 的 port 有 name 與 appProtocol 嗎？沒有的話 VS 的 cookie／?track= 比對（L7）不會生效
kubectl -n $NS get svc pmc-epmmformquerygui-svc -o jsonpath='{.spec.ports[0]}'; echo

# (4) 全部 dry-run（server 端會驗 CRD schema，client 端不會）
kubectl apply --dry-run=server -f track-a/base/
kubectl apply --dry-run=server -f track-a/release/

# (5) ingress gateway 的實際 ServiceAccount 與 namespace（附錄 B.3）
#     track-a/base/06-authorizationpolicy.yaml 只允許 gateway 的 principal：
#       <trust-domain>/ns/<gateway 的 namespace>/sa/<gateway 的 SA>
#     檔案裡的值是這個環境已確認的實際值（2026-11-29）：gateway 跑在 ea-pmc（跟 BFF
#     同一個 namespace，不是 istio-system）、SA 是 default → cluster.local/ns/ea-pmc/sa/default。
#     換環境或重裝 gateway 時要重查；寫錯 = 正式流量全部 403。
#     gateway 不一定在 istio-system：先找出它在哪個 namespace、叫什麼
#     （kubectl get deploy -A | grep -i gateway），再查它的 SA（沒寫就是 default）：
kubectl -n ea-pmc get deploy <gateway 的 Deployment 名稱> \
  -o jsonpath='{.spec.template.spec.serviceAccountName}'; echo
#     principal 不可以是 BFF 自己的 SA（pmc-epmmformquerygui）—— 那等於只放行 BFF 自己；
#     SA 是 default 時，ea-pmc 裡所有沒寫 serviceAccountName 的 pod 都帶同一個身分、
#     06 分不出它們跟 gateway（見 06 檔頭「實際擋得住什麼」）。
#     trust domain 不一定是 cluster.local：
kubectl -n istio-system get cm istio -o jsonpath='{.data.mesh}' | grep -i trustDomain
#     ea-pmc 是否已經有 namespace 層級的 PeerAuthentication／其他 AuthorizationPolicy？
#     （05 的 name: default 會覆寫同名物件；既有、選得到這支 BFF 的 ALLOW policy
#      只要比對到就放行 —— 它比 06 寬，06 就等於沒寫）
kubectl -n ea-pmc get peerauthentication,authorizationpolicy

# (6) kubelet 探針的改寫（probe rewrite）沒被關掉（附錄 B.3）
#     kubelet 沒有 mesh 身分，探針能通過 06 的 AuthorizationPolicy 是靠 Istio 預設的
#     探針改寫（由 sidecar 代為探測）。被關掉時探針會被擋、pod 永遠不 Ready。
#     pod 層級：annotation sidecar.istio.io/rewriteAppHTTPProbers 不得是 "false"
grep -n rewriteAppHTTPProbers track-a/release/2*-deployment-*.yaml || echo "  沒有覆寫（沿用全域設定）"
#     全域：注入設定裡的 rewriteAppHTTPProbe 不得是 false
kubectl -n istio-system get cm istio-sidecar-injector -o jsonpath='{.data.values}' | grep -o '"rewriteAppHTTPProbe": *[a-z]*'
```

### 4.2 套用順序

```bash
kubectl apply -f track-a/base/       # 身分與網路（單獨 stage，需要額外簽核）
kubectl apply -f track-a/release/    # ConfigMap(10/11) → Deployment(20/21) → VirtualService(30)
```

`kubectl apply -f <dir>/` 依檔名排序，所以 `10-` `11-` 先於 `20-` `21-`，`30-` 最後。
**不要用 `kubectl apply -f a.yaml -f b.yaml` 手動指定順序** —— 少一個檔就是 `ContainerCreating`。

上面是**空叢集**的順序。叢集裡已經有改名前的 `-stable` / `-canary` 物件時，**不要照這個順序**，
走 4.4。

### 4.3 首次上線的驗收

```bash
# pod 真的起來了嗎（不是只有探針綠燈 —— 探針目前是假的，見 3.6）
kubectl -n $NS get pod -l app=pmc-epmmformquerygui -L version
kubectl -n $NS logs deploy/pmc-epmmformquerygui-blue -c app --tail=50

# 啟動失敗最常見的三個訊息，對照 3.1：
#   ConfigDataLocationNotFoundException     → SPRING_CONFIG_LOCATION 路徑錯
#   Could not resolve placeholder 'app.post-logout-redirect-uri'
#                                           → ConfigMap 缺 key
#   Unable to resolve Configuration with the provided Issuer
#                                           → ConfigMap 缺 issuer-uri

# 兩個 subset 都要有 endpoint（沒有就是 503 UH 的來源）
istioctl -n $NS proxy-config endpoint deploy/pmc-epmmformquerygui-blue \
  --cluster "outbound|8080|green|pmc-epmmformquerygui-svc.$NS.svc.cluster.local"
istioctl -n $NS proxy-config endpoint deploy/pmc-epmmformquerygui-blue \
  --cluster "outbound|8080|blue|pmc-epmmformquerygui-svc.$NS.svc.cluster.local"
```

### 4.4 一次性遷移：`-stable` / `-canary` → `-blue` / `-green`

只做一次，只適用於叢集裡已經跑著改名前物件的環境。兩件事決定了順序：

- `kubectl apply` **不會刪除改名前的物件**。新的 `-blue` / `-green` 是另外建立的，舊的會一直跑到有人刪。
- 直接 `apply -f base/` 會拿掉舊 subset，直接 `apply -f release/` 會連 VS 一起改掉。VS 指著不存在的
  subset（或指向的 subset 還沒有 pod）的那段時間就是 503。Istio 的
  [make-before-break](https://istio.io/latest/docs/ops/best-practices/traffic-management/#avoid-503-errors-while-reconfiguring-service-routes)
  順序是：先加 subset、再改 VS、最後才拿掉舊 subset。

前置（針對**改名前那套還在跑的 pilot 機制**）：**舊的 pilot 名單是空的，而且清空已超過 8 小時**
（`canary=always` cookie 的 Max-Age）—— 否則回滾時手上還有 cookie 的人會被舊 VS 送進舊的
canary subset，那裡若是 0 個 pod 就是 `503 UH`（8.2）。`blue` 的 image **等於現行 stable 的 image**
（`green` 也先用同一版）。**已知代價：** session 在 pod 記憶體，使用者從舊 pod 換到 `blue` 時要重新登入一次，
挑離峰時段做。

```bash
NS=ea-pmc

# 1. 先建新的 ConfigMap 與 Deployment。此時 DR/VS 還是舊的，新 pod 不屬於任何舊 subset，接不到流量
#    【不要 apply 整個 release/】裡面的 30-virtualservice.yaml 指向 blue，而這時 DR 還沒有 blue
#    subset → 全部 503。會跑 apply -f release/ 的發布 pipeline 在第 3 步之前不能觸發。
kubectl apply -f track-a/release/10-configmap-blue.yaml
kubectl apply -f track-a/release/11-configmap-green.yaml
kubectl apply -f track-a/release/20-deployment-blue.yaml
kubectl apply -f track-a/release/21-deployment-green.yaml
kubectl -n $NS rollout status deploy/pmc-epmmformquerygui-blue
kubectl -n $NS rollout status deploy/pmc-epmmformquerygui-green

# 2. 套一份【暫時的】DR：base/02 的內容，subsets 多保留舊的兩個。
#    暫存檔放在 repo 外，內容是 base/02-destinationrule.yaml 的複本再加：
#      - name: stable
#        labels: { version: stable }
#      - name: canary
#        labels: { version: canary }
kubectl apply -f /tmp/dr-migration.yaml
#    等設定推到 gateway 再往下（確認 blue 的 endpoint 出現）
istioctl -n $NS proxy-config endpoint deploy/<ingress gateway 的 Deployment> \
  --cluster "outbound|8080|blue|pmc-epmmformquerygui-svc.$NS.svc.cluster.local"

# 3. VS 指到 blue，並建立兩色的 PDB
kubectl apply -f track-a/release/30-virtualservice.yaml
kubectl apply -f track-a/base/04-poddisruptionbudget.yaml

# 4. 確認正式流量進 blue
curl -sS -o /dev/null -D - https://myapp.example.com/gui_epmmFormQuery/ | grep -i x-app-track
#    x-app-track: blue

# 5. 套最終版的 base/（DR 拿掉舊 subset）
kubectl apply -f track-a/base/
```

**回滾（只在第 6 步之前可行，舊 Deployment 與 ConfigMap 還在叢集裡）。** 順序同樣是先加 subset、
再改 VS、最後拿掉多的 subset；舊的 DR／VS 從遷移前的 commit 取出，**不要** apply 舊的 `release/`。
**開始之前先暫停會 apply `release/` 的發布 pipeline**，到下面的 `git revert` 推上去之後才恢復：在那之前
repo 裡的 VS 還指向 `blue`，pipeline 一跑就把剛指回舊 subset 的 VS 蓋掉。

```bash
OLD=<遷移前的 commit>
# a. 再套一次第 2 步的四個 subset 暫時 DR（第 5 步之後舊 subset 已經不在了）
kubectl apply -f /tmp/dr-migration.yaml
# b. 等設定推到 gateway 之後，VS 指回舊 subset（遷移前 VS 還在 base/，所以路徑是舊的）
git show $OLD:canary-manual/track-a/base/03-virtualservice.yaml | kubectl apply -f -
# c. 確認 x-app-track: stable 之後，DR 回到舊版
git show $OLD:canary-manual/track-a/base/02-destinationrule.yaml | kubectl apply -f -
```

確定回滾了，再 `git revert` 讓 repo 跟叢集一致。revert 加 apply **不會刪掉**已經建立的新物件
（新 Deployment 的 pod 仍被 Service 的 `app` selector 選中，只是 DR／VS 不再指向它們），
要由有 delete 權限的人清掉：

```bash
kubectl -n $NS delete deploy pmc-epmmformquerygui-blue pmc-epmmformquerygui-green
kubectl -n $NS delete cm pmc-epmmformquery-config-blue pmc-epmmformquery-config-green
kubectl -n $NS delete pdb pmc-epmmformquerygui-blue-pdb pmc-epmmformquerygui-green-pdb
```

```bash
# 6. 確認一切正常之後，刪掉改名前的物件。這一步需要有 delete 權限的人（CD 只能 apply），刪了不能復原
kubectl -n $NS delete deploy pmc-epmmformquerygui-stable pmc-epmmformquerygui-canary
kubectl -n $NS delete cm pmc-epmmformquery-config-stable pmc-epmmformquery-config-canary
kubectl -n $NS delete pdb pmc-epmmformquerygui-stable-pdb
kubectl -n $NS delete cm pmc-epmmformquery-canary-pilot   # 停用的 pilot 名單（3.8）
```

舊 PDB 留著不刪的話，舊 Deployment 刪掉後它選不到任何 pod，只是一個會誤導人的空物件。

---

## 5. 每次發布

一次發布 ＝ 部署新版到閒置色，然後讓 `release/30-virtualservice.yaml` 依序走過
**休息 → 階段 1 → 階段 2 → 階段 2.9 → 階段 3**（規則與完整範本在 3.4）。每一步一個 commit，
**所有動作都只是「改 YAML → commit → push → pipeline apply `release/`」。**

整個流程與回滾路徑的一張圖：[`blue-green-flow.excalidraw`](blue-green-flow.excalidraw)（在 <https://excalidraw.com> 開啟）。

下文假設：目前 VS 是「休息」且正式色是 `blue`，線上是 `1.2.3`，要發 `1.3.0` 到 `green`。
下一輪角色整組對調（5.7）。路徑與指令都在 `canary-manual/` 底下執行。

| 步驟 | 這個 commit 改什麼 | VS 狀態 | 進下一步的條件 |
|---|---|---|---|
| 5.1 部署新版 | `green` 的 ConfigMap／Deployment | 休息（不動） | `green` 的 rollout 完成 |
| 5.2 階段 1 | 只改 VS | `to-green`、`pin-green`、`primary`、`default` | 人工驗證簽核通過，含完整登入 |
| 5.3 階段 2 | 只改 VS（每次放量一個 commit） | `to-green`、`pin-green`、`pin-blue`、`split`、`default` | 新色的錯誤率跟舊色同數量級 |
| 5.4 階段 2.9 | 只改 VS | 同上，`split` 為 `blue` 0／`green` 100 | 套用到叢集起**至少 28800 秒** |
| 5.5 階段 3 | 只改 VS | 休息，指向 `green` | 這一輪結束 |

**任一步出問題，照 8.1 回滾。** 不要在某個階段上直接手改規則「修一下」。

驗證指令共用的變數。**一律從 gateway 外面打**：VS 不綁 `mesh`，叢集內呼叫不套用路由規則（6.1）。

```bash
URL="https://myapp.example.com/gui_epmmFormQuery/"
hdr() { curl -sSi "$@" | grep -iE '^(x-app-track|set-cookie):'; }
```

每次 push 之後先確認 pipeline 的 apply 成功、`curl` 看到的是新規則（設定推到 gateway 需要一點時間），
再開始驗證或計時。

### 5.1 休息狀態：部署新版到 `green`

前置：`30-virtualservice.yaml` 是休息狀態且 `default` 指向 `blue`。這時 `green` 接不到 gateway 流量，
改它不影響使用者。**`green` 上原本是上一版**：這一步一做，就不能再靠改 VS 退回上一版了。

1. `release/21-deployment-green.yaml` 的 `image` 改成 `1.3.0`。
2. `release/11-configmap-green.yaml`：從目前正式色（`blue`）的 `data` 出發，通常不用改。
   這一版需要兩色設定不同時（3.5.1 允許的 key），validate.sh 的檢查 [8] 目前要求兩份逐字相同 ——
   要在同一個 commit 把那條斷言改寫成「只有那幾個 key 可以不同」。**不要為了通過檢查去改正式色的 ConfigMap**，
   那會滾動重啟正在服務的 pod。
3. 重算 hash、跑閘門、commit。**ConfigMap 與 Deployment 的改動必須在同一個 commit**（2.2）。

```bash
bash ../scripts/sync-config-hash.sh
bash ../scripts/validate.sh
git diff --stat                      # 只應該有 green 的檔案
git commit -am "release: pmc-epmmformquerygui 1.3.0 部署到 green（VS 不動）"
git push
```

```bash
kubectl -n ea-pmc rollout status deploy/pmc-epmmformquerygui-green
kubectl -n ea-pmc get pod -l version=green \
  -o custom-columns='NAME:.metadata.name,IMAGE:.spec.containers[?(@.name=="app")].image'
hdr "$URL"                           # x-app-track: blue（流量沒有任何改變）
```

**進階段 1 的條件：** `rollout status` 成功、pod 的 image 是 `1.3.0`。探針目前無條件通過（3.6），
所以這只代表 pod 起來了，不代表 app 是好的 —— 那要靠階段 1。
部署與改 VS **分成兩次發布**：apply 不會等 pod Ready（第 2 章）。

### 5.2 階段 1：人工驗證

把 `30-virtualservice.yaml` 換成 3.4「階段 1」範本。相對於休息狀態，是在 `primary` 前面加兩條規則：

- `to-green`：`?track=green` → `green`，並用 `headers.response.add` 發 `epmm-track=green`
- `pin-green`：cookie `epmm-track=green` → `green`

`primary`、`default` 不動（仍指向 `blue`）。

```bash
bash ../scripts/validate.sh
git commit -am "release: 1.3.0 階段 1（?track=green 人工驗證）"
git push
```

```bash
hdr "$URL"                                   # x-app-track: blue，沒有 epmm-track
hdr "$URL?track=green"                       # x-app-track: green ＋ set-cookie: epmm-track=green; ...
hdr -H "Cookie: epmm-track=green" "$URL"     # x-app-track: green，不會再發 epmm-track
```

app 自己有發 cookie 的回應上（例如開始登入的那個 302），app 的 `set-cookie` 與 `epmm-track` 那一行要
**各自完整**；只剩 `epmm-track` 就是被寫成了 `set`（3.4），立刻回滾。

測試人員開 `https://myapp.example.com/gui_epmmFormQuery/?track=green`，**走完一次完整登入**
（callback 不帶 `?track`，靠 `pin-green` 留在新色），再驗功能。F12 的 XHR／JS 回應都應該是
`x-app-track: green`。新版前端打的是**正式**的外部 API
（第 10 章第 8 項），測試時的寫入是真的寫入。要回到舊版就清掉 `epmm-track` cookie。

**進階段 2 的條件：** 驗證人員簽核；登入、登出、主要功能正常；`green` 的 log 沒有新的錯誤。
簽核不通過 → 8.1。

### 5.3 階段 2：權重放量

換成 3.4「階段 2」範本。相對於階段 1：加 `pin-blue`（排在 `split` 之前），`primary` 換成 `split`
（`blue` 90／`green` 10，兩個 destination 各自發自己那色的 cookie），`default` 仍指向 `blue`。

```bash
bash ../scripts/validate.sh
git commit -am "release: 1.3.0 階段 2（green 10%）"
git push
```

```bash
# 不帶 cookie：多打幾次，比例大致符合權重，而且每一次 x-app-track 與 epmm-track 是同一色
for i in $(seq 1 20); do hdr "$URL" | grep -iE '^x-app-track|epmm-track=' | tr -d '\r' | paste -sd' ' -; done
hdr -H "Cookie: epmm-track=blue" "$URL"      # 一定是 blue，不發新的 epmm-track
hdr -H "Cookie: epmm-track=green" "$URL"     # 一定是 green
```

放量 ＝ 改 `split` 的兩個 `weight`（加起來 100），**每改一次一個 commit**
（`release: 1.3.0 階段 2（green 50%）`），改完重跑上面的驗證。

進階段 2 的那一刻，瀏覽器裡沒有 `epmm-track` 的已登入使用者可能換色一次（要重新登入）——
這是 3.4 記載的殘餘風險，發布公告時要先講。

**下一次放量／進階段 2.9 的條件：** 在目前的比例觀察到足夠的流量，且 `green` 的錯誤率跟 `blue` 同數量級：

```
sum(rate(istio_requests_total{destination_version="green",response_code=~"5.."}[5m]))
  / sum(rate(istio_requests_total{destination_version="green"}[5m]))
```

### 5.4 階段 2.9：排空

換成 3.4「階段 2.9」範本。跟階段 2 只差 `split` 的權重：`blue` 0、`green` 100。**`pin-blue` 要留著**，
`default` 仍指向 `blue`。

```bash
bash ../scripts/validate.sh
git commit -am "release: 1.3.0 階段 2.9（排空 blue）"
git push
```

```bash
hdr "$URL"                                   # x-app-track: green ＋ epmm-track=green（多打幾次都一樣）
hdr -H "Cookie: epmm-track=blue" "$URL"      # x-app-track: blue —— pin-blue 還在
date                                         # 記下確認規則生效的時間，從這裡起算
```

**進階段 3 的條件：** 從 2.9 套用到叢集起**至少 28800 秒**（＝ `Max-Age` ＝ session timeout 8h，理由見 3.4）。
用 `sum(rate(istio_requests_total{destination_version="blue"}[10m]))` 輔助判斷還有沒有人在舊色，
但指標歸零**不能**用來縮短等待：沒在操作的使用者 session 還活著。

### 5.5 階段 3：完成

換成 3.4「休息」範本，但**指向新色**：`primary` 與 `default` 的 `subset`、`primary` 的 `x-app-track`
都改成 `green`。`to-*`、`pin-*`、`split` 全部拿掉。

```bash
bash ../scripts/validate.sh
git commit -am "release: 1.3.0 階段 3（green 成為正式色）"
git push
```

```bash
hdr "$URL"                                   # x-app-track: green，沒有 epmm-track
hdr -H "Cookie: epmm-track=blue" "$URL"      # x-app-track: green —— 舊 cookie 沒有規則認得
hdr "$URL?track=blue"                        # x-app-track: green —— 沒有退回舊色的入口
```

仍帶著舊色 session 的少數人（3.4 的殘餘風險）在這一步要重新登入一次。

### 5.6 舊色保留到下一輪

**`blue` 的 Deployment 與 ConfigMap 原封不動留著**，`replicas` 不改（3.7）。它跑著 `1.2.3`，是這一版的回滾目標：
出問題只要把 VS 改回去（8.1），不用等任何 pod 啟動。下一次發布部署到它身上時，這個回滾目標才消失。

### 5.7 下一輪：角色對調

下一版（例如 `1.4.0`）從「休息、正式色 `green`」開始，部署到上一輪的舊色 `blue`。5.1～5.5 與 3.4 的範本
**顏色整組互換**：

| 要換的地方 | 本章寫的 | 下一輪 |
|---|---|---|
| 部署的檔案 | `11-configmap-green.yaml`、`21-deployment-green.yaml` | `10-configmap-blue.yaml`、`20-deployment-blue.yaml` |
| 規則名稱 | `to-green`、`pin-green`、`pin-blue` | `to-blue`、`pin-blue`、`pin-green` |
| 參數與 cookie | `?track=green`、`epmm-track=green` | `?track=blue`、`epmm-track=blue` |
| `split` | `blue` 90 → 0／`green` 10 → 100 | `green` 90 → 0／`blue` 10 → 100 |
| 各條規則的 `subset`、`x-app-track`、`Set-Cookie`、cookie regex | 依 3.4 範本 | `blue` ↔ `green` 全部互換 |
| `default`（階段 1～2.9） | `blue` | `green` |

規則名稱、`subset`、cookie 之間換得不一致，validate.sh 的檢查 [17] 會在 commit 前擋下。**有兩件事它擋不住，
要自己確認：**

- **這一版部署在哪一色它不知道。** 進階段 1 前確認 `to-<色>` 的顏色就是 5.1 改過 image 的那一色。
- **`split` 的權重方向。** 權重忘了互換時，想寫的 2.9 會變成「舊色 100／新色 0」，那仍是合法的階段 2，
  validate.sh 照樣 PASS；照著等 28800 秒再進階段 3，等於沒放量、沒排空就把所有人一次換到新版。
  每次 push 之後跑 5.3／5.4 的 curl（顏色同樣互換）：階段 2.9 不帶 cookie 的請求**每一次都要是新色**
  （下一輪是 `blue`），不是就不要開始計時。

---

## 6. 測試與驗收

### 6.1 第 ① 層：路由還活著嗎（不需要真人）

```bash
URL="https://myapp.example.com/gui_epmmFormQuery/"

echo "--- 1. 不帶 cookie → 休息狀態下是正式色（目前 blue）---"
curl -sS -o /dev/null -D - "$URL" | grep -i 'x-app-track'

echo "--- 2. 手動帶 cookie → 階段 1～2.9 是那一色；休息狀態下仍是正式色 ---"
curl -sS -o /dev/null -D - -H "Cookie: epmm-track=green" "$URL" | grep -i 'x-app-track'

echo "--- 3. index.html 必須每次回源 ---"
curl -sS -o /dev/null -D - "$URL" | grep -iE 'cache-control|etag'
#   期望：Cache-Control: no-cache（不是 no-store，也不是 max-age=...）
#         有 ETag，沒有 Last-Modified
```

**不要從 cluster 內部（`kubectl run curl ... http://pmc-epmmformquerygui-svc:8080/...`）測路由。**
3.4 的 VirtualService 不綁 `mesh`，內部呼叫本來就不套用這裡的路由規則；附錄 B.3 的
AuthorizationPolicy 落地之後，大多數內部呼叫還會被 403（在 `ea-pmc` 用 SA `default` 跑的
curl pod 跟 gateway 同身分、會被放行，但一樣不套用 VS 路由）。那個測法拿到的結果跟分軌是否正常無關。

各階段完整的預期值在第 5 章。`x-app-track` 是 VS 貼的顏色（app 的 ping／UserInfo 回的 `track` 兩色都是
`stable`，分不出顏色）。完全沒有 header、或階段 1 之後帶 cookie 仍是正式色，最可能的三個原因：

1. VirtualService 的 `gateways` 沒有列到請求實際進來的那個 gateway，或 `hosts` 沒有對上 `URL` 的 host
2. Service 的 port 沒有 `name: http` / `appProtocol: http`（Istio 用 L4 處理，L7 的 cookie 比對失效）
3. `pin-<色>` 規則不在預期的順序（3.4），或它的 `uri.prefix` 跟 `URL` 的路徑對不上

### 6.2 第 ② 層：BFF 決策正常嗎

> **⚠ 舊的 pilot 名單流程（3.8 已停用），尚未改寫，不要照著做。**

```bash
# 名單讀到了嗎（兩軌都要看：stable 發 cookie、canary 趕人）
kubectl -n ea-pmc logs deploy/pmc-epmmformquerygui-blue -c app | grep 'roster reloaded'
kubectl -n ea-pmc logs deploy/pmc-epmmformquerygui-green -c app | grep 'roster reloaded'
#   canary pilot roster reloaded: 3 user(s)

# 三種離開 canary 的路徑共用同一個 log prefix，一次抓完
kubectl -n ea-pmc logs -l app=pmc-epmmformquerygui -c app | grep 'canary EVICT_TO_STABLE'
#   每一行都帶 user= 與 cause=
#     cause=master-switch-off  → 收工，會一次全部出現（正常）
#     cause=roster-removal     → 個別移除（正常）
#     cause=self-service       → 使用者自己按逃生門。【一批同時出現代表有人在逃】

# 主開關的實際值
kubectl -n ea-pmc get deploy pmc-epmmformquerygui-green \
  -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="APP_CANARY_ENABLED")].value}'; echo
```

### 6.3 第 ③ 層：設定真的載進去了嗎

**這是新增的一層，而且是上線前最該做的一項。**

```bash
# 用 pilot 帳號登入後（actuator 的 env 需要授權），比對關鍵 key
POD=$(kubectl -n ea-pmc get pod -l version=blue -o name | head -1)
kubectl -n ea-pmc exec $POD -c app -- sh -c '
  wget -qO- http://localhost:8080/gui_epmmFormQuery/actuator/health; echo'

# 更直接：確認 ConfigMap 真的掛到了，而且是你以為的那一份
kubectl -n ea-pmc get deploy pmc-epmmformquerygui-blue \
  -o jsonpath='{.spec.template.spec.volumes[?(@.name=="config")].configMap.name}'; echo
kubectl -n ea-pmc exec $POD -c app -- head -5 /app/config/application.yml

# config-hash 有沒有跟 ConfigMap 對上（過期的 hash 不會報錯，只會不重啟）
kubectl -n ea-pmc get cm pmc-epmmformquery-config-blue -o jsonpath='{.data.application\.yml}' \
  | sha256sum | cut -c1-8
kubectl -n ea-pmc get deploy pmc-epmmformquerygui-blue \
  -o jsonpath='{.spec.template.metadata.annotations.config-hash}'; echo
#   兩個值必須相同
```

### 6.4 第 ④ 層：靜態檔真的是那一軌的嗎

> **⚠ 舊的 pilot 名單流程（3.8 已停用），尚未改寫，不要照著做。**

```bash
URL="https://myapp.example.com/gui_epmmFormQuery/web/"

# 兩軌的 index.html ETag 應該不同（前端有改的話）
curl -sS -o /dev/null -D - "$URL" | grep -i etag
curl -sS -o /dev/null -D - -H "Cookie: canary=always" "$URL" | grep -i etag
```

> **兩邊 ETag 一樣不一定是壞掉。** 如果這一版只改後端 Java，`index.html` 一個 byte 都沒變，
> 兩邊本來就該一樣，而且瀏覽器繼續用快取那份**是正確行為**。
> 測試時請用**前端真的有改動**的 canary 版本。

### 6.5 端對端驗收（要一個 pilot 帳號）

> **⚠ 舊的 pilot 名單流程（3.8 已停用），尚未改寫，不要照著做。**

| # | 步驟 | 預期 |
|---|---|---|
| 1 | 把測試帳號加進名單 → apply → 等 90 秒 | log 出現 `roster reloaded: N user(s)` |
| 2 | 用該帳號登入 | 自動多一次跳轉，最後停在首頁 |
| 3 | F12 → Application → Cookies | 有 `canary=always`，**Path 是 `/gui_epmmFormQuery`** |
| 4 | F12 → Network → 第一個請求的 Response Headers | `x-app-track: green` |
| 5 | 確認畫面是**新版** GUI | 不是舊版 |
| 6 | 開啟一個會打外部 API 的頁面 | 沒有 CORS 錯誤、沒有 CSP 違規（見附錄 A） |
| 7 | 從名單移除 → apply → 等 90 秒 → 點任一連結 | 自動回 stable，cookie 消失 |
| 8 | 確認畫面變回**舊版**，而且沒有 404 / 白畫面 | ← 混版問題的實測 |
| 9 | 直接開 `/gui_epmmFormQuery/canary/leave` | 302 回首頁，cookie 消失（逃生門，登出狀態也要能用） |

> **第 7、8、9 項比第 2–5 項更重要。** 那是出事時要靠的路徑，
> 而正向流程壞掉會有人立刻回報，關閉流程壞掉沒有人會發現。

---

## 7. 例行維運

> **⚠ 舊的 pilot 名單流程（3.8 已停用），尚未改寫，不要照著做。**

### 7.1 pilot 名單維護（最常做的事）

```
改 track-a/runtime/05-configmap-canary-pilot.yaml
  → commit
  → kubectl apply -f track-a/runtime/
  → 等 ≤ 90 秒（kubelet 同步 ≤60s + app reload 30s）
```

**不需要重啟任何 pod，不影響正式流量。**

| 動作 | 什麼時候生效 |
|---|---|
| **加入**一個人 | 他**下次登入**時（已登入的要先登出） |
| **移除**一個人 | 他**下一次頁面導航**時自動被送回 stable（不用他配合） |

名單一行一個 Keycloak 的 `preferred_username`（登入時打的帳號名），**不是** OIDC 的 `sub`。
確認真的讀到了：

```bash
kubectl -n ea-pmc logs deploy/pmc-epmmformquerygui-blue -c app | grep 'roster reloaded'
```

> 讀不到檔案 = **空名單**（沒有人進 canary），不是「全部都是」。這是刻意的 fail-safe。

### 7.2 要盯的訊號

| 訊號 | 指令 / 查詢 | 正常值 |
|---|---|---|
| canary 的錯誤率 | `sum(rate(istio_requests_total{destination_version="green",response_code=~"5.."}[5m])) / sum(rate(istio_requests_total{destination_version="green"}[5m]))` | 跟 stable 同數量級 |
| canary 的流量 | `sum(rate(istio_requests_total{destination_version="green"}[5m]))` | > 0 才代表真的有人在驗 |
| **503 UH** | `sum(rate(istio_requests_total{destination_version="green",response_code="503"}[5m]))` | **必須是 0**。> 0 代表有人被卡在沒有 endpoint 的 subset |
| 名單大小 | `grep 'roster reloaded'` | 跟你以為的人數一致，**兩軌都要看** |
| 自助逃生 | `grep 'cause=self-service'` | 零星是正常，**一批同時出現代表有人在逃** |

---

## 8. 回滾

### 8.1 任一階段回滾：`git revert` 回到「休息」並指向舊正式色

回滾**只改 VS**。兩色的 Deployment 與 ConfigMap 都不動：舊正式色一直在跑，不用等任何 pod 啟動。
下文沿用第 5 章的假設（舊正式色 `blue`、新色 `green`），指令在 `canary-manual/` 底下執行。

| 現在在哪裡 | 要 revert 的 commit |
|---|---|
| 5.1 剛部署完（VS 沒動過） | 不用 —— 流量本來就全在 `blue`。要撤掉新版見 8.4 |
| 階段 1 | 階段 1 |
| 階段 2（含多次放量） | 階段 1 與每一個階段 2 commit |
| 階段 2.9 | 階段 1、2、2.9 |
| 階段 3（下一輪部署之前） | 階段 1、2、2.9、3 |

**要把這一輪改過 VS 的 commit 全部 revert**，只 revert 最後一個只會退回上一個階段（例如從階段 3 退回 2.9，
正式流量仍在 `green`）。

```bash
VS=track-a/release/30-virtualservice.yaml
git log --oneline -- $VS                        # 找出這一輪的階段 commit
DEPLOY=<5.1 部署新版那個 commit>
git revert --no-commit <最新的階段 commit> <...> <階段 1 的 commit>    # 由新到舊
git diff --cached $DEPLOY -- $VS                # 必須沒有任何輸出：VS 回到部署當下的休息狀態
git diff --cached --stat                        # 只有 30-virtualservice.yaml
bash ../scripts/validate.sh
git commit -m "rollback: 1.3.0 VS 回到休息（blue）"
git push                                        # 重跑 pipeline 的 apply
```

驗證（`URL` 與 `hdr` 見第 5 章開頭）：

```bash
hdr "$URL"                                      # x-app-track: blue，沒有 epmm-track
hdr -H "Cookie: epmm-track=green" "$URL"        # x-app-track: blue
hdr "$URL?track=green"                          # x-app-track: blue
```

- 舊的 `epmm-track` cookie 沒有任何規則比對，自然失效，不用叫使用者清。
- 原本在 `green` 上的人會重新登入一次（session 在 pod 記憶體）。
- `green` 上的問題版本留著沒有流量，可以慢慢查。修好之後從 5.1 重新開始。
- **回滾後 8 小時內重新進階段 1／2 時**，還帶著上一次 `epmm-track=green` 的瀏覽器會直接被 `pin-green`
  送進新的 `green`。不能接受的話，等 `Max-Age` 過了再開始。

**回滾目標只保留到下一輪發布。** 下一版一部署到 `blue`（5.1），`blue` 上就不再是 `1.2.3`。

### 8.2 為什麼 `replicas: 0` 是 outage 不是不方便

```
帶著 epmm-track=green 的人（或分流中被 split 送到 green 的人）
  → VS 仍然把請求送進 subset: green
  → 沒有 endpoint
  → 503（access log 的 response_flags = UH）
  → cookie 到期前（8 小時）每個請求都一樣
```

在休息狀態把閒置色縮到 0 不會立刻有症狀，但回滾目標就沒了：8.1 一套用，全部流量打到沒有 pod 的
subset。兩色的 `replicas` 固定相等且 ≥ 2（3.7），validate.sh 的檢查 [13b] 會擋。
要讓某一色沒有流量，改 VS，不要動 Deployment。

### 8.3 【絕對不要做】

| 動作 | 為什麼 |
|---|---|
| **`kubectl rollout undo`（禁止）** | 固定名稱的 ConfigMap 是可變的（2.2）。undo 還原 pod template（含舊的 `config-hash`），但 ConfigMap 內容已經是新的 → pod 用**舊 annotation** 重啟卻掛到**新設定**。沒有錯誤訊息 |
| **把任何一色的 `replicas` 設成 0** | 見 8.2 |
| **把 ConfigMap 與 Deployment 拆成兩個 commit** | `git revert` 只還原一半，另一半留在新版 |
| **手動 `kubectl edit` ConfigMap 或 VirtualService** | 下次 apply 會把改動蓋掉。ConfigMap 另外還有 `config-hash` 不變 → 不重啟 → 以為改了但沒生效 |
| **跳過階段 2.9 或沒等滿就進階段 3** | 還帶著舊色 session 的人下一個請求就換色，等於被登出 |
| **階段 2／2.9 拿掉任何一條 `pin-*`** | 帶著那顆 cookie 的人回到 `split` 重新分色（3.4） |
| **要回滾的時候重新部署舊色** | 舊正式色本來就在跑舊版，改 VS 就好；動它的 Deployment 反而滾動重啟了回滾目標 |
| **拿掉 DR 的 `consistentHash`（或在某個 subset 覆寫 `loadBalancer`）** | 每色 2 個 pod，in-flight OAuth2 `state` 在 pod 記憶體，使用者會拿到 `authorization_request_not_found` |

### 8.4 撤掉部署 commit（還原閒置色的 image 與設定）

回滾流量用 8.1 就夠了。只有想讓閒置色也回到舊版時才做這一步，而且**要在 VS 已經是休息狀態、
指向另一色之後**：

```bash
git log --oneline -- track-a/release/
git revert <5.1 部署新版的 commit>     # ConfigMap 與 Deployment 一起還原
bash ../scripts/validate.sh            # 沒過就不要 push
git push                               # 重跑 pipeline apply

# 驗證 image 與 ConfigMap 一起回去了
kubectl -n ea-pmc get deploy pmc-epmmformquerygui-green \
  -o custom-columns='IMAGE:.spec.template.spec.containers[0].image,HASH:.spec.template.metadata.annotations.config-hash'
kubectl -n ea-pmc get cm pmc-epmmformquery-config-green -o jsonpath='{.data.application\.yml}' \
  | sha256sum | cut -c1-8
```

**兩個 hash 相同才算還原成功。** 不同就代表 apply 沒跑完，或有人手動改過 ConfigMap。

---

## 9. Troubleshoot

### 9.1 症狀對照表

| 症狀 | 層 | 最可能的原因 | 先跑什麼 |
|---|---|---|---|
| pod `CrashLoopBackOff` | ③ | `SPRING_CONFIG_LOCATION` 路徑錯 / ConfigMap 缺 `issuer-uri` 或 `app.post-logout-redirect-uri` | `kubectl logs --previous` 看啟動例外，對照 3.1 |
| pod 卡 `ContainerCreating` | ③ | ConfigMap 不存在（名字打錯，或 apply 順序反了） | `kubectl describe pod` 看 Events |
| 探針全綠但 app 是壞的 | ③ | 探針打到需要認證的路徑，回 302，kubelet 當成功 | 見 3.6 的警告；`curl -o /dev/null -D - <probe path>` 看實際 status |
| 大量 503，`response_flags=UH` | ① | subset 沒有 endpoint（`replicas: 0`、label 對不上） | `kubectl get endpoints`、`istioctl proxy-config endpoint` |
| 503，`response_flags=NC` | ① | VirtualService 的 `subset` 名稱打錯，或 DR 的 `host` 跟 VS 對不上 | `istioctl proxy-config cluster` |
| 帶了 cookie 還是進 stable | ① | ①VS 的 `gateways`／`hosts` 對不上請求進來的 gateway 與 host ②Service port 缺 `name`/`appProtocol` ③cookie 規則不在第一條，或 `uri.prefix` 對不上路徑 | 6.1 的三項檢查 |
| 內部呼叫打得到 BFF（沒被 403），而且隨機落在 stable／canary | ① | VS 刻意不綁 `mesh`（3.4），內部呼叫本來就不分軌；擋它的是附錄 B.3 的 AuthorizationPolicy —— 它沒套用或 selector 對不上 | `kubectl -n ea-pmc get authorizationpolicy`；**不要**把 `mesh` 加回 VS（3.4） |
| 在名單裡卻進不了 canary | ② | 名單沒讀到 / 用了 `sub` 而不是 `preferred_username` / 使用者沒重新登入 | `grep 'roster reloaded'` |
| pilot 使用者被踢來踢去 | ② | 兩軌讀到的名單不一致（reload 時間差） | 等 90 秒；仍如此就確認兩個 Deployment 都掛了 `canary-pilot` volume |
| 剛登入完又被要求登入 | ② | 跨軌切換會重新認證一次；那一刻 Keycloak SSO session 剛好過期 | 重登即可，非故障 |
| 使用者偶發被登出 | ① | pod 數量剛變動（滾動更新／drain），或親和 cookie 沒生效 | `kubectl get deploy -o wide`；檢查 DR 的 `consistentHash` |
| 白畫面 / 404 靜態檔 | ④ | `index.html` 被快取，配到另一軌的 asset | 6.4 的 ETag 比對；確認 `Cache-Control: no-cache` 且**沒有** `Last-Modified` |
| 功能詭異但不 404 | ④ | 靜默混版（拿到另一軌的 JS） | 硬重整（Ctrl+Shift+R）能好 → 就是快取問題 |
| Console 出現 CORS 錯誤 | — | 外部服務沒回 `Access-Control-Allow-Origin`，或 preflight 沒過 | 見附錄 A |
| Console 出現 CSP 違規 | — | `connect-src 'self'` 擋掉外部呼叫 | 見附錄 A |
| 登出後落到 404 頁 | — | `ExternalPageController` 的前綴漂移，見第 10 章 | — |

### 9.2 混版的三種樣子（第 ④ 層專章）

| 樣子 | 症狀 | 好認嗎 |
|---|---|---|
| **404 混版** | 白畫面，Network 一片紅 | 好認，使用者會立刻說「整個壞掉」 |
| **靜默混版** | 功能怪、錯誤散落各處，沒有 404 | **極難**。使用者回報的是「看起來像新版 bug、實際上不存在」的問題 |
| **304 混版** | 切回 stable 之後仍在跑 canary 的 bytes | **最難**。這正是 `setUseLastModified(false)` 要擋的 —— canary image 永遠比 stable 新，`Last-Modified` 的比對會回答錯的問題 |

> 現行 `WebAppConfig` 用 `noCache()` + `ContentHashEtagGenerator` + `setUseLastModified(false)`
> 已經把這三種都處理掉了。**那三個設定是一組，不能只留其中一個。**
> 另外 `ResourceHttpRequestHandler` 用 `response.setHeader()` 寫 Cache-Control，
> 會**覆蓋** filter 先前設的值 —— 所以絕對不要另外加一個設快取 header 的 filter，
> 那個 filter 會安靜地什麼都不做。

---

## 10. 已知限制與陷阱

| # | 限制 | 影響 | 現況 |
|---|---|---|---|
| 1 | **發 cookie 的程式跑在 stable 的每一次登入上** | 「零風險」只成立在路由層，不成立在程式層 | 全段 try/catch，任何例外一律放行。這段程式的品質標準要比業務程式高一級 |
| 2 | **session 在 pod 記憶體** | 滾動更新／drain 讓 pod 數量變動時，部分使用者要重登一次 | 已知代價；靠 DR `consistentHash` 降低（3.3） |
| 3 | **跨軌切換一定會多一次 Keycloak 往返** | 使用者被切過去時看到一次跳轉 | 設計如此，不是故障 |
| 4 | **cookie 不是 HttpOnly** | 任何人可以手動種 cookie 進 canary | 刻意的 —— 保留 bookmarklet 當備援。**真正把關的是 `CanaryEvictionFilter`**，非名單使用者一認證就被趕走。不要當成簡化把那個 filter 拿掉 |
| 5 | **`x-app-track` 只證明 pod，不證明 bytes** | header 對了畫面仍可能是舊的（快取） | 要同時看 ETag，見 6.4 |
| 6 | **兩軌共用 localStorage / IndexedDB** | canary 寫了新格式 → 使用者切回 stable → 舊版讀到不認識的結構而壞掉。**事後極難聯想**，因為那時 canary 已經下線 | canary 的 storage key 要加版本前綴 |
| 7 | **Service Worker 會讓整套 cookie 路由失效** | 症狀是畫面一直是舊版但 `x-app-track: green` | 目前確認沒有註冊 SW。**日後若加 PWA 必須重驗** |
| 8 | **外部 API 不在 canary 的涵蓋範圍內** | pilot 使用者拿 canary 的前端打**正式**的外部 API | 見附錄 A |
| 9 | **探針目前無條件通過** | app 壞掉偵測不到 | 見 3.6，等後端補 permitAll |
| 10 | **`ExternalPageController` 前綴漂移** | controller 在 `/page/**`，但 permitAll、`accessDeniedPage`、`post-logout-redirect-uri` 都指向 `/gui_epmmFormQuery/page/**` → **登出落地頁與拒絕存取頁 404** | 後端待修 |
| 11 | **Track B（Argo Rollouts）沒有跟上** | `20-rollout.yaml` 沒有 `APP_TRACK` / `APP_CANARY_ENABLED` / 名單掛載，`10-configmap` 還被截斷 | 自動分流在 Track B 跑不起來。**要嘛補齊，要嘛把 track-b 標成不維護** |
| 12 | **`README.md` 仍在教 `replicas: 0`；`scripts/canary.sh` 的 `deploy` / `cleanup` 仍假設版本化 ConfigMap** | 照著做就會製造 8.2 的 outage；deploy/cleanup 對不上固定名稱的 `-blue`／`-green` ConfigMap | 兩者都掛「已被取代」橫幅。canary.sh 的 `promote` / `rollback` / `undo` 已停用（只印原因並 exit 1，validate.sh 檢查 [15]）；`deploy` / `cleanup` 待完整改寫，在那之前不要用 |
| 13 | **死掉的設定** | `app.cors.*`（沒有程式讀）、`app.test-endpoints.enabled`（沒有程式讀）、`app.silent-auth.enabled`（沒有程式讀）、`/gui_epmmFormQuery/rs/gui/ping`（permitAll 但沒有 controller） | 出事時會有人去改它們然後往錯方向查 |

---

## 附錄 A：CORS / CSP / React 直接打外部 service

前提：這支 app 是 **BFF（server-side `oauth2Login`）**。瀏覽器裡只有三顆 cookie
（`__Host-JSESSIONID`、`ea_login_hint`、`XSRF-TOKEN`，pilot 期間多一顆 `canary`），
**沒有任何一顆是 token**。React SPA 被打包進 jar，由 Spring 從
`/gui_epmmFormQuery/web/**` 供應 —— 跟後端**同源**。

### A.1 CORS

**BFF 這側刻意沒有 CORS 設定。** `SecurityConfig.java:165` 只有一行註解：

```java
// No .cors(): the SPA is same-origin by design (BFF) — credentialed
// cross-origin access was review finding F4.
```

而且有測試守著（`SecuritySmokeTest.crossOriginRequestGetsNoCorsGrant`）。

> **`app.cors.*` 是死設定。** 舊 ConfigMap 裡那塊 `allowed-origins` / `allowed-methods` /
> `allow-credentials` / `max-age`，後端**沒有任何一行程式讀它**。
> 這比沒寫更糟：出 CORS 問題時一定有人來改這幾行，改完什麼都不會變，
> 然後往錯的方向查半天。已經在第 3.5 節刪掉了。

**React 用 axios 打不同 origin 的外部 service 時：**

| 問題 | 誰負責 | 你要做什麼 |
|---|---|---|
| `Access-Control-Allow-Origin` | **對方的伺服器** | 請對方回你的 origin。你不帶 credentials，所以對方可以用 `*` |
| **preflight（`OPTIONS`）** | 對方 | 只要 axios 帶 `Content-Type: application/json` 或自訂 header（例如 `X-API-Key`），瀏覽器就會**先送 `OPTIONS`**。對方必須回 `204` + `Access-Control-Allow-Headers` 列出那些 header。**這是最常見的失敗點** |
| `withCredentials` | 你 | **不要開**。開了對方就不能用 `*`，而且你也沒有東西要送 —— 外部服務用的是 API key，不是你的 session |

驗證對方有沒有開好：

```bash
# 模擬 preflight
curl -i -X OPTIONS "https://api.other.example.com/v1/things" \
  -H "Origin: https://myapp.example.com" \
  -H "Access-Control-Request-Method: POST" \
  -H "Access-Control-Request-Headers: content-type,x-api-key"
# 期望 204 + Access-Control-Allow-Origin + Access-Control-Allow-Headers 涵蓋上面兩個
```

> **API key 放在前端等於公開。** 任何人 F12 就拿得到。
> 如果那把 key 有配額、計費或寫入權限，這是實質的暴露，不只是理論問題。

### A.2 CSP

政策定義在 `app.security.csp-policy`：

```
default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline';
img-src 'self' data:; font-src 'self' data:; connect-src 'self';
frame-ancestors 'none'; base-uri 'self'; form-action 'self'
```

**今天的實際狀態有三件事要知道：**

1. **`csp-report-only: true`** → 只送 `Content-Security-Policy-Report-Only`，不擋任何東西。
2. **政策裡沒有 `report-uri` / `report-to`** → report-only **兩件事都沒做**：不擋、也不收。
   你不會事先看到違規，直到有人把它切成 enforce 的那一刻。
3. **舊 ConfigMap 根本沒有 `csp-policy` 這個 key**，加上 `SPRING_CONFIG_LOCATION` 是 replace 語意
   → `@Value("${app.security.csp-policy:}")` 拿到空字串 → **連 Report-Only 的 header 都不會送**。
   也就是說，**你現在其實完全沒有 CSP**。第 3.5 節已經把 key 補回去。

**切成 enforce 的那一刻會發生什麼：**

```
Refused to connect to 'https://api.other.example.com/v1/things'
because it violates the following Content Security Policy directive: "connect-src 'self'"
```

`connect-src 'self'` 會擋掉每一個打外部 origin 的 `fetch` / `XHR` / WebSocket。
若外部還供圖片或字型，`img-src` / `font-src` 也要一起開。

**要繼續直接打外部的話，政策改成：**

```yaml
        csp-policy: >-
          default-src 'self';
          script-src 'self';
          style-src 'self' 'unsafe-inline';
          img-src 'self' data:;
          font-src 'self' data:;
          connect-src 'self' https://api.other.example.com;
          frame-ancestors 'none'; base-uri 'self'; form-action 'self'
```

**切 enforce 的順序（不要跳）：**

1. 先加 `report-uri`（或至少要求 pilot 使用者回報 Console 的紅字）
2. 維持 `csp-report-only: true` 跑完一整個 pilot 週期，把所有頁面都點過
3. Console 完全乾淨之後，才 `csp-report-only: false`
4. **先在 canary 那份 ConfigMap 切 enforce，stable 維持 report-only** —— 這是拆兩份之後才做得到的

其他兩個小缺口：

- `frame-ancestors 'none'` 目前是 report-only，實際擋點擊劫持的是 Spring 預設的 `X-Frame-Options: DENY`。
- **沒有 `Referrer-Policy`**（Spring Security 預設不送）。建議補 `strict-origin-when-cross-origin`，
  否則使用者從你的頁面點到外部連結時，完整 URL（含 query）會出現在對方的 Referer。

### A.3 前端直接打外部 service 對 canary 的影響

**這才是這一節跟 canary 真正相關的部分。**

`canary=always` 這顆 cookie 是 `Path=/gui_epmmFormQuery` + `SameSite=Lax`。
**跨 origin 的 XHR 完全不會帶上它**（Lax 只允許 top-level 導航）。所以：

```
pilot 使用者的瀏覽器
  ├── /gui_epmmFormQuery/** ──── 帶 canary cookie ──▶ canary pod（新版前端）
  └── https://api.other...  ──── 不帶任何 cookie ───▶ 【正式】的外部 API
```

三個後果：

| # | 後果 |
|---|---|
| 1 | **pilot run 驗的是一個從未存在過的組合**：新版前端 + 正式外部 API。如果這次改版前後端契約有連動，簽核通過的東西上線後才第一次真的組在一起 |
| 2 | **外部服務無法跟著你的 Deployment 一起回滾。** `git revert` 只還原你的 image 與 ConfigMap |
| 3 | **兩軌的前端打同一個外部端點**，所以你無法在 canary 期間驗外部 API 的新版本 |

**短期補救（不改架構）：**

- 把「外部 API 在整個 canary 期間必須向後相容」寫進 `pilot-run-guide.md` 的檢查清單
- 端對端驗收加一項（第 6.5 節第 6 項）：pilot 使用者要實際開啟會打外部 API 的頁面，
  確認 Console 沒有 CORS 或 CSP 紅字
- 若這一版有動到外部 API 契約，**這套 canary 不足以驗它** —— 要另外安排

**根本解（PRD 階段 4）：把外部呼叫收回 BFF。**

後端已經有 `DownstreamApiClient` 與 `ThirdPartyApiClient` 兩個 `WebClient` bean
（會自動掛 `Authorization: Bearer`、走共用的 token refresh），
缺的只是 `/rs/**` 的 controller —— 目前 `/rs/**` **一個 controller 都沒有**，
`/gui_epmmFormQuery/rs/gui/ping` 只是 permitAll 但沒有實作。

補上 proxy endpoint 之後，四個問題一次消失：

| 問題 | 收回 BFF 之後 |
|---|---|
| API key 在瀏覽器公開 | key 只存在 pod 的 env / Secret 裡 |
| 要對方開 CORS + preflight | 同源，沒有 CORS 這回事 |
| CSP `connect-src` 要開洞 | `'self'` 就夠 |
| **canary 打到正式外部 API** | **canary pod 用自己那份 ConfigMap 的 `DOWNSTREAM_API_URL` 指向不同後端** ← 這正是拆兩份 ConfigMap 才做得到的事 |

> 順帶：目前 `thirdPartyWebClient` 重用同一個 `keycloak` registration，
> 也就是把發給自己 API 的 access token 送給外部夥伴（review F18，尚未解決）。
> 收回 BFF 時要一併處理 audience。

---

## 附錄 B：安全基線

Pod 層已經做得很好，**不要動**：

```yaml
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        fsGroup: 1000
        seccompProfile: { type: RuntimeDefault }
      # container 層
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
      automountServiceAccountToken: false
```

以下是**缺的**，按投報比排序。

### B.1 NetworkPolicy（目前完全沒有）

`ea-pmc` 沒有任何 NetworkPolicy，等於 namespace 內外全通。先上 default-deny，再逐條開。

```yaml
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: ea-pmc
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: ea-pmc
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: kube-system }
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-istio-control-plane
  namespace: ea-pmc
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: istio-system }
      ports:
        - { protocol: TCP, port: 15012 }   # xDS
        - { protocol: TCP, port: 15010 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-gateway-to-app
  namespace: ea-pmc
spec:
  podSelector:
    matchLabels: { app: pmc-epmmformquerygui }
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: istio-system }
      ports:
        - { protocol: TCP, port: 8080 }
```

還要一條 egress 允許打 Keycloak 與外部 API（依你們的網段 / egress gateway 寫）。

> **上 default-deny 之前務必先在測試環境跑一輪。** 漏掉 DNS 或 istiod 的規則，
> 症狀是 pod 起得來但什麼都連不上，而且錯誤訊息（DNS timeout）不會指向 NetworkPolicy。

### B.2 Pod Security Standards（namespace 層）

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: ea-pmc
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

> **⚠ 前提：叢集要裝 `istio-cni`。**
> 沒有 istio-cni 的話，sidecar 注入會加一個 `istio-init` initContainer，它需要
> `NET_ADMIN` / `NET_RAW` —— `restricted` 會直接擋掉，**整個 namespace 的 pod 都建不起來**。
>
> 先確認：
> ```bash
> kubectl -n istio-system get daemonset | grep -i cni
> ```
> 沒有的話，先上 `enforce: baseline` + `audit/warn: restricted`，看 audit 的結果再決定。
> 你的 pod spec 本身已經符合 restricted，所以 istio-init 是唯一的阻礙。

### B.3 Istio mTLS 與授權

```yaml
---
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
  namespace: ea-pmc
spec:
  mtls:
    mode: PERMISSIVE     # 先觀察再切 STRICT（見下方）；track-a/base/05-peerauthentication.yaml 寫了切換條件
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: pmc-epmmformquerygui-allow
  namespace: ea-pmc
spec:
  selector:
    matchLabels: { app: pmc-epmmformquerygui }
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/ea-pmc/sa/default"]   # 這個環境的 gateway：ea-pmc、SA default（4.1 第 (5) 項）
```

> 這條 AuthorizationPolicy 擋掉「namespace 內其他 pod 直接呼叫 canary pod IP，
> 繞過 VirtualService 路由規則」的路徑。**先用 `mtls.mode: PERMISSIVE` 觀察一段時間**再切 STRICT，
> 否則沒有 sidecar 的呼叫方會全部斷線。
>
> 這個環境的 gateway 跟 BFF 同在 `ea-pmc`、用 SA `default`，所以「namespace 內其他 pod」
> 只擋得到不是用 `default` 跑的那些：principal 是 SA 的身分，同 namespace 裡沒寫
> `serviceAccountName` 的 pod 都帶 `cluster.local/ns/ea-pmc/sa/default`，跟 gateway 分不出來。
> 實際擋下的是其他 namespace 的呼叫方、以及用 BFF 自己 SA 跑的 pod。要更細就先讓 gateway
> 改用專屬 SA。
>
> `security.istio.io/v1` 需要 Istio ≥ 1.22。舊版用 `security.istio.io/v1beta1`
> （欄位完全相同）。用 `kubectl api-resources | grep security.istio.io` 確認你的叢集支援哪一個。

> **注意：stable 與 canary 共用同一個 ServiceAccount**（刻意的）。
> 這代表 AuthorizationPolicy **無法用 principal 區分兩軌**。
> 目前不需要，但如果哪天要做「只有 stable 能寫 DB」，就得拆成兩個 SA。

---

## 附錄 C：ConfigMap 必備 key 清單

**`SPRING_CONFIG_LOCATION` 是 replace 語意 —— 這裡列的每一個 key，ConfigMap 漏掉就會出事。**
兩份 ConfigMap（stable / canary）都要有。

### C.1 漏掉會讓 pod 起不來

| key | 為什麼 |
|---|---|
| `spring.security.oauth2.client.provider.keycloak.issuer-uri` | 無預設。OAuth2 client 建不起來 |
| `app.post-logout-redirect-uri` | `@Value` **沒有預設值** → `Could not resolve placeholder` |
| `spring.security.oauth2.client.registration.keycloak.client-id` / `client-secret` | 無預設（值本身從 Secret 的 env 注入） |

### C.2 漏掉會靜默出錯（最危險的一類）

| key | 漏掉的話會變成 | 後果 |
|---|---|---|
| `app.canary.cookie-path` | Java 預設 **`"/"`** | canary cookie 變 host-wide；`CanaryCookies.clear()` 之後**清不掉**（Set-Cookie 要 name/Path/Domain 全對才會覆蓋），使用者卡在 canary 直到 8 小時過期 |
| `spring...registration.keycloak.redirect-uri` | Spring 預設 `{baseUrl}/login/oauth2/code/{registrationId}`（**無前綴**） | 跟 `redirectionEndpoint.baseUri` 對不上 → callback 進不來 |
| `spring...provider.keycloak.user-name-attribute` | Spring 預設 `sub`（**剛好是對的**） | 但**絕對不能寫成 `preferred_username`** —— 那會讓 token store 用不穩定的 key，帳號回收重用時解析到前一個人的 token（review F15） |
| `server.servlet.session.cookie.name` | `JSESSIONID` | 失去 `__Host-` 前綴的保護，而且跟 Envoy 的親和 cookie 撞名（見 3.3） |
| `server.servlet.session.timeout` | **30 分鐘** | 使用者 30 分鐘沒動作就被登出（預期是 8 小時）。也會破壞「Keycloak SSO Session Idle ≥ servlet timeout」這條規則 |
| `app.security.csp-policy` | 空字串 | **連 Report-Only 的 CSP header 都不會送** |
| `spring.task.scheduling.pool.size` | **1** | Keycloak token refresh 跟 jar 的名單 reload 排程（停用後照跑）擠在一條執行緒 |
| `management.endpoints.web.base-path` | `/actuator` | 探針路徑會 404（探針目前打的是帶前綴的路徑） |

### C.3 漏掉不會出事，但要一起寫（值跟 Java 預設相同）

`app.context-prefix`、`app.frontend.*`（4 個）、`app.canary.entry-path`、`app.canary.leave-path`、
`app.canary.roster-file`、`app.canary.roster-reload-ms`、`app.silent-auth.*`（4 個）、
`app.token-refresh.*`（3 個）、`app.security.csp-report-only`、`app.security.required-role`、
`app.privilege.enabled`、`app.downstream.base-url`、`app.third-party.base-url`。

> 「跟預設相同」不是省略的理由。**這份 ConfigMap 是這個環境設定的唯一真相**，
> 讀的人要能只看它就知道 app 怎麼跑，不需要去翻 Java 原始碼的 `@Value` 預設值。
>
> 特別是 `app.canary.leave-path`：它同時被 `CanaryLeaveController` 的 `@GetMapping`、
> `SecurityConfig` 的 permitAll 清單、`CanaryEvictionFilter` 的 pass-through 讀取。
> 三處只要有一處不同步，逃生門就會安靜地失效 —— 而它存在的意義正是「其他東西都壞了的時候」。

### C.4 不要寫進 ConfigMap 的

| key | 放哪 | 為什麼 |
|---|---|---|
| `APP_CANARY_ENABLED` / `APP_TRACK` | Deployment 的 `env` | 兩色固定 `"false"` / `"stable"`（3.8） |
| `KEYCLOAK_CLIENT_ID` / `KEYCLOAK_CLIENT_SECRET` | Secret（`envFrom.secretRef`） | ConfigMap 只寫 `${...}` 佔位 |
| `app.cors.*`、`app.test-endpoints.*`、`app.sso.*` | **哪裡都不要放** | 沒有任何程式讀它們 |

### C.5 驗證清單完整性

```bash
# 從 jar 的 application.yml 抽出所有葉節點 key，跟 ConfigMap 比對
BACKEND=~/OneDrive/桌面/dev/spring_oauth2_backend/backend/src/main/resources/application.yml
CM=track-a/release/10-configmap-blue.yaml

diff <(yq -o props '.' "$BACKEND" 2>/dev/null | cut -d= -f1 | sort -u) \
     <(yq '.data."application.yml"' "$CM" | yq -o props '.' | cut -d= -f1 | sort -u)
```

**這個比對應該進 CI。** 它是 replace 語意下唯一能防止「jar 加了新設定但 ConfigMap 沒跟上」的東西。
