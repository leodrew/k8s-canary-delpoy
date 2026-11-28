# PRD：track-a 上線阻擋項（go-live blockers）

## 1. 介紹

2026-11-28 用 `committee-vote` 對 track-a 的 BFF ＋ canary 做上線安全審查，三位投票者
（Release／rollback、Istio traffic、Security adversary）結果是 **`COMMITTEE: FAIL (0/3 approve)`**。
去重並對照檔案查證後，剩下 5 項真正會在正式環境出事的問題 —— 其中大多是
`canary-manual/CANARY-COMPLETE.md`（目標狀態的唯一真實來源）早就寫好、但還沒落地到
manifest 的【修正】。這個 run 把它們落地，每一項都附上 `scripts/validate.sh` 的斷言。

**審查時被推翻的說法（不要照做）：** 有兩位投票者說「DR 的 affinity 綁在 app 從沒發過的
`JSESSIONID` 上，所以路由已經是隨機的」。這不成立 —— `consistentHash.httpCookie` 設了 `ttl`
時，請求裡沒有那顆 cookie 就由 Envoy 自己發（CANARY-COMPLETE.md 3.3：「請求裡沒有就自己發一顆」），
而 app 用的是 `__Host-JSESSIONID`，今天兩者沒有撞名。真正的問題是 TTL（見 US-105）。

## 2. 目標

- 正式流量的失敗 `POST` 不會被 Istio 重送（無重複副作用）。
- 已登入的使用者不會因為 affinity cookie 比 session 先過期而被靜默登出。
- node drain 不會同時拿掉 stable 的兩個 pod。
- 維運照著 repo 裡的腳本操作，不會觸發 503 outage 或 `rollout undo`。
- namespace 內其他 workload 不能繞過 ingress gateway 直接呼叫 BFF（canary pod、actuator）。
- 每一項都有 validate.sh 斷言擋住被改回去；`bash scripts/validate.sh` exit 0。

## 3. User Stories

> **共通驗收條件（每個故事都適用）：**
> - 改 `canary-manual/` 底下的 manifest，就在**同一個 commit** 往 `scripts/validate.sh` 加斷言
>   （新的 `== [n] ==` 區段，加在 `# 之後的檢查加在這裡` 標記處，寫清楚「這個檢查在防什麼」）。
> - 斷言**解析 YAML**（`node_modules/.bin/js-yaml` / `require('js-yaml')`），不要 grep 原始檔。
> - 兩個互相綁定的欄位**互相對照**，不要各自釘常數；推導來源查不到時 FAIL，不可 skip。
> - 加完檢查**反向測一次**（改壞 → 確認 FAIL → 還原），結果寫進 progress.txt。
> - 新增或改動的 YAML key 照 repo 的註解密度寫「為什麼、少了會壞在哪」
>   （基準 `canary-manual/track-a/release/20-deployment-stable.yaml`）。
> - CANARY-COMPLETE.md 與 manifest 不一致時，先改 CANARY-COMPLETE.md 再改 manifest，同一個 commit。
> - `bash scripts/validate.sh` exit 0。
> - 通過 `code-review` 後再通過 `committee-vote`（`ralph/CLAUDE.md` 第 9–11.5 步）。

### US-104：VirtualService 落地 3.4 的三項【修正】，並移除 `mesh`
**Description:** 身為維運，我要正式流量的失敗 POST 不被重送、pilot 規則只作用在這支 app 的路徑，
這樣上線後不會有重複送單、也不會跨 app 劫持。

**Acceptance Criteria:**
- [ ] `canary-manual/track-a/base/03-virtualservice.yaml` 所有 route 的 `retries.retryOn` 都是
      `"reset,connect-failure,refused-stream"`（不含 `5xx`、`gateway-error`、`retriable-4xx`）。
- [ ] 規則 `pilot-run` 的 match 加上 `uri: { prefix: /gui_epmmFormQuery }`（與 cookie 條件在**同一個** match 物件裡 —— AND，不是 OR）。
- [ ] 規則 `primary` 只剩 `subset: stable` 一個 destination（移除 `weight: 0` 的 canary）。
- [ ] 規則 `default`（catch-all）有 `timeout: 15s`。
- [ ] 依使用者確認（2026-11-28：「公司的叢集沒有在 VS 裡使用 mesh」），`gateways` 移除 `mesh`、
      `hosts` 移除 `pmc-epmmformquerygui-svc.ea-pmc.svc.cluster.local`；CANARY-COMPLETE.md 3.4
      的 YAML 與「必要：寫了 gateway 就不含 mesh」那行註解同步改寫，並說明理由。
- [ ] validate.sh 斷言：
  - 解析後任何 route 的 `retryOn` 拆成清單後不含 `5xx`。
  - pilot 規則的 `uri.prefix` 等於 ConfigMap（`TRACK_A_CONFIGMAPS` 的每一份）推出的 context prefix
    —— 從 `data['application.yml']` 讀，不寫死 `/gui_epmmFormQuery`（讀不到 → FAIL）。
  - pilot 規則同一個 match 物件裡同時有 cookie 條件與 uri 條件。
  - `primary` 規則沒有任何 `subset: canary` 的 destination。
  - `gateways` 不含 `mesh`（FAIL 訊息寫明：加回來之前要先改 US-108 的 AuthorizationPolicy，否則 mesh 內呼叫一律 403）。

### US-105：DestinationRule 的 affinity cookie 改名 `epmm-affinity`，TTL 對齊 session
**Description:** 身為已登入的使用者，我要黏著 cookie 至少活得跟我的 session 一樣久，
這樣 3 小時後不會被送到沒有我 session 的 pod 而被靜默登出。

**Acceptance Criteria:**
- [ ] 先改 CANARY-COMPLETE.md 3.3：`ttl` 由 `10800s` 改成 `28800s`，並補一段說明
      「TTL 短於 `server.servlet.session.timeout` 的後果」（使用者確認 2026-11-28：對齊 8h）。
- [ ] `canary-manual/track-a/base/02-destinationrule.yaml`：`consistentHash.httpCookie.name` 改成
      `epmm-affinity`、`ttl: 28800s`；註解說明為什麼不能叫 `JSESSIONID`、為什麼 TTL 要 ≥ session timeout。
- [ ] validate.sh 斷言（兩個都要跟 ConfigMap 互相對照，不要釘常數）：
  - affinity cookie 名稱 ≠ 每一份 track-a ConfigMap 的 `server.servlet.session.cookie.name`，
    也 ≠ Spring 預設的 `JSESSIONID`。
  - affinity `ttl`（秒）≥ 每一份 track-a ConfigMap 的 `server.servlet.session.timeout`（換算成秒；
    支援 Spring Duration 的 `s`/`m`/`h`/`d` 與純數字＝秒；解析不了 → FAIL）。
- [ ] 反向測兩種：ttl 改回 `10800s` → FAIL；ConfigMap 的 timeout 改成 `9h` 但 DR 不動 → FAIL。

### US-106：新增 stable 的 PodDisruptionBudget（3.9）
**Description:** 身為維運，我要 node drain 時至少留一個 stable pod，這樣維護節點不會變成全站停擺。

**Acceptance Criteria:**
- [ ] 新增 `canary-manual/track-a/base/04-poddisruptionbudget.yaml`，內容照 CANARY-COMPLETE.md 3.9
      （`minAvailable: 1`，selector `app: pmc-epmmformquerygui` ＋ `version: stable`），附註解說明
      「為什麼只保護 stable、為什麼不能給 canary PDB」。
- [ ] validate.sh 斷言：
  - PDB 的 `selector.matchLabels` 是 stable Deployment pod template labels 的子集，且**不**是 canary
    Deployment pod template labels 的子集（從 `TRACK_A_DEPLOYMENTS` 讀，不寫死）。
  - `minAvailable` < stable Deployment 的 `replicas`（否則 drain 永遠卡住）。
- [ ] 反向測：selector 拿掉 `version` → FAIL（會選到 canary）；stable `replicas` 改成 1 → FAIL。

### US-107：`canary.sh` 掛「已被取代」橫幅，停用會造成 outage 的三個指令
**Description:** 身為維運，我要 repo 裡的腳本不會帶我做出 CANARY-COMPLETE 8.3 禁止的動作。
（這也是先前 run 尚未完成的 US-010 的最小範圍版本；完整改寫不在本 run。）

**Acceptance Criteria:**
- [ ] `canary-manual/scripts/canary.sh` 開頭加「已被取代」橫幅（照 `canary-manual/SOP.md` 等檔案的既有橫幅格式），
      指向 CANARY-COMPLETE.md 第 5、8 章。
- [ ] `promote`、`rollback`、`undo` 三個指令改成印出「這個動作已停用：<原因>；請照 CANARY-COMPLETE.md <章節>」
      並 `exit 1`，不執行任何 `kubectl`。原因各寫一句（8.2 的 503 UH、8.3 的 `rollout undo`）。
- [ ] `status`／`verify` 照舊可用；`deploy`／`cleanup` 不改行為，但在 progress.txt 記下它們仍假設 US-008 之前的版本化 ConfigMap（留給完整改寫）。
- [ ] validate.sh 斷言（掃描檢查，排除註解行與橫幅，不要被自己的說明文字打到）：
      腳本中可執行的行不含 `rollout undo`，且 `cmd_promote`／`cmd_rollback`／`cmd_undo` 三個函式本體內沒有 `kubectl`。
- [ ] `CLAUDE.md`「已知過時、還沒修的東西」那條改寫成現況（橫幅已掛、三個指令已停用、deploy/cleanup 仍過時）。

### US-108：PeerAuthentication（PERMISSIVE）＋ AuthorizationPolicy（只允許 ingress gateway）
**Description:** 身為安全負責人，我要 namespace 內其他 pod 無法繞過 gateway 與 cookie 閘門直接打 canary pod 或 actuator。

**Acceptance Criteria:**
- [ ] 新增 `canary-manual/track-a/base/05-peerauthentication.yaml`：`mtls.mode: PERMISSIVE`（B.3：先觀察再切 STRICT），
      註解寫明切 STRICT 的條件與「沒有 sidecar 的呼叫方會全部斷線」。
- [ ] 新增 `canary-manual/track-a/base/06-authorizationpolicy.yaml`：照 B.3，`action: ALLOW`，只允許 ingress gateway 的 principal。
      **gateway 的 SA 名稱與 namespace 以使用者提供的實際值為準**（見 Open Questions 1）；拿到之前本故事維持 `passes: false`。
- [ ] apiVersion 用 `security.istio.io/v1`，註解寫明 Istio < 1.22 要改 `v1beta1`（B.3）。
- [ ] validate.sh 斷言：
  - AP 的 `selector.matchLabels` 同時選得到 stable 與 canary 兩份 Deployment 的 pod template。
  - AP 的 principals 不含萬用字元 `*`。
  - 若 VirtualService 的 `gateways` 含 `mesh`，則 FAIL（與 US-104 的檢查互相指向：mesh 內呼叫會被這條 AP 擋）。
  - PeerAuthentication 的 `mode` 是 `PERMISSIVE` 或 `STRICT`（不得是 `DISABLE`）。
- [ ] CANARY-COMPLETE.md 4.1 前置檢查補一條：apply 前確認 gateway 的 SA 名稱（`kubectl -n istio-system get deploy -o jsonpath=...`）。

### US-109：retro 並更新 CLAUDE.md
**Description:** 身為下一個在這個 repo 工作的人（或代理），我要這次 run 學到的東西寫進 CLAUDE.md。

**Acceptance Criteria:**
- [ ] 執行 `retro` skill，回顧寫進 `tasks/retro-go-live-blockers.md`。
- [ ] CLAUDE.md：「已知過時」裡 `track-a/base/` 四項【修正】與 3.9 PDB 那條移除或改寫成現況；「目前的 run」改成
      `ralph/go-live-blockers`（spec 本檔），上一個 run 封存在 `ralph/archive/2026-11-28-guide-explainers/`。
- [ ] 改動是獨立 commit（`docs: US-109 - retro and CLAUDE.md update`），再用 `code-review` **skill**（不是 inline）跑一次；
      有發現就修、從同一個 BASE 再 review，直到乾淨才 pass（US-103 在這點出過錯，見 committee 2026-11-28 的否決）。
- [ ] `bash scripts/validate.sh` exit 0。

## 4. Functional Requirements

- FR-1：track-a 的 VirtualService 任何 route 都不得對 `5xx` 重試。
- FR-2：pilot 規則必須同時比對 cookie 與 `/gui_epmmFormQuery` 路徑前綴。
- FR-3：正式流量的 route 不得含 canary destination。
- FR-4：affinity cookie 的名稱不得等於 app 的 session cookie 名稱或 `JSESSIONID`；TTL ≥ session timeout。
- FR-5：stable 必須有 PDB（`minAvailable: 1`），canary 不得被任何 PDB 選到。
- FR-6：repo 內的腳本不得執行 `kubectl rollout undo`，也不得在 promote/rollback 路徑把 canary 縮成 0。
- FR-7：BFF 的 pod 只接受 ingress gateway principal 的流量；VirtualService 不綁 `mesh`。
- FR-8：FR-1～FR-7 每一條都有 validate.sh 斷言，且經過反向測。

## 5. Non-Goals

- 不改 Spring Boot 後端（`dev/spring_oauth2_backend`）。
- 不做 Spring Session ＋ Redis（解決 in-memory session 的根本做法）—— 另開 PRD 討論。
- 不改 `canary=always` cookie 的信任模型（例如改成 gateway 驗身分後注入的 header）—— 另開 PRD。
- 不把 PeerAuthentication 切 STRICT。
- 不完整改寫 `canary.sh`（`deploy`／`cleanup` 的版本化 ConfigMap 假設留給後續）。
- 不動 track-b。
- 不處理審查中的 Nit：CSP report-only 無 report-uri、actuator `mappings` 經 gateway 可見、`DispatcherServlet: DEBUG`、image placeholder。

## 6. Technical Considerations

- 這台機器沒有 kubectl／叢集，所有驗證都是 validate.sh 的靜態斷言；Istio 實際行為以官方文件與 CANARY-COMPLETE.md 為準。
- validate.sh 開頭的 `export MSYS2_ARG_CONV_EXCL='*'` 不能拿掉 —— 本 run 的期望值（`/gui_epmmFormQuery`）正是會被 Git Bash 竄改的那種字串。
- Spring Duration 解析（US-105）放在 node 片段裡，單位不明時 FAIL，不要猜。
- 新增 `base/04-`、`05-`、`06-` 檔名照「數字前綴＝apply 順序」規則；它們不依賴 `release/`。
- `track-a/base/` 改動屬於低頻層，CANARY-COMPLETE 8.1 第 2 張牌提到它需要單獨 stage 與額外簽核 —— 在 commit 訊息與 progress 裡註明。

## 7. Success Metrics

- 重跑 `committee-vote`（同樣三個鏡頭）時，本 PRD 列的 5 項不再出現為 Important。
- validate.sh 新增的每一個區段都有一次記錄在 progress.txt 的反向測。

## 8. Open Questions

1. **ingress gateway 的實際 ServiceAccount 與 namespace**（US-108）。B.3 寫的是
   `cluster.local/ns/istio-system/sa/istio-ingressgateway-service-account`，公司環境可能不同。
   **已答（2026-11-29）：** gateway 在 `ea-pmc`（跟 BFF 同 namespace）、SA `default`、trust domain
   `cluster.local` → `cluster.local/ns/ea-pmc/sa/default`（06 與 B.3 已改）。
2. **確認「沒有 mesh 內呼叫」的範圍**（US-104/108）：使用者說公司叢集的 VS 沒有用 `mesh`。
   需要確認也沒有其他 workload 直接打 `pmc-epmmformquerygui-svc` —— 否則 US-108 的 AP 會讓它們 403。
   **已答（2026-11-29）：** 除了那個 gateway，沒有別的 workload 直接打這個 Service。
3. kubelet 探針在 AP 之下是否仍通過：依賴 Istio 的 probe rewrite（sidecar 代為探測）。若叢集關掉了 rewrite，
   探針會被 AP 擋 —— 需在 4.1 前置檢查加一條確認。
