# Retro：ralph/go-live-blockers（上線阻擋項落地到 track-a，US-104～US-109）

範圍：5 個 manifest 故事（US-104 VS、US-105 DR、US-106 PDB、US-107 canary.sh、US-108 PA／AP）
＋本 retro。每個故事都在同一個 commit 加了 validate.sh 檢查（[12]～[16]）；US-104 完成時
ALL PASS 149 項，US-108 完成時 167 項。`fix:` commit：US-104～US-107 各 1 個；US-108 有 5 個，
中間還有一次「卡在使用者問題」的暫停。
committee 全部 3/3 PASS、0 否決 —— 所有阻擋性的發現都是 code-review 抓的。
下面依嚴重度排序；標「已做」的已落到 CLAUDE.md，「已寫進 `patterns.md`」的是給 Ralph 之後輪次的。

## 1. Information access —— 故事卡在只有使用者知道的事實

- **US-108 卡了一輪**：AuthorizationPolicy 的 principal 取決於 gateway 的 SA／namespace，
  repo 裡沒有、也沒有叢集可查。第一輪照 B.3 的預設值
  （`istio-system/istio-ingressgateway-service-account`）寫、標「未確認」、`passes` 維持 false；
  使用者 2026-11-29 回答（gateway 在 `ea-pmc`、SA `default`）之後才收尾，而且這個答案
  **推翻了一條不變式**（原本斷言「principal 的 namespace ≠ BFF 的 namespace」），[16] 要改寫。
- 改進：PRD 的 Open Questions 若是「只有叢集／使用者知道的值」，應該在 run 開始前問完，
  不要讓故事在中途空轉一輪。**這次 run 的 PRD 本身就把它列為 Open Question 1，問題是沒有在開工前問。**
- **還沒問的同類問題（已做：寫進 CLAUDE.md 已知過時）：** `03-virtualservice.yaml` 仍綁
  `istio-system/my-gateway`，但使用者的 gateway 在 `ea-pmc`。不是本 run 的範圍，未改。

## 2. Automated checks

- **review 最常抓的是「斷言只擋黑名單」**：US-104 retryOn（`503` 靜靜通過）、US-105 cookie 名、
  US-108 principal。三次都改成「等於目標集合／單一值」。已在 `patterns.md` 開頭（「斷言除了擋黑名單，
  也要求等於目標集合」）。這是判斷題，沒有可以機械化的檢查。
- **US-107 的靜態掃描被四種寫法繞過**（引號包住的 `undo`、引號內的 `}`、換行的 `{`、
  runtime 寬鬆比對）。最後靠「剝註解 ＋ 遮引號」兩份同長度字串加上 PATH 假執行檔的 runtime 檢查。
  已寫進 `patterns.md`。
- **跨文件對照有效**：US-108 第 2 次收尾加的「06 的 principal 必須等於 CANARY-COMPLETE.md B.3 YAML」
  擋住了「改回舊預設值」的回歸。文件 ↔ manifest 對照值得在之後的 run 繼續用
  （目前其他 base/ 檔沒有這種對照，未做）。
- committee 留下但沒修的 nit（列在 progress.txt）：[16] `loadKind` 只看 06 的第一份 AP 文件
  （同檔第二份放寬的 AP 會通過）；`pa-mode` 沒斷言 PA 沒有 selector。都是「需要有人刻意寫錯」
  的路徑，下次動 05／06 時順手補。
- **validate.sh 沒有任何自動觸發**：沒有 pre-commit hook（`.git/hooks` 只有 sample）、沒有 CI。
  整個閘門靠代理／人自己記得跑。Ralph 的步驟 8 有寫，所以這個 run 沒出事；人手動改 manifest 時沒有保護。
  未做 —— 加 hook 是否要進版控（`core.hooksPath`）需要使用者決定。

## 3. Navigation

- **已做：** CLAUDE.md 的「已知過時、還沒修的東西」在 run 中途被逐條改成「已落地」，
  結果清單標題跟內容相反（一半是現況）。拆成兩段：落地的不變式移到「track-a/base 的上線項」，
  已知過時只留真的還沒修的。
- **已做：** repo 地圖的 `base/` 清單沒列 05／06（committee nit），補上。
- 小說明：新檢查區段位置（接在最後一個區段之後、總結之前，不是頂端標記處）第一個故事就踩到，
  已寫進 `patterns.md`。

## 4. Tool economy／流程

- **平行的 review 子代理互相踩檔案**（US-105：兩個 reviewer 同時就地改壞＋還原同一份 DR）。
  已寫進 `patterns.md`：反向測只在 repo 內暫存目錄的副本上跑。之後沒再發生。
- US-107 被用量上限中斷，`ralph/.interrupted` 的 `base=` 讓續跑拿到正確的 review BASE，
  中斷前的 fragment 也接得上。這是 `ralph.ps1` 等待機制第一次真的派上用場，**措辭偵測有效**。
- WebFetch 子代理只回摘要，逐字引文核對改抓 raw markdown／proto 原始檔（已在 `patterns.md`）。
- committee 在這個 run 沒有擋下任何東西（全部 PASS），它的價值是確認 review 收斂；
  成本是每個故事多 3 個子代理。維持現狀，但如果下個 run 也全是 3/3，可以考慮只在
  review 用滿兩輪的故事跑。

## 5. No-ops／瘦身

- `patterns.md` 開頭的「目前的 run」引言：開頭兩句（run 名稱、事實依據）是本 run 專屬，換 run 時移走；
  底下 4 條（區段位置、aspect 寫法、Istio/Envoy 註解逐句對官方頁、目標集合斷言）是 manifest run 通用，保留。
