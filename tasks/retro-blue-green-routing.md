# Retro：ralph/blue-green-routing（track-a 改成 VS 驅動的分階段 blue/green，US-110～US-118）

範圍：8 個實作故事（US-110 改名、US-111 PDB、US-112 停用 pilot 名單、US-113 VS 搬家、
US-114／115 階段 1／2／2.9 與檢查 [17]、US-116 SOP、US-117 流程圖）＋本 retro。
資料來源：`ralph/progress.txt` 的本 run 條目與 git log。`retro` skill 要求的 `writing-for-agents`
skill 這個環境沒有安裝，格式沿用前一份 retro。
下面依嚴重度排序；標「已做」的落在本故事的 commit，標「未做」的需要人決定或另開故事。

## 1. 需要人決定或到真實環境確認的事

- **PRD 目標與 spec 的規則形狀有落差（US-115）。** PRD 寫「任何階段都不會讓已登入的使用者在
  request 之間換色」，但 `primary` 不發 `epmm-track`：休息／階段 1 就登入的人進 `split` 時可能換色
  一次（2.9 是全部），連續操作超過 8 小時的人 cookie 到期後也可能換色。要擋第一種，得讓階段 1 的
  `primary` 也發正式色 cookie（改 3.4 與 [17]）。**未做**；3.4 已列為殘餘風險。
- **沒有叢集可驗證：** 4.4 的一次性遷移；階段 1 上線時照 3.4 用 `curl -i` 確認 `add` 出來的兩個
  `set-cookie` 各自完整（Istio proto 寫的是「comma-separated list」）。
- **流程圖沒有在 excalidraw.com 實際開過**，只用暫存 SVG ＋ Edge 截圖看過版面。
- **工作目錄裡有不屬於任何故事的改動：** `skills-lock.json`（其他 skill 的 `computedHash` 被清成
  空字串、`version` 改成 2）與 `.claude/skills/security-audit/`。整個 run 都沒有 commit。
  另有未追蹤、沒有被 ignore 的暫存物：`.advtmp/`（看起來是一份 repo 副本，自帶 `.git`）、`.advtmp_gen.js`、
  `.tmp-us117/`、`ralph/_edit.js`。`git add -A` 會把它們帶進版控；**未刪**，確認不需要後手動刪除。
- **仍未回答：** `gateways` 要改成 `ea-pmc` 裡的哪個名字（上一份 retro 就列過）。
- **Spring repo 後續：** `canary` 套件清掉之後，k8s 端才能拿掉 `app.canary.*`、`APP_TRACK`、
  `APP_CANARY_ENABLED` 與 [12b]（清單在 progress.txt 的 US-112 條目）。

## 2. Automated checks

- **新斷言第一版幾乎都繞得過去**，而且是本 run review／committee 最主要的產出：
  - US-110：[12] 放過不存在的 subset；另一條擋掉手冊裡的緊急回滾（committee 否決）。
  - US-112：`app.canary.track` 寫死就繞過 [12b]。US-113：第二份 VS。US-114：cookie regex 只靠樣本比對。
  - US-117：`track=` 被 cookie 名 `epmm-track=` 滿足，那一項**永遠不會 FAIL**。反向測改了 param，
    閘門照樣 FAIL，直到 review 才發現這一項本身沒有作用。
  - US-116：文件宣稱 [17] 擋得住「權重忘了互換」，實際照樣 PASS（committee 否決）。
  - **已做**（`patterns.md`）：反向測要確認是**目標那一條**訊息 FAIL；「必須包含某字串」的項目彼此
    不得是子字串；文件寫「檢查 [n] 擋得住 X」之前先實際做出 X 跑一次。
- **章節號引用會無聲過期。** 改寫第 5、8 章之後，`base/04`～`06` 的註解、`SOP-apply-only.md` 橫幅的
  「步驟 4a」、guide 都指向舊小節。
  建議加一項檢查：manifest／腳本裡寫的 `CANARY-COMPLETE.md N.M` 必須對得到標題（只抓得到消失的
  編號，抓不到「編號還在、內容換了」）。**未做**，要另開故事。
- **仍然沒有任何自動觸發 validate.sh 的機制**（沒有 pre-commit hook、沒有 CI）。上一份 retro 就列了。
  **未做**：要不要用 `core.hooksPath` 進版控需要使用者決定。
- **反向測每個故事都手工重建。** `XXX_SCRIPT` 要先從 validate.sh（約 3,450 行）抽出來才能對副本跑，
  argv 位移、跳脫層、單引號的坑都出在這一步。建議一支 `scripts/run-assert.sh <SCRIPT 名> <args...>`。
  **未做**。

## 3. Navigation／文件

- **改名＋停用機制的故事，文件波及面遠大於 AC。** US-112 第一輪 review 的發現之一是「手冊其他章仍寫名單」，
  只能掛「不要照著做」警告。仍是舊內容：CANARY-COMPLETE.md 第 1 章分層表、6.2～6.5、第 7、9、10 章、附錄 A、
  `pilot-run-guide.md`（手冊第 0 章說它已失效，但手冊開頭的表與它自己的橫幅仍寫「保留」）、`k8s-ecosystem-guide.md`、track-b 註解裡的舊檔名。**未做**，建議下一個 run。
- **根目錄 `CLAUDE.md` 從 US-110 到本故事之間有多處是錯的**（`runtime/`、`canary=always`、canary.sh
  `status`、「目前的 run」停在上一個 run）。**已做**：本故事改寫。
- 上層 `dev/CLAUDE.md` 的舊說法超出本 repo 範圍，沒有動。

## 4. Spec 品質

- US-116 的 AC 要求在橫幅寫「`status` 在新命名下不可用」，實際上它用 `app` label 查、仍列得出兩色。
  spec 對既有程式行為的斷言要在寫 PRD 時讀過程式。
- US-110 改完名之後，`APP_TRACK` 的值到 US-112 才能定案（`canary` 角色在開關關掉時仍會轉址）。
  PRD 要求先讀 Spring repo 再停用，這一步有效。

## 5. Tool economy／流程

- **US-112 多花一輪 iteration**：review 用滿兩輪後又修了註解 nit，只好 `passes: false`，下一輪只為了
  再 review 那個 commit。`patterns.md` 已有「第 2 輪只剩判斷題就收」。
- **本輪（US-118）收到的 prompt 裡非 ASCII 字元變成 `?`**（例：「?2/3 APPROVE」、章節名
  「## ??????????」）；磁碟上的 `ralph/CLAUDE.md` 是正常的 UTF-8。`ralph.ps1` 開頭的
  `$OutputEncoding` 設定本來就是為了防這個。原因**未查證**（也可能這輪不是經 `ralph.ps1` 啟動）。
  建議下次經 `ralph.ps1` 跑時，看該 iteration 的 log 裡中文是否完整。
- US-115 開工時有一個 `ralph/.interrupted`，寫於 US-114 完成後 1 秒，`base=` 指向已完成故事的起點。
  `ralph/CLAUDE.md` 第 5 步只描述「同一個故事續跑」；代理自行判斷改用 HEAD。**未做**：步驟裡可補一句
  「marker 對應的故事已 `passes: true` 時，BASE 取 HEAD」。
- committee 這個 run 有擋下東西（US-110、US-116 各否決一次，都是 review 兩輪沒抓到的），維持每個故事都跑。

## 6. 有效、值得沿用

- PRD 第 1 節「討論中確認、不要推翻的結論」：8 個故事沒有一個重新爭論設計。
- 檢查同時跑 manifest 與 3.4 的範本（[17]）：範本不會跟 manifest 漂移。
- 顏色、正式色都從 manifest 推：把 VS 改成「休息、正式色 `green`」跑完整閘門直接 PASS
  （US-116；只試過休息狀態）。
