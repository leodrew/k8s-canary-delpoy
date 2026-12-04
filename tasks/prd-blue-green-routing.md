# PRD：track-a 改成 VirtualService 驅動的 blue／green 分階段發布

## 1. 介紹

現在的 track-a 是「固定 stable／canary ＋ app 層 pilot 名單 ＋ 正式流量 canary 權重永遠 0」。
使用者 2026-12-05 討論後決定換成更簡單、**只靠 VirtualService 規則**的分階段 blue／green：

| 階段 | VS 規則（第一條比對到的生效） | 用途 |
|---|---|---|
| 休息（resting） | 只有一條：`uri.prefix` → 正式色 | 平常狀態，也是 rollback 的目標 |
| 1 人工驗證 | `?track=<新色>` → 新色＋`add` Set-Cookie；cookie `epmm-track=<新色>` → 新色；其餘 → 正式色 | 人工指定進新版測試 |
| 2 權重放量 | 階段 1 ＋ cookie `epmm-track=<正式色>` → 正式色；split（正式色 100-x／新色 x，各 destination `add` 自己的 Set-Cookie） | 一部分真實使用者進新版 |
| 2.9 排空 | 同階段 2，split 為新色 100／正式色 0，**保留 pin 正式色** | 新使用者全去新色；舊色上的人留到 session 到期 |
| 3 完成 | 只有一條 → 新色（＝新的「休息」狀態，角色對調） | 新色成為正式色；舊色保留到下一輪做 rollback |

下一輪發布時角色對調：新版部署到上一輪的舊色。

**討論中確認、不要推翻的結論：**
- **pin 規則兩色都要有**（階段 2 起）。DestinationRule 的 `consistentHash` cookie **解決不了**跨 subset 的黏著：
  Envoy 先用 VS 的權重選 subset（每個 request 獨立隨機），之後 consistentHash 才在**該 subset 內**選 pod。
- **階段 1 一定要有 pin 新色。** 只有 param 的話，SPA 的 JS／XHR 與 Keycloak 的 callback 都不帶 `?track`，
  登入從新色開始、callback 落到正式色，OIDC state 對不上 → 登入必定失敗。
- **Set-Cookie 一律用 `headers.response.add`，不可用 `set`**：`set` 會蓋掉 Spring 的 session cookie，登入壞掉。
- cookie 屬性：`Path=<context prefix>; Max-Age=28800; HttpOnly; Secure; SameSite=Lax`。
  **必須是 Lax**（Keycloak 導回是跨站 top-level GET，Strict 不帶 cookie → callback 換邊 → 登入失敗）；
  `Max-Age` ≥ `server.servlet.session.timeout`。
- rollback ＝ VS 回到「休息」狀態並指向舊正式色（git revert）。舊 cookie 沒有規則認得 → 自然失效。
  在新色上的人會重新登入一次，可接受。cookie 值不帶 release id（使用者確認：發布間隔遠大於 8h）。
- 使用者選定：兩色**對稱**（replicas 都是 2、各一份 PDB）；VS 搬到 `release/`；停用 app 層 pilot 名單、改用 param。

## 2. 目標

- 發布流程只剩「改 VS 規則 ＋ commit」，每個階段是一個 commit，回滾是 `git revert`。
- 任何階段都不會讓已登入的使用者在 request 之間換色（不會被無聲登出）。
- 階段 3 不需要滾動重啟正式 pod；rollback 只改 VS。
- validate.sh 能辨認 VS 目前處於哪個階段，並對每個階段擋住會壞掉的寫法；CANARY-COMPLETE.md 3.4 的範本也被同一套檢查涵蓋，不會跟 manifest 漂移。
- 最後交付一張 Excalidraw 流程圖。

## 3. User Stories

> **共通驗收條件（每個故事都適用）：**
> - 改 `canary-manual/` 底下的 manifest，就在**同一個 commit** 往 `scripts/validate.sh` 加或改斷言
>   （新的 `== [n] ==` 區段接在最後一個區段之後、`# --- 總結` 之前，寫清楚「這個檢查在防什麼」）。
> - 斷言**解析 YAML**，不要 grep 原始檔。綁定欄位**互相對照**，不要各自釘常數；推導來源查不到時 FAIL，不可 skip。
> - 加完檢查**反向測**（在 repo 內暫存目錄的副本上改壞 → 確認 FAIL → 還原），結果寫進 progress.txt。
> - 新增或改動的 YAML key 照 repo 的註解密度寫「為什麼、少了會壞在哪」（基準：`release/20-deployment-*.yaml`）。
> - CANARY-COMPLETE.md 與 manifest 不一致時，先改 CANARY-COMPLETE.md，同一個 commit。
> - 改了 ConfigMap 內容就跑 `bash scripts/sync-config-hash.sh`，同一個 commit。
> - `bash scripts/validate.sh` exit 0；通過 `code-review` 後再通過 `committee-vote`。
> - 不碰 track-b、不碰 `k8s-ecosystem-guide.md`、不碰 Spring repo（`dev/spring_oauth2_backend`，只能讀）。

### US-110：stable／canary 全面改名為 blue／green（兩色對稱）
**Description:** 身為維運，我要兩份 Deployment 用中性的顏色命名、規格完全對稱，這樣「誰是正式版」只由 VS 決定，
角色每輪對調時不用改任何名字。

**Acceptance Criteria:**
- [ ] 先改 CANARY-COMPLETE.md（第 2 章命名規則、3.3、3.5、3.6、3.7）：說明顏色**不代表新舊**，正式色由 VS 決定。
- [ ] `release/10-configmap-stable.yaml` → `10-configmap-blue.yaml`（`metadata.name` `pmc-epmmformquery-config-blue`、`labels.track: blue`）；
      `11-configmap-canary.yaml` → `11-configmap-green.yaml`（`-green`、`track: green`）。兩份 `data['application.yml']` 仍逐字相同。
- [ ] `release/20-deployment-stable.yaml` → `20-deployment-blue.yaml`、`21-deployment-canary.yaml` → `21-deployment-green.yaml`；
      Deployment 名稱 `pmc-epmmformquerygui-blue`／`-green`；pod template `version: blue`／`green`；**兩份 `replicas: 2`**；
      各自掛自己顏色的 ConfigMap；`config-hash` 重新同步。
- [ ] DR subsets 改成 `blue`／`green`；目前的 VS 所有 `subset: stable` 改成 `blue`（blue 是目前的正式色），pilot-run 規則的 `subset: canary` 改成 `green`（VS 規則的形狀留給 US-113～US-115）。
- [ ] PDB selector 的 `version: stable` 改成 `blue`（對稱化留給 US-111）；AuthorizationPolicy 的 selector 不含 `version`（兩色都要選得到）。
- [ ] `TRACK_A_CONFIGMAPS`、`BOTH_TRACK_CONFIGMAPS`、`TRACK_A_DEPLOYMENTS`、`scripts/sync-config-hash.sh` 改成新檔名；
      檢查 [8]、[9]、[12]、[13]、[14]、[16] 裡寫死的 `stable`／`canary` 改成從 manifest 推（例如 [8] 規則 4 仍由 `version` label 推軌）。
- [ ] 新斷言：兩份 Deployment 的 `replicas` 相等且 ≥ 2；DR 的 subset 名稱集合 == 兩份 Deployment 的 `version` label 集合。
- [ ] CANARY-COMPLETE.md 第 4 章加「一次性遷移」：先部署 blue（image 同現行 stable），VS 指到 blue，確認後再刪除舊的 `-stable`／`-canary` Deployment 與 ConfigMap（apply 不會自動刪除改名前的物件）。
- [ ] 反向測：把某份 Deployment 的 `replicas` 改成 1 → FAIL；DR 多一個 subset `canary` → FAIL。

### US-111：PDB 兩色對稱
**Description:** 身為維運，我要兩色各有一份 PDB，這樣不論哪一色是正式色，node drain 都不會一次拿掉它的兩個 pod，而且切換時 PDB 不用跟著改。

**Acceptance Criteria:**
- [ ] 先改 CANARY-COMPLETE.md 3.9：兩份 PDB、`maxUnavailable: 1`、各自只選自己顏色；說明為什麼這樣切換時不用改 PDB。
- [ ] `base/04-poddisruptionbudget.yaml` 含兩份 PDB（`-blue-pdb`、`-green-pdb`），selector 為 `app` ＋ 各自的 `version`。
- [ ] 檢查 [14] 改寫：每一色恰好一份 PDB；selector 只選到該色（從 Deployment 的 pod template labels 對照，不寫死）；
      `maxUnavailable` < 該色 Deployment 的 `replicas`；沒有任何 PDB 同時選到兩色。
- [ ] 反向測：刪掉 green 的 PDB → FAIL；PDB selector 拿掉 `version`（兩色都選到）→ FAIL。

### US-112：停用 app 層 pilot 名單
**Description:** 身為維運，我要拿掉 pilot 名單這套機制，這樣進新版的唯一入口是 VS 的 `?track=` 規則，不會有兩個來源。

**Acceptance Criteria:**
- [ ] 先讀 Spring repo（只讀）的 `canary/CanaryPilotRoster.java`、`CanaryEvictionFilter.java`、`CanarySwitch.java`、`CanaryProperties.java`，
      確認 `APP_CANARY_ENABLED=false` 時不發 `canary=always`、不驅逐，以及名單檔不存在時 app 照常啟動（`Files.exists` 檢查）；結論寫進 progress.txt。
      若發現會導致啟動失敗，停下來寫進 `notes`，不要硬做。
- [ ] 先改 CANARY-COMPLETE.md 3.8（改成「已停用」與理由）與第 2 章的 `runtime/` 說明。
- [ ] 刪除 `runtime/05-configmap-canary-pilot.yaml`；兩份 Deployment 移除對應的 volume 與 volumeMount；
      `APP_CANARY_ENABLED` 兩色都是 `"false"`，`APP_TRACK` 兩色相同（不再用來分軌）。
- [ ] 斷言：track-a 底下沒有名為 `pmc-epmmformquery-canary-pilot` 的 ConfigMap，也沒有任何 volume 引用它；兩份 Deployment 的 `APP_CANARY_ENABLED` 都是 `"false"`（FAIL 訊息寫：進新版的入口是 VS 的 `?track=`，名單機制已停用）。
- [ ] 斷言（取代舊的 pilot-run 檢查）：VS 裡沒有任何規則比對 `canary=always`。
- [ ] 在 progress.txt 記下 Spring repo 的後續清理項（不在本 run 範圍）。

### US-113：VirtualService 搬到 release/，並以「休息」狀態落地
**Description:** 身為維運，我要 VS 跟 Deployment 在同一層、同一個 commit 發布，這樣 `git revert` 一次就能回滾規則與 workload。

**Acceptance Criteria:**
- [ ] 先改 CANARY-COMPLETE.md 第 2 章（分層）與 3.4 開頭：VS 屬於 `release/`，說明理由（每次發布都會改）。
- [ ] `base/03-virtualservice.yaml` 搬到 `release/30-virtualservice.yaml`（編號在 ConfigMap／Deployment 之後：先有 pod 才導流量）；`base/` 底下不再有 VirtualService。
- [ ] VS 內容改成「休息」狀態：只有一條帶 `uri.prefix`（從 ConfigMap 推）的規則 → `subset: blue`，加上無 match 的 `default` → 同一色；
      保留 `timeout`、`retryOn`（不含 5xx）、`x-app-track` response header（值＝該色）、`gateways` 不含 `mesh`。
- [ ] 檢查 [12] 的檔案路徑改成新位置；新斷言：`base/` 底下沒有任何 `kind: VirtualService`（FAIL 訊息說明分層理由）。
- [ ] 反向測：在 `base/` 放一份 VS 副本 → FAIL。

### US-114：階段 1 的 VS 規則與「階段辨識」檢查
**Description:** 身為維運，我要 CANARY-COMPLETE.md 有可直接複製的「休息」與「階段 1」VS 範本，而且 validate.sh 能認出 VS 目前是哪個階段、擋住缺 pin 或 Set-Cookie 用錯的寫法。

**Acceptance Criteria:**
- [ ] CANARY-COMPLETE.md 3.4 改寫：階段表、「休息」與「階段 1」完整 YAML 範本（以 blue 為正式色、green 為新色），
      並寫明「階段 1 為什麼一定要 pin 新色」（OIDC callback 不帶 param）。
- [ ] 新檢查 `[17]`：寫一支 phase classifier，依規則 `name`（`to-<色>`、`pin-<色>`、`split`、`default` 等，命名規則寫進 3.4）判斷 VS 屬於「休息／1／2／2.9」哪一種，無法歸類 → FAIL。
- [ ] 階段 1 的不變式：param 規則用 `queryParams.track.exact == 新色`；param 規則與 pin 新色規則都 → 新色；
      param 規則有 `headers.response.add` 的 `Set-Cookie`，值為 `epmm-track=<新色>`；`Set-Cookie` 不得出現在任何 `set`；
      cookie 屬性含 `Path=<從 ConfigMap 推出的 context prefix>`、`HttpOnly`、`Secure`、`SameSite=Lax`、`Max-Age` ≥ session timeout（從 ConfigMap 推、換算秒）；
      pin 規則的 cookie regex 只比對 `epmm-track=<新色>` 且有邊界（`a=green` 這類值不得被 `epmm-track=green` 誤匹配，用 node 實際跑 regex 驗證）；
      所有規則都帶 `uri.prefix`；所有 destination 的 subset 都在 DR subsets 內；新色 ≠ 正式色。
- [ ] `[17]` 也對 CANARY-COMPLETE.md 3.4 裡**每一個** VS YAML 範本跑同一個 classifier（範本壞了一樣 FAIL）。
- [ ] 反向測（在暫存副本上）：拿掉 pin 新色 → FAIL；`add` 改成 `set` → FAIL；`SameSite=Strict` → FAIL；`Max-Age=3600` → FAIL；param 指向正式色 → FAIL。

### US-115：階段 2／2.9 的 split 規則
**Description:** 身為維運，我要權重放量與排空階段的範本與檢查，這樣放量時已登入的使用者不會在 request 之間換色。

**Acceptance Criteria:**
- [ ] CANARY-COMPLETE.md 3.4 加入階段 2 與 2.9 的完整 YAML 範本與說明：pin 兩色都要有、為什麼 DR consistentHash 不能取代 pin、2.9 為什麼要保留 pin 正式色、要等多久（≥ session timeout）才能進階段 3。
- [ ] `[17]` 支援階段 2／2.9：pin 正式色與 pin 新色都存在且排在 `split` 之前；`split` 恰好兩個 destination（兩色各一），weight 總和 100；
      **每個 destination 各自**有 `headers.response.add.Set-Cookie`，且值的顏色 == 該 destination 的 subset（互相對照）；
      2.9 ＝ 新色 weight 100 且 pin 正式色仍在；cookie 屬性同 US-114。
- [ ] `[17]` 涵蓋 3.4 的階段 2／2.9 範本。
- [ ] 反向測：刪掉 pin 正式色 → FAIL；split 的 Set-Cookie 顏色對調 → FAIL；weight 總和 90 → FAIL；`pin` 排在 `split` 之後 → FAIL。

### US-116：改寫發布與回滾 SOP（第 4、5、8 章）
**Description:** 身為發布人員，我要照著 CANARY-COMPLETE.md 一步一步走完「休息 → 1 → 2 → 2.9 → 3」與任一階段的回滾，不需要看其他文件。

**Acceptance Criteria:**
- [ ] 第 5 章改寫：每個階段要改 VS 的哪些規則、commit 訊息範例、驗證方式（`curl -i` 看 `x-app-track` 與 `Set-Cookie`）、進入下一階段的條件；下一輪角色對調（新版部署到上一輪的舊色）。
- [ ] 第 8 章改寫：任一階段回滾＝ `git revert` 回到「休息」並指向舊正式色；舊色 Deployment 要保留到下一輪發布；明確禁止 `kubectl rollout undo`（理由沿用 2.2）。
- [ ] `scripts/canary.sh` 的「已被取代」橫幅補一行：它仍假設 stable／canary 名稱，`status` 在新命名下不可用。
- [ ] 斷言：CANARY-COMPLETE.md 第 5／8 章（或整份）不再出現指示把 canary 權重維持 0 的舊規則（解析 markdown 區段，不 grep 整份檔案的註解）；`bash scripts/validate.sh` exit 0。

### US-117：Excalidraw 完整流程圖
**Description:** 身為團隊成員，我要一張圖看懂整個 blue／green 分階段流程與回滾路徑，這樣不用讀完 3.4 和第 5 章也能理解。

**Acceptance Criteria:**
- [ ] 讀 `C:\Users\leo01\.claude\skills\excalidraw-diagram-skill\excalidraw-diagram-skill-main\SKILL.md` 與它的 `references/`（color-palette、element-templates、json-schema），照它的方法產圖；
      若 Skill 工具載不到，直接讀檔照做。它的 PNG 渲染器需要 python，這台機器沒有 —— 不要嘗試安裝，只產 `.excalidraw` JSON。
- [ ] 產出 `canary-manual/blue-green-flow.excalidraw`，內容至少有：
      五個狀態（休息／1／2／2.9／3）與每個狀態的 VS 規則清單；
      狀態之間的前進箭頭與進入條件；每個狀態回到「休息（舊色）」的回滾箭頭；
      階段 3 之後「角色對調、下一輪」的迴圈；
      一個 request 在階段 2 的決策路徑（param → pin 新色 → pin 正式色 → split＋Set-Cookie）；
      兩個警示：階段 1 缺 pin → OIDC callback 換色 → 登入失敗；用 `set` 取代 `add` → 蓋掉 session cookie。
- [ ] 規則與數字與 CANARY-COMPLETE.md 3.4／第 5 章一致（cookie 名、param 名、Max-Age、階段名稱）。
- [ ] 新檢查：`.excalidraw` 是合法 JSON、`type == "excalidraw"`、`elements` 非空；所有 `text` element 合起來至少包含 `epmm-track`、`track=`、`SameSite=Lax` 與五個狀態名稱（這些詞要從 CANARY-COMPLETE.md 3.4 讀出來比對，不寫死在檢查裡）。
- [ ] CANARY-COMPLETE.md 第 5 章開頭加一行指向這張圖（在 excalidraw.com 開啟）。

### US-118：retro 並更新 CLAUDE.md
**Description:** 身為下一個接手的人，我要 CLAUDE.md 反映新的 blue／green 結構，並有這次 run 的 retro。

**Acceptance Criteria:**
- [ ] 用 `retro` skill 寫 `tasks/retro-blue-green-routing.md`。
- [ ] 更新 `CLAUDE.md` 的 repo 地圖（track-a 改成 blue／green、VS 在 `release/`、`runtime/` 已移除、新檢查 [17]、PDB 對稱）與「目前的 run」段落；
      移除已不成立的描述（例如「正式流量的 canary 權重永遠是 0」、pilot 名單）。
- [ ] `ralph/patterns.md` 移除只適用本 run 的條目、合併改寫。
- [ ] `bash scripts/validate.sh` exit 0。

## 4. Functional Requirements

- FR-1：cookie 名稱固定為 `epmm-track`，值為顏色（`blue`／`green`）；query param 固定為 `track`，值為顏色。
- FR-2：所有 Set-Cookie 只能經由 `headers.response.add`；cookie 屬性為 `Path=<context prefix>; Max-Age=28800; HttpOnly; Secure; SameSite=Lax`。
- FR-3：每個 VS 規則都帶 `uri.prefix: <context prefix>`；`gateways` 不含 `mesh`；retry 不含 5xx。
- FR-4：VS 必須能被歸類成「休息／1／2／2.9」其中一種，否則 validate.sh FAIL。
- FR-5：階段 2 起兩色都有 pin 規則，且排在 split 之前。
- FR-6：兩色 Deployment 規格對稱（`replicas` 相等且 ≥ 2），各有一份 PDB。
- FR-7：rollback 只改 VS（回到「休息」並指向舊正式色），不動 Deployment；禁止 `kubectl rollout undo`。

## 5. Non-Goals

- 不改 track-b（Argo Rollouts）。
- 不改 `k8s-ecosystem-guide.md`（Part 7／14／15 的舊說法另開 run 處理）。
- 不改 Spring repo；`canary` package 的清理列為後續工作。
- 不修 `scripts/canary.sh` 的 `status`／`deploy`／`cleanup`（只補橫幅）。
- 不加 `?track=<正式色>` 逃生口規則（測試人員清 cookie 即可）。
- cookie 值不帶 release id。
- 不改 `gateways` 的值（見 Open Questions）。

## 6. Technical Considerations

- Envoy 的 cookie regex 是 RE2 **全字串比對**，沿用現有 `^(.*;\s*)?name=value(\s*;.*)?$` 形式。
- `queryParams` 只支援 `exact`／`regex`（不支援 `prefix`）。
- `route[].headers.response` 是 per-destination 的設定；規則層級的 `headers.response` 對所有 destination 生效，split 的 Set-Cookie 必須放在 destination 層。
- 叢集上的一次性遷移：改名後 `kubectl apply` 會新建 `-blue`／`-green` 物件，舊的 `-stable`／`-canary` 物件不會自動刪除（見 US-110）。
- 沒有叢集可測；所有行為依據是 Istio／Envoy 官方文件與 validate.sh 的靜態斷言。

## 7. Success Metrics

- 一次發布從「休息」到「階段 3」只需要改 `release/30-virtualservice.yaml`（外加新版 image 與 ConfigMap），每階段一個 commit。
- validate.sh 對 3.4 的五個範本與目前的 VS 都 PASS；每個反向測試都 FAIL。
- 流程圖能在 excalidraw.com 開啟。

## 8. Open Questions

1. `gateways` 目前綁 `istio-system/my-gateway`，但使用者的 Gateway 在 `ea-pmc`，名稱未知。使用者 2026-12-05 決定**本 run 不改**，等查到 `kubectl get gateway -n ea-pmc` 的名稱再處理。
2. Spring repo 的 `canary` package（pilot 名單、驅逐 filter、leave endpoint）在停用後是否刪除？後續工作，不在本 run。
