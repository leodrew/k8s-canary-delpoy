#!/usr/bin/env bash
#
# scripts/validate.sh — 這個 repo 的「品質閘門」（quality gate）
#
# 為什麼需要這支腳本：
#   dev/k8s 裡面只有 Kubernetes / Istio 的 YAML、shell 腳本和中文文件，
#   沒有編譯器、沒有測試框架、沒有任何東西可以 build。也就是說在這支腳本
#   出現之前，這個 repo 「完全沒有」自動檢查 —— 一個打錯的縮排、一個被誤刪
#   的 ConfigMap key，要等到 kubectl apply 之後 Pod 起不來才會被發現。
#
#   這支腳本就是這個 repo 的 typecheck。從 repo root 執行：
#
#       bash scripts/validate.sh          （或 npm run validate）
#
#   exit code 0 = 全部通過，1 = 至少一項失敗。
#
# 維護規則（非常重要）：
#   每一次修改 canary-manual/ 底下的 manifest，都必須「在同一個 commit 裡」
#   往這支腳本加上對應的斷言。這是為了讓腳本在每一個 commit 上都是綠的，
#   也是為了防止後面的修改默默地把前面修好的東西弄壞 —— 例如把
#   user-name-attribute 從 sub 改回 preferred_username，或是刪掉某個
#   ConfigMap key 之後沒人發現。改了 manifest 卻沒加檢查，這件事就沒做完。
#
# 工具限制：
#   這台機器上只有 node / npm。沒有 kubectl、沒有 yq、沒有可用的 python
#   （只有 Microsoft Store 的殼）。所以 YAML 一律用 js-yaml 解析，而且用的是
#   釘在 devDependencies 裡的「本地」CLI（node_modules/.bin/js-yaml），
#   不是 `npx --yes js-yaml` —— 後者每次執行都要連網，斷網就整個閘門失效，
#   那就不叫閘門了。

# 刻意不用 set -e：一個檢查失敗時我們要繼續跑完其餘的檢查，
# 一次把所有問題列出來，而不是修一個跑一次。
set -uo pipefail

# --- 一律切到 repo root ------------------------------------------------------
# 讓這支腳本無論從哪個目錄被呼叫（repo root、scripts/、ralph/、CI）
# 結果都一樣。底下所有路徑因此都可以寫成相對於 repo root 的相對路徑。
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

JS_YAML="node_modules/.bin/js-yaml"

# --- Git Bash 的 argv 路徑轉換陷阱（實測過，不要拿掉這一行）------------------
# 這台機器上的 node 是 Windows 原生執行檔，而這支腳本跑在 MSYS2（Git Bash）底下。
# MSYS2 在把參數交給原生執行檔之前，會「好心地」把長得像 POSIX 絕對路徑的參數
# 翻譯成 Windows 路徑。於是：
#
#     node -e '...' "/gui_epmmFormQuery"
#         → node 收到的 argv 其實是 "C:/Program Files/Git/gui_epmmFormQuery"
#
# 這件事對這支腳本是致命的：底下每一個「期望值」都是靠 argv 傳進 node 的，而這個
# repo 的設定值有一大半是 /gui_epmmFormQuery 開頭的路徑。沒有這一行的話，那些
# 斷言會拿一個被竄改過的期望值去比對，結果是【永遠 FAIL】—— 而且錯誤訊息裡印出來
# 的「期望」長得像是有人在 ConfigMap 裡寫了 C:\Program Files，足以讓人查很久。
#
# 改用環境變數傳值也救不了（實測：MSYS2 連環境變數的值也會轉換）。
# MSYS2_ARG_CONV_EXCL='*' 是官方的關閉開關，意思是「所有參數都不要轉換」。
# 在 Linux / macOS 上這個變數不存在意義，設了也完全無害。
export MSYS2_ARG_CONV_EXCL='*'

# --- check helper ------------------------------------------------------------
# 用法：check <名稱> <指令> [參數...]
#
#   指令的 exit code 0 視為通過，印出 "PASS <名稱>"；
#   非 0 視為失敗，印出 "FAIL <名稱>" 並把指令的 stdout+stderr 縮排印出來，
#   同時把失敗計數加一。
#
# 指令是直接以參數陣列執行（"$@"），不經過 eval，所以像
#   check "..." node -e '...'
# 這種帶大量引號的 node 斷言可以原樣傳進來，不用擔心被 shell 二次解析。
# 需要 pipeline 或 shell 語法時再明確地包一層 bash -c。
CHECK_COUNT=0
FAIL_COUNT=0

check() {
  local name="$1"
  shift
  CHECK_COUNT=$((CHECK_COUNT + 1))

  local out
  if out="$("$@" 2>&1)"; then
    echo "PASS $name"
  else
    echo "FAIL $name"
    if [ -n "$out" ]; then
      printf '%s\n' "$out" | sed 's/^/         /'
    fi
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

# --- 前置檢查：本地 js-yaml 一定要在 -----------------------------------------
# 沒有它的話所有 YAML 檢查都會失敗，與其印出一整排看不懂的 FAIL，
# 不如直接告訴使用者要跑 npm install。
if [ ! -x "$JS_YAML" ]; then
  echo "FAIL preflight: 找不到 $JS_YAML"
  echo "         請先在 repo root 執行 npm install（js-yaml 是 devDependency）"
  exit 1
fi

echo "validate.sh — repo root: $REPO_ROOT"
echo

# =============================================================================
# 檢查 1：YAML 語法
# =============================================================================
# canary-manual/track-a 與 track-b 底下每一個 *.yaml 都必須能被 js-yaml 解析。
#
# 這裡用 find 動態列出檔案、而不是寫死清單，是為了讓之後新增的 manifest
# （例如 11-configmap-green.yaml）自動被納入檢查，
# 不需要有人記得回來更新這支腳本。
#
# js-yaml CLI 本身支援多文件（--- 分隔）的 YAML，track-b/base 底下有幾個
# 檔案就是這種格式，所以不需要另外處理。
echo "== [1] YAML 語法檢查 =="

while IFS= read -r manifest; do
  check "yaml-parse $manifest" "$JS_YAML" "$manifest"
done < <(find canary-manual/track-a canary-manual/track-b -type f -name '*.yaml' | sort)

# =============================================================================
# 之後的檢查加在這裡
# =============================================================================
# 加新檢查的慣例：
#   - 新開一個 "== [n] 說明 ==" 區段，說明「這個檢查在防什麼」
#   - 斷言 ConfigMap 內容時，一律解析 YAML，不要 grep 原始檔。
#     真正的設定藏在 data["application.yml"] 裡 —— 那是一份被當成字串塞進
#     另一份 YAML 的 YAML。要先解析外層檔案、再解析那個字串、最後對物件下斷言。
#     直接 grep 原始檔會被「被註解掉的行」騙過去（這些檔案裡有好幾處），
#     給出假的 PASS。

# =============================================================================
# 檢查 2：ConfigMap 必備 key（CANARY-COMPLETE.md 附錄 C.1）
# =============================================================================
# 為什麼要有這一項：
#   US-006 之後 Deployment 會改用 SPRING_CONFIG_LOCATION，那是 **replace** 語意 ——
#   jar 裡的 application.yml 完全不會被載入。所以 ConfigMap 漏掉的每一個 key，
#   都不是「退回 jar 裡的設定」，而是退回 Java 的 @Value 預設值；沒有預設值的
#   那幾個則是直接讓 pod 起不來，而且錯誤訊息不會指向 ConfigMap。
#
#   這一段釘住的是附錄 C.1 裡「漏掉 pod 就起不來」的那幾個 key。它們曾經真的
#   從這份檔案裡消失過（issuer-uri 就被誤刪過一次，track-b 那份還留著），
#   而在沒有這個檢查之前，那種刪除要等到 kubectl apply、Pod 進 CrashLoopBackOff
#   才會被發現。
#
# 為什麼比對「值」而不只是「存在」：
#   redirect-uri 最典型 —— 把它刪掉，Spring 會用自己的預設值頂上，key 看起來
#   還是「有設定」，但少了 /gui_epmmFormQuery 前綴，登入 callback 就進不來。
#   這一類錯誤只有比對實際值才抓得到。
#   值改了就要連這裡一起改，這是刻意的：這份 ConfigMap 是環境設定的唯一真相。
echo "== [2] ConfigMap 必備 key（附錄 C.1：漏掉 pod 起不來）=="

# track-a 的 ConfigMap（US-008 之後是 -blue / -green 兩份）。
# 底下每一項 key 檢查都對這個陣列裡的【每一份】各跑一次 —— 拆檔案時只要把新檔名
# 加進來，附錄 C 的所有 key 檢查就自動涵蓋兩份，不需要把檢查複製貼上一遍。
# 反過來說：忘記加，就是無聲地少檢查一整份 ConfigMap。
TRACK_A_CONFIGMAPS=(
  "canary-manual/track-a/release/10-configmap-blue.yaml"
  "canary-manual/track-a/release/11-configmap-green.yaml"
)

# 共用的斷言腳本。用法：
#   node -e "$CM_KEY_SCRIPT" <configmap 檔> <dotted.key.path> [期望值]
#
# 它做的事情正是這個 repo 的規則：先解析外層 ConfigMap，再把
# data["application.yml"] 這個「字串形式的 YAML」解析成物件，最後對物件下斷言。
# 不要改成 grep 原始檔 —— 這些檔案裡有好幾段被註解掉的設定，grep 會給出假的 PASS。
#
# 省略「期望值」時只檢查 key 存在。注意兩者的差別：
#   key 完全沒寫       → 路徑走不到，失敗
#   寫了 key 但沒有值  → 解析成 null，也算失敗（`issuer-uri:` 後面空白就是這種）
#   寫成空字串 ""      → 通過（app.security.required-role 就是刻意的空字串）
CM_KEY_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [file, keyPath, expected] = process.argv.slice(1);
const cm = y.load(fs.readFileSync(file, "utf8"));
const raw = cm && cm.data && cm.data["application.yml"];
if (typeof raw !== "string") {
  console.error(file + ": 沒有 data[\"application.yml\"]，這不是一份預期中的 ConfigMap");
  process.exit(1);
}
const app = y.load(raw);
let cur = app;
for (const seg of keyPath.split(".")) {
  if (cur === null || typeof cur !== "object" || !(seg in cur)) {
    console.error(file + ": 缺少 key  " + keyPath);
    process.exit(1);
  }
  cur = cur[seg];
}
if (cur === null) {
  console.error(file + ": key " + keyPath + " 有寫但沒有值（解析成 null）");
  process.exit(1);
}
if (expected !== undefined && String(cur) !== expected) {
  console.error(file + ": key " + keyPath + " 的值不對");
  console.error("  期望: " + expected);
  console.error("  實際: " + String(cur));
  process.exit(1);
}
'

# 用法：assert_cm_key <dotted.key.path> [期望值]
# 對 TRACK_A_CONFIGMAPS 裡的每一份 ConfigMap 各跑一次。
assert_cm_key() {
  local key="$1"
  shift
  local cm
  for cm in "${TRACK_A_CONFIGMAPS[@]}"; do
    check "cm-key $key ($(basename "$cm"))" node -e "$CM_KEY_SCRIPT" "$cm" "$key" "$@"
  done
}

# --- 附錄 C.1：這三個漏掉 pod 直接起不來 -------------------------------------
# issuer-uri：無預設值。jar 裡那份在 !test profile 的 document，replace 語意下
#   不會被載入，所以沒有東西可以退回 → OAuth2 client 建不起來，啟動失敗。
assert_cm_key "spring.security.oauth2.client.provider.keycloak.issuer-uri" \
  '${KEYCLOAK_ISSUER_URI}'

# post-logout-redirect-uri：後端是 @Value("${app.post-logout-redirect-uri}")，
#   【沒有預設值】→ Could not resolve placeholder → 啟動失敗。
#   注意這裡釘的是 app.* 頂層的 key；app.sso.post-logout-redirect-uri 是錯的
#   key 路徑，沒有任何程式讀它，所以那個路徑存在與否都救不了這個檢查。
assert_cm_key "app.post-logout-redirect-uri" \
  '${POST_LOGOUT_REDIRECT_URI:{baseUrl}/gui_epmmFormQuery/page/logged-out}'

# redirect-uri：Spring 有預設值，所以缺了不會啟動失敗 —— 它會安靜地變成
#   {baseUrl}/login/oauth2/code/{registrationId}（沒有 /gui_epmmFormQuery 前綴），
#   跟 redirectionEndpoint.baseUri 對不上，登入 callback 進不來。
#   這就是為什麼這一項一定要比對完整的值，光檢查 key 存在沒有意義。
assert_cm_key "spring.security.oauth2.client.registration.keycloak.redirect-uri" \
  '{baseUrl}/gui_epmmFormQuery/login/oauth2/code/{registrationId}'

# client-id / client-secret：附錄 C.1 一併列了這兩個。它們的「值」是從 Secret 經
#   envFrom 注入的，所以 ConfigMap 裡【只能是 ${...} 佔位符】（附錄 C.4）。把期望值
#   釘成佔位符本身有兩個作用：key 被刪掉會 FAIL，而且有人把真的 client secret 貼進
#   這份檔案時也會 FAIL —— ConfigMap 是明文的，任何拿得到 `kubectl get cm -o yaml`
#   的人都看得到它。
assert_cm_key "spring.security.oauth2.client.registration.keycloak.client-id" \
  '${KEYCLOAK_CLIENT_ID}'
assert_cm_key "spring.security.oauth2.client.registration.keycloak.client-secret" \
  '${KEYCLOAK_CLIENT_SECRET}'

# =============================================================================
# 檢查 3：ConfigMap 必備 key（附錄 C.2 / C.3：漏掉會靜默退回錯誤的預設值）
# =============================================================================
# 為什麼要有這一項：
#   檢查 [2] 釘住的是「漏掉 pod 起不來」那一類 —— 那一類其實是最安全的，因為它
#   會當場炸給你看。這一段釘住的是更危險的一類：漏掉之後 Spring 拿【自己的預設值】
#   頂上，pod 照樣起來、探針照樣綠燈，只有行為悄悄變了。session 從 8 小時縮成
#   30 分鐘、cookie 從 __Host-JSESSIONID 變回 JSESSIONID 去跟 Envoy 的親和 cookie
#   撞名、CSP header 整個不送 —— 這三件事都不會產生任何一行錯誤訊息，也不會有人
#   在 review 時看出來，因為「設定看起來還在」。
#
# 這一段的分工（對應 CANARY-COMPLETE.md 附錄 C）：
#   C.2 —— 預設值跟我們要的【不一樣】，所以一律比對「值」；光檢查 key 存在沒有用。
#   C.3 —— 預設值跟我們要的【剛好一樣】，漏掉不會改變行為，只會讓這份檔案不再是
#          設定的唯一真相（replace 語意下，讀的人沒有別的地方可以查）。所以這一組
#          只檢查存在，不把值釘死 —— 釘死的話等於把另一個 repo 的預設值也抄了一份
#          進來，那是自找的維護負擔。
echo "== [3] ConfigMap 必備 key（附錄 C.2 / C.3：漏掉會靜默退回錯誤的預設值）=="

# --- 附錄 C.2：預設值跟我們要的不一樣，所以一律比對「值」 ---------------------

# session cookie 名稱：漏掉會退回 JSESSIONID，一次失去兩件事 —— __Host- 前綴的
#   瀏覽器層保護，以及「不跟 DestinationRule consistentHash 用的 Envoy 親和 cookie
#   撞名」（見 3.3）。撞名之後的症狀是偶發性掉登入，最難查的那一種。
assert_cm_key "server.servlet.session.cookie.name" "__Host-JSESSIONID"

# session timeout：漏掉會退回 Spring 預設的 30 分鐘（預期 8 小時），而且會破壞
#   「Keycloak SSO Session Idle >= servlet session timeout」這條規則。
assert_cm_key "server.servlet.session.timeout" "8h"

# 排程執行緒數：漏掉會退回 1，於是 jar 裡的兩個排程（60 秒一次的 Keycloak token
#   refresh、30 秒一次的名單 reload —— 名單停用後它照跑）擠在同一條執行緒。
assert_cm_key "spring.task.scheduling.pool.size" "2"

# canary cookie path：漏掉會退回 Java 預設的 "/"，cookie 變成 host-wide，而且之後
#   CanaryCookies.clear() 清不掉它（Set-Cookie 要 name/Path/Domain 全對才會覆蓋）
#   —— 使用者會被黏在 canary 上直到 8 小時過期，連逃生門都救不了。
assert_cm_key "app.canary.cookie-path" "/gui_epmmFormQuery"

# actuator base-path：漏掉會退回 /actuator，而探針打的是帶前綴的路徑（見 3.6）
#   → 404。US-007 會把探針改成 health/liveness、health/readiness，更依賴這一行。
assert_cm_key "management.endpoints.web.base-path" "/gui_epmmFormQuery/actuator"

# user-name-attribute 不在這一段裡，它有自己的檢查 [4]。原因有兩個：它的斷言要
#   同時涵蓋 track-a 與 track-b（TRACK_A_CONFIGMAPS 只有 track-a），而且它的失效
#   模式特殊到值得一段專屬的錯誤訊息 —— 見底下檢查 [4]。

# csp-policy 不能用 assert_cm_key 直接比對整串：附錄 A.2 與 3.5.1 都明說這條政策
# 是會被改的（canary 那份可以先加一個新 origin 再回頭改 stable），把整串釘死等於
# 每次調政策都得改這支腳本。但「只檢查 key 存在」又擋不住真正的失效模式 ——
# `csp-policy: ""` 是合法 YAML，而空字串正好就是「header 完全不送」的那個值，
# assert_cm_key 會放它過（空字串是刻意允許的，見 CM_KEY_SCRIPT 的說明）。
# 所以這裡改用子字串比對：釘住政策的骨架，同時允許 origin 清單演進。
CM_KEY_CONTAINS_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [file, keyPath, needle] = process.argv.slice(1);
const cm = y.load(fs.readFileSync(file, "utf8"));
const raw = cm && cm.data && cm.data["application.yml"];
if (typeof raw !== "string") {
  console.error(file + ": 沒有 data[\"application.yml\"]，這不是一份預期中的 ConfigMap");
  process.exit(1);
}
const app = y.load(raw);
let cur = app;
for (const seg of keyPath.split(".")) {
  if (cur === null || typeof cur !== "object" || !(seg in cur)) {
    console.error(file + ": 缺少 key  " + keyPath);
    process.exit(1);
  }
  cur = cur[seg];
}
if (typeof cur !== "string" || !cur.includes(needle)) {
  console.error(file + ": key " + keyPath + " 少了必要的片段");
  console.error("  應包含: " + needle);
  console.error("  實際值: " + JSON.stringify(cur));
  process.exit(1);
}
'

# 用法：assert_cm_key_contains <dotted.key.path> <必須出現的子字串>
assert_cm_key_contains() {
  local key="$1" needle="$2"
  local cm
  for cm in "${TRACK_A_CONFIGMAPS[@]}"; do
    check "cm-key $key contains [$needle] ($(basename "$cm"))" \
      node -e "$CM_KEY_CONTAINS_SCRIPT" "$cm" "$key" "$needle"
  done
}

# frame-ancestors 'none' 是這條政策裡唯一真的有安全意義的指令（點擊劫持）；
# default-src 'self' 是整條政策的地基。這兩段還在，就代表沒有人「為了讓某個東西
# 動起來」把政策整條掏空成 default-src *。
assert_cm_key_contains "app.security.csp-policy" "frame-ancestors 'none'"
assert_cm_key_contains "app.security.csp-policy" "default-src 'self'"

# --- 附錄 C.3：值跟 Java 預設相同，只檢查存在 --------------------------------
# 「跟預設相同」不是省略的理由：US-006 之後是 replace 語意，jar 裡的
# application.yml 完全不會被載入，這份 ConfigMap 就是這個環境設定的唯一真相。
# 讀的人要能只看這個檔案就知道 app 怎麼跑，不必去翻另一個 repo 的 @Value 預設值。
# 這一組因此只檢查「有沒有寫」，不比對值 —— 值本來就等於預設，釘死它只是把別的
# repo 的預設值抄一份過來，之後對方改了這裡就會變成假警報。
for cm_key in \
  "app.context-prefix" \
  "app.frontend.url-prefix" \
  "app.frontend.resource-location" \
  "app.frontend.index-path" \
  "app.frontend.classpath-base" \
  "app.canary.entry-path" \
  "app.canary.roster-file" \
  "app.canary.roster-reload-ms" \
  "app.silent-auth.enabled" \
  "app.silent-auth.hint-cookie-name" \
  "app.silent-auth.hint-cookie-max-age-seconds" \
  "app.silent-auth.cookie-secure" \
  "app.token-refresh.enabled" \
  "app.token-refresh.skew-seconds" \
  "app.token-refresh.schedule-rate-ms" \
  "app.security.csp-report-only" \
  "app.security.required-role" \
  "app.privilege.enabled" \
  "app.downstream.base-url" \
  "app.third-party.base-url"
do
  assert_cm_key "$cm_key"
done

# leave-path 是 C.3 裡唯一一個把值釘死的例外，附錄 C.3 也特別點名了它：這個值同時
# 被 CanaryLeaveController 的 @GetMapping、SecurityConfig 的 permitAll 清單、
# CanaryEvictionFilter 的 pass-through 三處讀取。值寫錯不是「退回預設」，而是三處
# 對不上、逃生門安靜地失效 —— 而它存在的意義正好是「其他東西都壞了的時候」。
assert_cm_key "app.canary.leave-path" "/gui_epmmFormQuery/canary/leave"

# =============================================================================
# 檢查 4：user-name-attribute 必須是 sub（track-a 與 track-b 兩份都要）
# =============================================================================
# 為什麼這一項要獨立成一段，而不是併進檢查 [3]：
#
#   1. 它的涵蓋範圍不一樣。上面 TRACK_A_CONFIGMAPS 裡的 key（附錄 C.1/C.2/C.3）
#      是「track-a 的 ConfigMap 必須完整」這件事，track-b 不在這次的範圍內。
#      但 preferred_username 這個回歸【兩份檔案裡都有】，所以這一項的斷言必須
#      同時打到兩個 track —— 只修 track-a 的話，哪天有人從 track-b 複製設定過來，
#      就把它原樣搬回來了。
#
#   2. 它的失效模式值得一段專屬的錯誤訊息。這個 key 的危險不是「漏掉」——
#      Spring 自己的預設剛好就是 sub，漏掉反而是對的。危險的是有人【寫回】
#      preferred_username（這兩份檔案上一版就是那樣）。所以底下的腳本會特別
#      認出那個值，並且把「為什麼不行」整段印出來，而不是只說「值不對」。
#
# 這個回歸會造成什麼：
#   user-name-attribute 決定 Authentication.getName() 回傳哪個 claim，而
#   InMemoryOAuth2AuthorizedClientService 拿那個字串當 key 存 access / refresh
#   token。OIDC 只保證 sub 穩定且唯一；Keycloak 的 preferred_username 可以被改、
#   也可以在帳號刪除後回收給新人 —— 回收之後新的人算出同一個 key，會拿到前一個人
#   的 token，然後以那個身分呼叫下游。這是 review F15 的結論，
#   CANARY-COMPLETE.md 附錄 C.2 也把它列為「絕對不能寫成 preferred_username」。
#
# 為什麼不能只檢查 key 存在：存在檢查對這一項完全沒有防護力 ——
#   preferred_username 是一個「存在而且有值」的合法設定，只是值是錯的。
echo "== [4] user-name-attribute 必須是 sub（兩個 track）=="

# 涵蓋兩個 track 的清單 —— US-008 之後是三份：track-a 的 -blue / -green
# 加上 track-b 那一份。刻意不跟 TRACK_A_CONFIGMAPS 合併：那個陣列的語意是
# 「track-a 必須完整的那幾份 ConfigMap」，把 track-b 塞進去會讓附錄 C 的每一項
# key 檢查都跑到 track-b 上，而 track-b 這次沒有被補齊，會噴出一整排假失敗。
# 新增 track-a 的 ConfigMap 時【兩個陣列都要加】：漏掉 TRACK_A_CONFIGMAPS 會少掉
# 附錄 C 的 key 檢查，漏掉這個陣列則會少掉「不得寫回 preferred_username」和
# 「死設定不得復活」—— 兩種都是無聲地少檢查一整份檔案。
BOTH_TRACK_CONFIGMAPS=(
  "canary-manual/track-a/release/10-configmap-blue.yaml"
  "canary-manual/track-a/release/11-configmap-green.yaml"
  "canary-manual/track-b/release/10-configmap-1.2.3.yaml"
)

# 檢查名稱要帶上 track，不能只用 basename。US-008 把 track-a 那份改名成
# 10-configmap-blue.yaml 之後檔名不再撞（track-b 那份還叫 10-configmap-1.2.3.yaml），
# 但「哪一軌」仍然是讀 FAIL 訊息時第一個要知道的事，而且 track-b 哪天照附錄 C
# 補齊、跟著改名成 -blue 的話就又撞回去了。這個 helper 把 track 名字帶出來：
#   canary-manual/track-a/release/10-configmap-blue.yaml → track-a/10-configmap-blue.yaml
cm_label() {
  printf '%s/%s' "$(basename "$(dirname "$(dirname "$1")")")" "$(basename "$1")"
}

USER_NAME_ATTRIBUTE_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [file] = process.argv.slice(1);
const KEY = "spring.security.oauth2.client.provider.keycloak.user-name-attribute";
const cm = y.load(fs.readFileSync(file, "utf8"));
const raw = cm && cm.data && cm.data["application.yml"];
if (typeof raw !== "string") {
  console.error(file + ": 沒有 data[\"application.yml\"]，這不是一份預期中的 ConfigMap");
  process.exit(1);
}
const app = y.load(raw);
let cur = app;
for (const seg of KEY.split(".")) {
  if (cur === null || typeof cur !== "object" || !(seg in cur)) {
    console.error(file + ": 缺少 key  " + KEY);
    console.error("  Spring 的預設剛好就是 sub，所以漏掉不會馬上壞 —— 但 US-006 之後是");
    console.error("  replace 語意，這份 ConfigMap 是這個環境設定的唯一真相，而這一行的");
    console.error("  存在本身就是給下一個人的說明（review F15）。請把它寫回來。");
    process.exit(1);
  }
  cur = cur[seg];
}
if (cur === "preferred_username") {
  console.error(file + ": user-name-attribute 又被寫回 preferred_username 了。");
  console.error("  這是 review F15 明確禁止的值，不是風格問題：");
  console.error("    Authentication.getName() 是 InMemoryOAuth2AuthorizedClientService");
  console.error("    存 access / refresh token 用的 key。OIDC 只保證 sub 穩定且唯一；");
  console.error("    Keycloak 的 preferred_username 可以被改、也可以在帳號刪除後回收給");
  console.error("    新人 —— 回收之後新的人會算出同一個 key，拿到【前一個人的 token】。");
  console.error("  正確的值是 sub。詳見 CANARY-COMPLETE.md 附錄 C.2 與該檔案裡的註解。");
  process.exit(1);
}
if (cur !== "sub") {
  console.error(file + ": user-name-attribute 的值不對");
  console.error("  期望: sub");
  console.error("  實際: " + JSON.stringify(cur));
  process.exit(1);
}
'

for cm in "${BOTH_TRACK_CONFIGMAPS[@]}"; do
  check "user-name-attribute=sub ($(cm_label "$cm"))" \
    node -e "$USER_NAME_ATTRIBUTE_SCRIPT" "$cm"
done

# =============================================================================
# 檢查 5：死設定不得復活 —— app.cors / app.sso / app.test-endpoints（兩個 track）
# =============================================================================
# 為什麼要有這一項：
#   這三塊是從兩份 ConfigMap 裡刪掉的「死設定」—— 後端【沒有任何一行程式讀它們】
#   （CANARY-COMPLETE.md 附錄 C.4）。刪掉它們不會改變任何行為，而這正是它們危險
#   的地方：加回來也一樣不會改變任何行為，所以不會有任何症狀讓人發現加錯了。
#   檢查 [2]/[3] 防的是「key 消失」，這一項防的是反方向 ——「key 長回來」。
#
#   死設定比沒有設定更糟，因為它會主動把查問題的人帶往錯誤的方向：
#     - app.cors.*   出 CORS 問題時一定有人回來改 allowed-origins。但 BFF 是同源
#                    架構，SecurityConfig 只有一行 // No .cors()（review F4），
#                    該回 Access-Control-Allow-Origin 的是【對方的伺服器】——
#                    在這裡改什麼都不會有效果，而查錯方向花掉的時間就是故障時間
#                    （附錄 A.1）。
#     - app.sso.*    錯的 key 路徑。這一塊最陰險：它「看起來」把登出導向設定好了，
#                    於是沒有人會去懷疑那個真正沒有 Java 預設值、缺了就
#                    CrashLoopBackOff 的 app.post-logout-redirect-uri（檢查 [2]）。
#     - app.test-endpoints.*  沒有任何程式讀它。
#
#   最可能讓它們復活的路徑是「從舊版本、或從另一個 track 整段複製設定過來」，
#   所以這一項跟檢查 [4] 一樣涵蓋【兩個 track】—— 只擋 track-a 的話，哪天有人
#   從 track-b 抄設定過來就原樣搬回來了。
#
# 為什麼是解析 YAML 而不是 grep：
#   兩份檔案裡現在都有一段解釋「為什麼刪掉」的註解，而那段註解本身就寫著
#   app.cors.* / app.sso.* 這幾個字。grep 會被它打到，於是這個檢查會永遠 FAIL，
#   然後被人改成「先 grep -v 掉註解」那種一碰就碎的寫法。解析後的物件上不存在
#   註解，問「這個 key 在不在」才是問對問題。
echo "== [5] 死設定不得復活：app.cors / app.sso / app.test-endpoints（兩個 track）=="

# 跟前面幾個斷言腳本相反：路徑走得到就是失敗。
# 注意「走不到」有兩種都算通過（key 完全沒寫、父層根本不存在），
# 而「寫了 key 但沒有值」（例如只留一行 `cors:`）算【失敗】—— 那仍然是一個
# 會被讀到的 key，也仍然會把下一個人引到錯的地方去。
CM_KEY_ABSENT_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [file, keyPath, why] = process.argv.slice(1);
const cm = y.load(fs.readFileSync(file, "utf8"));
const raw = cm && cm.data && cm.data["application.yml"];
if (typeof raw !== "string") {
  console.error(file + ": 沒有 data[\"application.yml\"]，這不是一份預期中的 ConfigMap");
  process.exit(1);
}
let cur = y.load(raw);
for (const seg of keyPath.split(".")) {
  if (cur === null || typeof cur !== "object" || !(seg in cur)) {
    process.exit(0);
  }
  cur = cur[seg];
}
console.error(file + ": " + keyPath + " 又出現了 —— 這是一塊沒有任何程式讀的死設定。");
console.error("  " + why);
console.error("  把它加回來不會改變任何行為，所以不會有症狀提醒你加錯了；");
console.error("  但下一個查問題的人會先在它身上花掉時間。請把它刪掉。");
console.error("  見 CANARY-COMPLETE.md 附錄 C.4（不要寫進 ConfigMap 的）。");
process.exit(1);
'

# 用法：assert_cm_key_absent <dotted.key.path> <為什麼不能有>
# 跟檢查 [4] 一樣跑 BOTH_TRACK_CONFIGMAPS，而且一樣用 cm_label 而不是 basename ——
# 兩個 track 的檔名一模一樣，用 basename 的話兩行輸出會長得完全相同，
# FAIL 時看不出是哪一份壞了。
assert_cm_key_absent() {
  local key="$1" why="$2"
  local cm
  for cm in "${BOTH_TRACK_CONFIGMAPS[@]}"; do
    check "cm-key-absent $key ($(cm_label "$cm"))" \
      node -e "$CM_KEY_ABSENT_SCRIPT" "$cm" "$key" "$why"
  done
}

assert_cm_key_absent "app.cors" \
  "BFF 是同源架構，SecurityConfig 刻意沒有 .cors()（review F4），而且有測試守著；CORS 該由對方的伺服器回，見附錄 A.1。"
assert_cm_key_absent "app.sso" \
  "錯的 key 路徑，後端沒有一行程式讀它。正確的是 app.post-logout-redirect-uri（app.* 頂層），由檢查 [2] 釘住。"
assert_cm_key_absent "app.test-endpoints" \
  "沒有任何程式讀它；測試端點的開關不在 ConfigMap 裡。"

# =============================================================================
# 檢查 6：設定載入路徑 —— SPRING_CONFIG_LOCATION 要對上真正的 mount 點
# =============================================================================
# 為什麼要有這一項：
#   這是「pod 現在為什麼起不來」的直接原因（CANARY-COMPLETE.md 3.1），而它的失效
#   方式有兩種，兩種的錯誤訊息都不會指向那一行 env：
#
#     1. 變數【名字】錯。原本兩份 Deployment 寫的是 SPRING_CONFIG_ADDITIONAL_LOCATION
#        —— 那是另一個變數，merge 語意，它蓋不掉 image 內建的同名
#        SPRING_CONFIG_LOCATION=file:/config/application.yaml（Dockerfile:120），
#        而這個 repo 從來不往 /config 掛東西 → Spring Boot 對找不到的非 optional:
#        location 丟 ConfigDataLocationNotFoundException → CrashLoopBackOff。
#     2. 變數【路徑】跟 volumeMount 對不上。改了 mountPath 卻沒回頭改 env（或反過來）
#        是同一個症狀，而改 mountPath 的人通常不會想到 env 也綁著這個值。
#
#   所以底下不是只比對一個寫死的字串，而是把 env 的值跟這份 manifest 自己的
#   config volumeMount mountPath【互相對照】—— 任何一邊被單獨改動都會 FAIL。
#
# 為什麼是解析 YAML 而不是 grep 原始檔：
#   US-006 依這個 repo 的慣例，在 env 上面留了一整段註解解釋「原本是
#   SPRING_CONFIG_ADDITIONAL_LOCATION、為什麼那樣是錯的」。那段註解本身就寫著
#   SPRING_CONFIG_ADDITIONAL_LOCATION 這幾個字，所以 grep 版本的檢查會被自己的
#   說明文字打到、變成永遠 FAIL，然後被人改成「先 grep -v 掉註解」那種一碰就碎的
#   寫法。解析後的物件上不存在註解，問「有沒有這個 env 項目」才是問對問題 ——
#   跟檢查 [5] 是同一個道理。
echo "== [6] 設定載入路徑：SPRING_CONFIG_LOCATION 對上 mount 點 =="

# track-a 的兩份 Deployment。US-007（探針路徑）與 US-009（config-hash 註解）的
# 檢查都會再用到這個陣列，不要另外複製一份清單。
# 這兩個檔名彼此不同，所以這一組可以直接用 basename 當檢查名稱，
# 不需要像 ConfigMap 那樣走 cm_label（那兩份的檔名一模一樣）。
TRACK_A_DEPLOYMENTS=(
  "canary-manual/track-a/release/20-deployment-blue.yaml"
  "canary-manual/track-a/release/21-deployment-green.yaml"
)

# 期望值寫死在腳本裡、不從 argv 傳，理由跟檢查 [4] 一樣：這一段要比對的東西不只
# 一個值，而且腳本裡本來就要印出「為什麼不行」的整段說明。
SPRING_CONFIG_LOCATION_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [file] = process.argv.slice(1);
const EXPECTED = "file:/app/config/application.yml";
const BAD = "SPRING_CONFIG_ADDITIONAL_LOCATION";

const docs = y.loadAll(fs.readFileSync(file, "utf8")).filter(Boolean);

// 深走整棵樹收集指定 key 的值。不寫死 spec.template.spec.containers 這條路徑，
// 是為了讓同一段腳本對 Deployment 與 track-b 的 Rollout 都適用。
function collect(node, key, out) {
  if (Array.isArray(node)) { for (const v of node) collect(v, key, out); return out; }
  if (node && typeof node === "object") {
    for (const k of Object.keys(node)) {
      if (k === key) out.push(node[k]);
      collect(node[k], key, out);
    }
  }
  return out;
}

const containers = [].concat(...collect(docs, "containers", []));
if (containers.length === 0) {
  console.error(file + ": 找不到任何 container，這不是一份預期中的 workload manifest");
  process.exit(1);
}

let failed = false;
for (const c of containers) {
  const where = file + " (container " + c.name + ")";
  const env = Array.isArray(c.env) ? c.env : [];

  if (env.some(e => e && e.name === BAD)) {
    console.error(where + ": 又出現 " + BAD + " 了。");
    console.error("  那是 merge 語意的【另一個變數】，蓋不掉 image 內建的同名");
    console.error("  SPRING_CONFIG_LOCATION=file:/config/application.yaml，於是 image 那個");
    console.error("  沒有東西掛的壞路徑依然生效 → CrashLoopBackOff。要改的是變數名稱，");
    console.error("  不只是路徑。見 CANARY-COMPLETE.md 3.1。");
    failed = true;
  }

  const hits = env.filter(e => e && e.name === "SPRING_CONFIG_LOCATION");
  if (hits.length !== 1) {
    console.error(where + ": SPRING_CONFIG_LOCATION 有 " + hits.length + " 項，應該剛好 1 項");
    failed = true;
    continue;
  }
  const val = hits[0].value;

  if (val !== EXPECTED) {
    console.error(where + ": SPRING_CONFIG_LOCATION 的值不對");
    console.error("  期望: " + EXPECTED);
    console.error("  實際: " + JSON.stringify(val));
    failed = true;
  }

  const mounts = Array.isArray(c.volumeMounts) ? c.volumeMounts : [];
  const cfg = mounts.find(m => m && m.name === "config");
  if (!cfg) {
    console.error(where + ": 找不到名為 config 的 volumeMount");
    console.error("  ConfigMap 沒掛進來的話，SPRING_CONFIG_LOCATION 指到哪都沒有意義。");
    failed = true;
    continue;
  }
  const derived = "file:" + cfg.mountPath + "/application.yml";
  if (val !== derived) {
    console.error(where + ": SPRING_CONFIG_LOCATION 跟 config volumeMount 對不上");
    console.error("  mountPath 是 " + cfg.mountPath + " → env 應該是 " + derived);
    console.error("  env 實際是 " + JSON.stringify(val));
    console.error("  這兩個值是綁在一起的：只改其中一邊，Spring 就會去讀一個沒有東西掛");
    console.error("  的路徑 → ConfigDataLocationNotFoundException → CrashLoopBackOff。");
    failed = true;
  }
}
process.exit(failed ? 1 : 0);
'

for dep in "${TRACK_A_DEPLOYMENTS[@]}"; do
  check "spring-config-location $(basename "$dep")" \
    node -e "$SPRING_CONFIG_LOCATION_SCRIPT" "$dep"
done

# --- 反方向：SPRING_CONFIG_ADDITIONAL_LOCATION 不得出現在任何 manifest 裡 -----
# 上面那段只看 track-a 的兩份 Deployment。這一段掃過 canary-manual/ 底下【每一份】
# *.yaml，防的是「新加的 manifest 從舊檔案複製 env 區塊」這條復活路徑 ——
# 跟檢查 [5] 擋死設定復活是同一個思路。
#
# 掃的是解析後的物件（JSON.stringify 整份文件），所以：
#   - env 的 name、值、甚至 ConfigMap data 裡夾帶的字串都掃得到
#   - YAML 註解掃不到（它們在解析後就不存在了）—— 這正是要的行為，
#     因為 US-006 寫的那段說明註解本身就含有這個變數名。
#
# 兩個刻意不掃的東西，理由寫在這裡免得下一個人以為是漏掉：
#   - *.md 文件（尤其 CANARY-COMPLETE.md 3.1 與 5.x）。那些地方提到這個變數名是
#     在【解釋為什麼它是錯的】，把它們掃進來等於要求刪掉那段說明。
#   - canary-manual/track-b/release/20-rollout.yaml。track-b 這一軌不在這次的範圍
#     內，而它的 ConfigMap 沒有被 US-002/US-003 補齊（附錄 C.2 / C.3 那一批 key
#     都還沒寫）。在那個狀態下把它一起翻成 replace 語意，會讓 session timeout
#     悄悄縮成 30 分鐘、cookie 改回 JSESSIONID、CSP header 整個不送 —— 那是把
#     manifest 改得更糟，不是更好，跟 US-006 排在 US-002..US-005 後面是同一個理由。
#     要修 track-b 的話，順序是：先照附錄 C 補齊 track-b 的 ConfigMap，再把它從
#     這行排除清單拿掉，兩件事在同一個 commit 裡。
SPRING_CONFIG_SWEEP_SKIP="canary-manual/track-b/release/20-rollout.yaml"

SPRING_CONFIG_ADDITIONAL_ABSENT_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [file] = process.argv.slice(1);
const BAD = "SPRING_CONFIG_ADDITIONAL_LOCATION";
const docs = y.loadAll(fs.readFileSync(file, "utf8")).filter(Boolean);
if (JSON.stringify(docs).includes(BAD)) {
  console.error(file + ": 出現了 " + BAD + "。");
  console.error("  這個變數是 merge 語意，而 image 內建的是同名的");
  console.error("  SPRING_CONFIG_LOCATION=file:/config/application.yaml（Dockerfile:120）——");
  console.error("  設了前者【蓋不掉】後者，image 那個沒有東西掛的路徑依然生效，");
  console.error("  結果是 ConfigDataLocationNotFoundException → CrashLoopBackOff。");
  console.error("  正確寫法：name 用 SPRING_CONFIG_LOCATION，value 對上 config");
  console.error("  volumeMount 的 mountPath。見 CANARY-COMPLETE.md 3.1。");
  process.exit(1);
}
process.exit(0);
'

while IFS= read -r manifest; do
  if [ "$manifest" = "$SPRING_CONFIG_SWEEP_SKIP" ]; then
    continue
  fi
  check "no-additional-location $manifest" \
    node -e "$SPRING_CONFIG_ADDITIONAL_ABSENT_SCRIPT" "$manifest"
done < <(find canary-manual -type f -name '*.yaml' | sort)

# =============================================================================
# 檢查 7：探針 —— liveness 與 readiness 必須是不同的端點，且路徑對得上 ConfigMap
# =============================================================================
# 為什麼要有這一項：
#   原本三個探針都打 /gui_epmmFormQuery/actuator/health（把所有依賴都算進去的聚合
#   端點）。共用它的失效模式是：Keycloak 或下游 API 抖一下 → readiness 掉的同時
#   liveness 也掉 → kubelet 直接【重啟】pod。一次幾秒鐘的依賴故障被放大成一次全部
#   pod 的滾動重啟，而重啟會清掉 in-memory 的 HttpSession → 所有人被登出。
#   把它改回去不會有任何立即症狀（探針照樣綠燈），要等到某天依賴真的抖一下才會炸，
#   而那時候沒有人會把「大家被登出」聯想到這三行路徑 —— 所以要用檢查釘住。
#
# 為什麼是從 ConfigMap【推導】期望值，而不是各自釘一個常數：
#   這三個路徑同時綁著 ConfigMap 的兩個 key（CANARY-COMPLETE.md 3.6）：
#     - management.endpoint.health.probes.enabled: true  → 這兩個端點才存在
#     - management.endpoints.web.base-path              → 決定路徑前綴
#   兩邊各自跟寫死的字串比對，只擋得住「兩邊都改錯」；真正會發生的是「改了
#   base-path 卻沒回頭改 Deployment」—— 而改 base-path 的人根本不會想到探針也綁著
#   這個值。所以底下是先從 Deployment 讀出它自己掛的是哪一份 ConfigMap（走 config
#   volume 的 configMap.name，再用 metadata.name 去 TRACK_A_CONFIGMAPS 裡找），
#   從那份 ConfigMap 讀出 base-path，推出探針路徑應該長什麼樣，再跟實際的比。
#   任何一邊被單獨改動都會 FAIL。US-008 把 ConfigMap 拆成 -blue / -green 之後，
#   這段程式會自動各自對到自己那一軌，不需要修改。
#
# 刻意不涵蓋 track-b：
#   canary-manual/track-b/release/20-rollout.yaml 的三個探針仍然打聚合端點，而且
#   刻意不動 —— track-b 的 ConfigMap 沒有 probes.enabled（附錄 C 那一批 key 都還沒
#   補齊，見檢查 [6] 的排除說明），在那個狀態下把路徑換成 health/readiness 會變成
#   404，readiness 永遠不過、pod 永遠不進 Endpoints，那比現況糟得多。
#   解除條件跟檢查 [6] 一樣：先補齊 track-b 的 ConfigMap，再把它的探針一起改。
echo "== [7] 探針：liveness / readiness 分開，且對得上 ConfigMap =="

# 先釘住 ConfigMap 這一半：沒有這個開關，health/liveness 與 health/readiness
# 這兩個端點根本不會被註冊，探針會拿到 404 —— readiness 404 = pod 永遠不進
# Endpoints，滾動更新會卡死在第一個新 pod 上。
# （Spring Boot 在 K8s 裡會自動打開這個開關，所以漏掉「可能」還是會動 ——
#  正因為如此更要釘住：那是隱式的環境偵測，換個跑法就沒了。）
assert_cm_key "management.endpoint.health.probes.enabled" "true"

PROBE_PATHS_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [file, ...cmFiles] = process.argv.slice(1);

function collect(node, key, out) {
  if (Array.isArray(node)) { for (const v of node) collect(v, key, out); return out; }
  if (node && typeof node === "object") {
    for (const k of Object.keys(node)) {
      if (k === key) out.push(node[k]);
      collect(node[k], key, out);
    }
  }
  return out;
}

// ConfigMap 索引：metadata.name -> 解析後的 application.yml。
// Deployment 引用的是【名字】不是檔名，所以要先建這個索引才對得起來。
const byName = new Map();
for (const f of cmFiles) {
  const cm = y.load(fs.readFileSync(f, "utf8"));
  if (!cm || !cm.metadata || !cm.data || typeof cm.data["application.yml"] !== "string") continue;
  byName.set(cm.metadata.name, { file: f, app: y.load(cm.data["application.yml"]) });
}

const docs = y.loadAll(fs.readFileSync(file, "utf8")).filter(Boolean);
const containers = [].concat(...collect(docs, "containers", []));
const volumes = [].concat(...collect(docs, "volumes", []));
if (containers.length === 0) {
  console.error(file + ": 找不到任何 container，這不是一份預期中的 workload manifest");
  process.exit(1);
}

const cfgVol = volumes.find(v => v && v.name === "config");
if (!cfgVol || !cfgVol.configMap || !cfgVol.configMap.name) {
  console.error(file + ": 找不到名為 config 的 volume（或它不是 configMap）");
  process.exit(1);
}
const cmName = cfgVol.configMap.name;
const entry = byName.get(cmName);
if (!entry) {
  console.error(file + ": 它掛的 ConfigMap 叫 " + cmName + "，但那個名字不在已知的");
  console.error("  track-a ConfigMap 清單裡（validate.sh 的 TRACK_A_CONFIGMAPS）。");
  console.error("  探針路徑的期望值是從那份 ConfigMap 的 base-path 推導出來的，");
  console.error("  對不到檔案就無從檢查。改 ConfigMap 名字時要一起更新那個陣列。");
  process.exit(1);
}

const app = entry.app;
const mgmt = (app && app.management) || {};
const basePath = mgmt.endpoints && mgmt.endpoints.web && mgmt.endpoints.web["base-path"];
if (typeof basePath !== "string") {
  console.error(entry.file + ": 讀不到 management.endpoints.web.base-path");
  console.error("  （檢查 [3] 也會抓到這一項，先修那邊。）");
  process.exit(1);
}
const probesEnabled = mgmt.endpoint && mgmt.endpoint.health &&
  mgmt.endpoint.health.probes && mgmt.endpoint.health.probes.enabled;
if (probesEnabled !== true) {
  console.error(entry.file + ": management.endpoint.health.probes.enabled 不是 true，");
  console.error("  但 " + file + " 的探針打的是 health/liveness、health/readiness。");
  console.error("  這兩個端點只有在那個開關打開時才存在 → 探針會拿到 404 →");
  console.error("  readiness 永遠不過 → pod 永遠不進 Endpoints。兩邊要一起改。");
  process.exit(1);
}

const WANT = {
  startupProbe:   basePath + "/health/readiness",
  readinessProbe: basePath + "/health/readiness",
  livenessProbe:  basePath + "/health/liveness",
};

let failed = false;
for (const c of containers) {
  const where = file + " (container " + c.name + ")";
  for (const p of ["startupProbe", "readinessProbe", "livenessProbe"]) {
    const probe = c[p];
    if (!probe || !probe.httpGet || typeof probe.httpGet.path !== "string") {
      console.error(where + ": 缺少 " + p + " 的 httpGet.path");
      console.error("  三個探針都要有。少了 liveness，卡死（但沒 crash）的 JVM 不會被重啟；");
      console.error("  少了 readiness，滾動更新會把還沒暖機完的 pod 直接放進 Endpoints。");
      failed = true;
      continue;
    }
    if (probe.httpGet.path !== WANT[p]) {
      console.error(where + ": " + p + " 的路徑不對");
      console.error("  期望: " + WANT[p]);
      console.error("  實際: " + probe.httpGet.path);
      console.error("  期望值是從 " + entry.file + " 的");
      console.error("  management.endpoints.web.base-path (" + basePath + ") 推導出來的 ——");
      console.error("  改了 base-path 就要回頭改這裡，反之亦然。見 CANARY-COMPLETE.md 3.6。");
      failed = true;
    }
  }

  // 即使上面每一項都對，這一段還是獨立寫出來：它要防的不是「路徑打錯字」，
  // 而是有人（例如為了「讓探針一致」）把 liveness 改成跟 readiness 同一個端點。
  // 那個改動看起來很無害、而且不會有任何立即症狀。
  const lp = c.livenessProbe && c.livenessProbe.httpGet && c.livenessProbe.httpGet.path;
  const rp = c.readinessProbe && c.readinessProbe.httpGet && c.readinessProbe.httpGet.path;
  if (typeof lp === "string" && lp === rp) {
    console.error(where + ": liveness 與 readiness 打【同一個】路徑 (" + lp + ")");
    console.error("  這兩個問的是不同的問題，不能共用端點：");
    console.error("    readiness 掉 = 暫時退出 Endpoints，依賴好了就自己回來；");
    console.error("    liveness  掉 = kubelet 【重啟】pod。");
    console.error("  共用之後，Keycloak 或下游抖一下就會讓全部 pod 滾動重啟，");
    console.error("  而重啟會清掉 in-memory 的 HttpSession —— 所有人被登出。");
    console.error("  見 CANARY-COMPLETE.md 3.6。");
    failed = true;
  }
}
process.exit(failed ? 1 : 0);
'

for dep in "${TRACK_A_DEPLOYMENTS[@]}"; do
  check "probe-paths $(basename "$dep")" \
    node -e "$PROBE_PATHS_SCRIPT" "$dep" "${TRACK_A_CONFIGMAPS[@]}"
done

# =============================================================================
# 檢查 8：ConfigMap 拆成 -blue / -green 之後的四件事
# =============================================================================
# 為什麼要有這一項：
#   US-008 把「一份共用、名稱帶版本號、immutable」的 ConfigMap 換成「每軌一份、
#   名稱固定、可覆寫」。這個換法解掉了三個問題（CANARY-COMPLETE.md 2.1 / 2.2），
#   但也開了四個新的失效方式，而且四個都不會產生指向真正原因的錯誤訊息：
#
#     1. immutable: true 長回來。名稱固定代表這個物件會被反覆 apply 覆寫，
#        而 immutable 的 ConfigMap 連 data 都不能改 —— kubectl apply 直接以
#        "field is immutable" 失敗。它失敗的時間點是【發布當下】，而唯一的出路
#        是先 delete 再 create：那個空窗期裡任何一個掛著它的 pod 只要重啟，
#        就會卡在 ContainerCreating。
#     2. 名稱又帶上版本號。那會把「三處版本號人工同步」整套問題帶回來，
#        而且跟 cleanup 互咬：cleanup 只留 3 份舊 ConfigMap，回滾深度超過 3 版時
#        那一份已經被刪掉 → pod 卡在 ContainerCreating，回不去。
#     3. 兩份的 data 開始漂移。拆檔案這個動作本身不該引進任何設定差異；
#        允許分歧的 key 只有 3.5.1 那幾個，而且必須是刻意的動作。
#     4. Deployment 掛到【別軌】的那一份。這是四個裡最安靜的一個：pod 正常起來、
#        探針正常綠燈，只是讀著另一軌的設定 —— 症狀是「改了新版色的設定卻沒有
#        生效」，而拆成兩份的意義整個消失。
#
# 為什麼第 4 項用推導而不是各自釘一個常數：
#   Deployment 引用的是 ConfigMap 的 metadata.name（不是檔名），而「該掛哪一份」
#   由這份 Deployment 自己的 version label 決定。所以底下的做法是：從 Deployment
#   讀出 version（blue / green）→ 推出它該掛哪一軌 → 用 configMap.name 去
#   TRACK_A_CONFIGMAPS 建的索引裡查 → 比對那份 ConfigMap 的 labels.track。
#   任何一邊被單獨改動都會 FAIL，跟檢查 [6]（env ↔ mountPath）和檢查 [7]
#   （探針 ↔ base-path）是同一個手法。查不到名字時【必須 FAIL】而不是 skip ——
#   查不到就跳過，等於改個名字就能讓這個檢查靜靜消失。
echo "== [8] ConfigMap 拆軌：固定名稱、可覆寫、兩份相同、各掛各的 =="

# --- 8a. 兩份檔案都要在 ------------------------------------------------------
# 底下所有斷言（以及檢查 [2]/[3] 的每一個 key）都靠這兩個檔案存在。檔案不見時
# js-yaml 會噴 ENOENT，那也算 FAIL —— 但那是一整串堆疊，不如在這裡先明講
# 「這一份不見了」。改檔名時漏改 TRACK_A_CONFIGMAPS 也是撞這一項。
for cm in "${TRACK_A_CONFIGMAPS[@]}"; do
  check "cm-exists $(cm_label "$cm")" test -f "$cm"
done

# --- 8b. 結構：沒有 immutable、名稱不帶版本號、track label 對得上名稱 --------
CONFIGMAP_SPLIT_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [file, ...depFiles] = process.argv.slice(1);
const cm = y.load(fs.readFileSync(file, "utf8"));
if (!cm || cm.kind !== "ConfigMap" || !cm.metadata) {
  console.error(file + ": 這不是一份 ConfigMap");
  process.exit(1);
}
let failed = false;

if ("immutable" in cm) {
  console.error(file + ": 又出現 immutable 了（值：" + JSON.stringify(cm.immutable) + "）。");
  console.error("  這份 ConfigMap 的名稱是【固定】的，代表它會被同一個名字反覆 apply 覆寫，");
  console.error("  而 immutable 的 ConfigMap 建立之後連 data 都不能改 —— kubectl apply 會");
  console.error("  直接以 field is immutable 失敗。那不是設定錯誤，是【發布當下】才會炸出");
  console.error("  來的失敗，而唯一的出路是先 delete 再 create：那個空窗期裡任何一個掛著");
  console.error("  它的 pod 只要重啟，就會卡在 ContainerCreating。");
  console.error("  固定名稱與 immutable 不能並存。見 CANARY-COMPLETE.md 2.2。");
  failed = true;
}

const name = cm.metadata.name;
if (typeof name !== "string" || !name) {
  console.error(file + ": 沒有 metadata.name");
  process.exit(1);
}
if (/[0-9]+\.[0-9]+\.[0-9]+/.test(name)) {
  console.error(file + ": metadata.name 又帶上版本號了（" + name + "）。");
  console.error("  版本號只能出現在一個地方：container 的 image tag。ConfigMap 名稱帶版本號");
  console.error("  代表每次發布都要人工同步三處（image、volumes[config].configMap.name、");
  console.error("  pod template 的 annotation），漏改一處就是【新版程式配到舊版設定】，");
  console.error("  而那件事不會報錯。而且版本化命名跟 cleanup 互咬：只留 3 份舊 ConfigMap，");
  console.error("  回滾深度超過 3 版時那一份已經被刪掉 → pod 卡在 ContainerCreating。");
  console.error("  正確的名稱是 pmc-epmmformquery-config-blue / -green。見第 2 章與 3.5。");
  failed = true;
}

const labels = cm.metadata.labels || {};
if ("config-version" in labels) {
  console.error(file + ": labels 裡又出現 config-version（" + JSON.stringify(labels["config-version"]) + "）。");
  console.error("  名稱都不帶版本號了，label 還帶著只會讓人以為版本化那一套還在。");
  console.error("  這裡要的維度是 track（kubectl get cm -l track=green）。見 3.5.1。");
  failed = true;
}
const track = labels.track;
// 合法的顏色不寫死：就是兩份 Deployment pod template 的 version label。
const colors = [];
for (const f of depFiles) {
  for (const d of y.loadAll(fs.readFileSync(f, "utf8")).filter(Boolean)) {
    const l = d.kind === "Deployment" && d.spec && d.spec.template && d.spec.template.metadata
      && d.spec.template.metadata.labels;
    if (l && l.version) colors.push(l.version);
  }
}
if (colors.length === 0) {
  console.error("從 TRACK_A_DEPLOYMENTS 讀不到任何 pod template version label，labels.track 無從對照。");
  process.exit(1);
}
if (!colors.includes(track)) {
  console.error(file + ": labels.track 必須是某一份 Deployment 的 version label（" + colors.join("／") + "），實際是 " + JSON.stringify(track));
  console.error("  這是「這份設定屬於哪一色」的唯一標記，而 Deployment 有沒有掛對，");
  console.error("  底下 8d 就是拿它來比對的。");
  failed = true;
} else if (!name.endsWith("-config-" + track)) {
  console.error(file + ": metadata.name 與 labels.track 對不上");
  console.error("  name  = " + name);
  console.error("  track = " + track + " → name 應該以 -config-" + track + " 結尾");
  console.error("  兩者不一致時，kubectl get cm -l track=... 撈到的東西會跟 Deployment");
  console.error("  實際掛的那一份不同 —— 而那正是查「改了設定卻沒生效」時會用的指令。");
  failed = true;
}
process.exit(failed ? 1 : 0);
'

for cm in "${TRACK_A_CONFIGMAPS[@]}"; do
  check "cm-split-shape $(cm_label "$cm")" node -e "$CONFIGMAP_SPLIT_SCRIPT" "$cm" "${TRACK_A_DEPLOYMENTS[@]}"
done

# --- 8c. 兩份的 data["application.yml"] 必須逐字相同 -------------------------
# 拆檔案本身不該引進任何設定差異：引進了的話，之後新版色行為跟正式色不一樣時
# 會同時有兩個嫌疑犯（拆檔案、改設定），而新版色的問題本來就比較難重現。
#
# 這條斷言【預期會有壽命】：兩色遲早要分歧（3.5.1 允許 csp-policy、
# downstream/third-party base-url、logging.level 不同）。那一天要做的是把它改成
# 「只有那幾個 key 可以不同」，不是整段刪掉 —— 刪掉之後兩份會開始無聲漂移，
# 下一輪角色對調時整段複製 data 會把不該帶過去的東西一起帶過去。
CONFIGMAP_IDENTICAL_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const files = process.argv.slice(1);
const read = f => {
  const cm = y.load(fs.readFileSync(f, "utf8"));
  const raw = cm && cm.data && cm.data["application.yml"];
  if (typeof raw !== "string") {
    console.error(f + ": 沒有 data[application.yml]，這不是一份預期中的 ConfigMap");
    process.exit(1);
  }
  return raw;
};
const [a, b] = files.map(read);
if (a === b) process.exit(0);

const la = a.split("\n"), lb = b.split("\n");
let i = 0;
while (i < la.length && i < lb.length && la[i] === lb[i]) i++;
console.error("兩份 ConfigMap 的 data[application.yml] 不一樣了：");
console.error("  " + files[0]);
console.error("  " + files[1]);
console.error("  第一個不同的地方在第 " + (i + 1) + " 行：");
console.error("    A: " + JSON.stringify(la[i] === undefined ? null : la[i]));
console.error("    B: " + JSON.stringify(lb[i] === undefined ? null : lb[i]));
console.error("  拆檔案本身不該引進設定差異。如果這是【刻意】要讓兩色分歧：");
console.error("    可以分歧的 key 只有 app.security.csp-policy、app.downstream.base-url、");
console.error("    app.third-party.base-url、logging.level.*（CANARY-COMPLETE.md 3.5.1），");
console.error("    而且要把這條斷言改成「只有那幾個 key 可以不同」，不要整段刪掉。");
process.exit(1);
'

check "cm-data-identical blue==green" \
  node -e "$CONFIGMAP_IDENTICAL_SCRIPT" "${TRACK_A_CONFIGMAPS[@]}"

# --- 8d. 每一份 Deployment 要掛【自己那一軌】的 ConfigMap --------------------
DEPLOYMENT_TRACK_CONFIGMAP_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [file, ...cmFiles] = process.argv.slice(1);

function collect(node, key, out) {
  if (Array.isArray(node)) { for (const v of node) collect(v, key, out); return out; }
  if (node && typeof node === "object") {
    for (const k of Object.keys(node)) {
      if (k === key) out.push(node[k]);
      collect(node[k], key, out);
    }
  }
  return out;
}

// ConfigMap 索引：metadata.name -> { file, track }。
// Deployment 認的是名字不是檔名，所以一定要先建這個索引才對得起來（同檢查 [7]）。
const byName = new Map();
for (const f of cmFiles) {
  const cm = y.load(fs.readFileSync(f, "utf8"));
  if (!cm || !cm.metadata || !cm.metadata.name) continue;
  byName.set(cm.metadata.name, { file: f, track: (cm.metadata.labels || {}).track });
}

const docs = y.loadAll(fs.readFileSync(file, "utf8")).filter(Boolean);
const dep = docs.find(d => d && d.kind === "Deployment");
if (!dep) {
  console.error(file + ": 找不到 Deployment");
  process.exit(1);
}

// 這份 Deployment 屬於哪一軌，是 pod template 的 version label 說了算 ——
// 那也是 DestinationRule 分 subset 的依據，所以它是全 repo 對「軌」最權威的來源。
const tmplLabels = (dep.spec && dep.spec.template && dep.spec.template.metadata &&
  dep.spec.template.metadata.labels) || {};
const track = tmplLabels.version;
if (typeof track !== "string" || !track) {
  console.error(file + ": pod template 沒有 version label（" + JSON.stringify(track) + "）");
  console.error("  那個 label 是 DestinationRule 分 subset 的依據，也是這裡推導「該掛哪一份");
  console.error("  ConfigMap」的來源。推導不出來就不能放行 —— 跳過等於這個檢查消失。");
  process.exit(1);
}

const volumes = [].concat(...collect(dep, "volumes", []));
const cfgVol = volumes.find(v => v && v.name === "config");
if (!cfgVol || !cfgVol.configMap || !cfgVol.configMap.name) {
  console.error(file + ": 找不到名為 config 的 volume（或它不是 configMap）");
  process.exit(1);
}
const cmName = cfgVol.configMap.name;
const entry = byName.get(cmName);
if (!entry) {
  console.error(file + ": 它掛的 ConfigMap 叫 " + cmName + "，但那個名字不在已知的");
  console.error("  track-a ConfigMap 清單裡（validate.sh 的 TRACK_A_CONFIGMAPS）。");
  console.error("  沒有對應檔案的名字，代表 apply 之後叢集裡不會有這個物件 →");
  console.error("  pod 卡在 ContainerCreating（FailedMount）。改名字時兩邊要一起改。");
  process.exit(1);
}
if (entry.track !== track) {
  console.error(file + ": 這是 " + track + " 那一軌的 Deployment，卻掛了 " + entry.track + " 的 ConfigMap");
  console.error("  掛的是 " + cmName + "（" + entry.file + "）");
  console.error("  應該掛 labels.track = " + track + " 的那一份。");
  console.error("  這個錯【不會有任何錯誤訊息】：pod 正常起來、探針正常綠燈，只是讀著另一軌");
  console.error("  的設定 —— 症狀是「改了這一色的 CSP / downstream base-url 卻沒有生效」，");
  console.error("  而拆成兩份 ConfigMap 的意義整個消失。見 CANARY-COMPLETE.md 2.1 / 3.5.1。");
  process.exit(1);
}
process.exit(0);
'

for dep in "${TRACK_A_DEPLOYMENTS[@]}"; do
  check "deployment-own-track-configmap $(basename "$dep")" \
    node -e "$DEPLOYMENT_TRACK_CONFIGMAP_SCRIPT" "$dep" "${TRACK_A_CONFIGMAPS[@]}"
done

# =============================================================================
# 檢查 9：config-hash 必須等於自己那一軌 ConfigMap 內容的雜湊
# =============================================================================
# 為什麼要有這一項：
#   US-008 之前，ConfigMap 的名字帶版本號，改設定 = 改名字 = 改到 pod template，
#   kubectl apply 自然會滾動更新。名字固定之後那條因果鏈斷了：
#
#       改 ConfigMap 內容 → apply → pod template 一個欄位都沒變
#         → 沒有任何 pod 重啟 → Spring 只在啟動時讀一次設定檔
#         → 新設定 apply 了卻【沒有生效】
#
#   而且這件事沒有錯誤訊息：kubectl get / describe 都正常，ConfigMap 裡確實是
#   新內容，只有行為跟你以為的不一樣。config-hash（data["application.yml"] 的
#   sha256 前 8 碼）就是把那條鏈接回來的東西 —— 內容變 → hash 變 → template 變
#   → 滾動更新（CANARY-COMPLETE.md 2.2 表格第 3 條、3.6）。
#
#   但 config-hash 自己的失效方式一樣是安靜的：改了 ConfigMap 卻忘了跑
#   scripts/sync-config-hash.sh，hash 就停在舊值 —— 不會報錯，只是不重啟，
#   症狀跟上面那一段一模一樣。這一段檢查是那個安靜失效【唯一】的攔截點：
#   它自己重算一次雜湊，跟 manifest 裡寫的值比對，忘了跑同步腳本就 FAIL。
#
# 為什麼是推導而不是釘一個常數：
#   期望值不是寫死的字串，而是從「這份 Deployment 掛的那一份 ConfigMap」的內容
#   即時算出來的（走 volumes[config].configMap.name → metadata.name 索引，
#   同檢查 [7] / [8d]）。所以改 ConfigMap 內容、改掛載的名字、改 hash 值，
#   三者任何一個被單獨改動都會 FAIL。查不到名字時【必須 FAIL】不能 skip。
echo "== [9] config-hash 對得上 ConfigMap 內容 =="

CONFIG_HASH_SCRIPT='
const fs = require("fs"), y = require("js-yaml"), crypto = require("crypto");
const [file, ...cmFiles] = process.argv.slice(1);

function collect(node, key, out) {
  if (Array.isArray(node)) { for (const v of node) collect(v, key, out); return out; }
  if (node && typeof node === "object") {
    for (const k of Object.keys(node)) {
      if (k === key) out.push(node[k]);
      collect(node[k], key, out);
    }
  }
  return out;
}

// ConfigMap 索引：metadata.name -> { file, hash }。
// 雜湊的對象是【解析後】的 data[application.yml] 字串，不是原始檔的位元組 ——
// 叢集那一端（6.3 節的 kubectl ... | sha256sum | cut -c1-8）算的也是這個，
// 所以兩邊的值可以直接對照。對原始檔算的話，改一個註解就會讓 hash 變，
// 而那不是設定變更、不該觸發全部 pod 滾動重啟。
const byName = new Map();
for (const f of cmFiles) {
  const cm = y.load(fs.readFileSync(f, "utf8"));
  if (!cm || !cm.metadata || !cm.metadata.name || !cm.data) continue;
  const app = cm.data["application.yml"];
  if (typeof app !== "string") continue;
  byName.set(cm.metadata.name, {
    file: f,
    hash: crypto.createHash("sha256").update(app, "utf8").digest("hex").slice(0, 8),
  });
}

const docs = y.loadAll(fs.readFileSync(file, "utf8")).filter(Boolean);
const dep = docs.find(d => d && d.kind === "Deployment");
if (!dep) {
  console.error(file + ": 找不到 Deployment");
  process.exit(1);
}

let failed = false;

const tmplMeta = (dep.spec && dep.spec.template && dep.spec.template.metadata) || {};
const ann = tmplMeta.annotations || {};
const topAnn = (dep.metadata && dep.metadata.annotations) || {};

// 反方向的斷言：舊機制不得復活。
if ("config-version" in ann || "config-version" in topAnn) {
  console.error(file + ": 又出現 config-version annotation 了。");
  console.error("  ConfigMap 的名稱在 US-008 之後是固定的（不帶版本號），所以這個值");
  console.error("  不會再跟著設定變動 —— 它是一個永遠不動的常數，等於沒有這個機制。");
  console.error("  留著它最大的害處是讓人以為「版本化那一套還在、改設定會自動重啟」，");
  console.error("  於是改完設定就直接 apply，然後花很久去查為什麼設定沒有生效。");
  console.error("  要的是 config-hash（見 CANARY-COMPLETE.md 2.2 / 3.6）。");
  failed = true;
}

const got = ann["config-hash"];
if (typeof got !== "string") {
  console.error(file + ": spec.template.metadata.annotations 底下沒有 config-hash");
  console.error("  實際的 annotations: " + JSON.stringify(Object.keys(ann)));
  if ("config-hash" in topAnn) {
    console.error("  它跑到 Deployment 自己的 metadata.annotations 去了 —— 那個位置");
    console.error("  【不是】pod template 的一部分，改了不會觸發任何滾動更新。");
  }
  console.error("  沒有這一行，改 ConfigMap 內容就不會有任何 pod 重啟，而 Spring");
  console.error("  只在啟動時讀一次設定檔 → 設定 apply 了卻沒有生效，且不會報錯。");
  process.exit(1);
}
if (!/^[0-9a-f]{8}$/.test(got)) {
  console.error(file + ": config-hash 的格式不對（" + JSON.stringify(got) + "）");
  console.error("  它必須是 sha256 前 8 碼的小寫十六進位，由 scripts/sync-config-hash.sh");
  console.error("  回寫。手打的值不會跟 ConfigMap 的內容對上 —— 而對不上就代表下一次");
  console.error("  改設定時 hash 可能【剛好不變】，於是不重啟。");
  process.exit(1);
}

// Deployment 認的是 ConfigMap 的名字不是檔名，所以要走索引查（同檢查 [7] / [8d]）。
const volumes = [].concat(...collect(dep, "volumes", []));
const cfgVol = volumes.find(v => v && v.name === "config");
if (!cfgVol || !cfgVol.configMap || !cfgVol.configMap.name) {
  console.error(file + ": 找不到名為 config 的 volume（或它不是 configMap）");
  process.exit(1);
}
const cmName = cfgVol.configMap.name;
const entry = byName.get(cmName);
if (!entry) {
  console.error(file + ": 它掛的 ConfigMap 叫 " + cmName + "，但那個名字不在已知的");
  console.error("  track-a ConfigMap 清單裡（validate.sh 的 TRACK_A_CONFIGMAPS）。");
  console.error("  config-hash 的期望值是從那份 ConfigMap 的內容算出來的，對不到檔案");
  console.error("  就無從檢查 —— 而「查不到就跳過」等於改個名字就能讓這個檢查消失。");
  process.exit(1);
}

if (got !== entry.hash) {
  console.error(file + ": config-hash 跟它掛的 ConfigMap 內容對不上");
  console.error("  manifest 寫的: " + got);
  console.error("  重算出來的  : " + entry.hash + "（來源 " + entry.file + "）");
  console.error("  最常見的原因：改了 ConfigMap 的內容，但忘了跑");
  console.error("      bash scripts/sync-config-hash.sh");
  console.error("  這件事在叢集上【不會報錯】，只是 pod template 沒變 → 沒有任何 pod");
  console.error("  重啟 → Spring 只在啟動時讀一次設定檔 → 新設定沒有生效，而 kubectl");
  console.error("  get / describe 全都正常。跑完同步腳本後，ConfigMap 與 Deployment 的");
  console.error("  改動要放進【同一個 commit】—— 那是 git revert 能一次回滾兩者的前提");
  console.error("  （CANARY-COMPLETE.md 2.2 表格第 1 條、8.4）。");
  failed = true;
}

process.exit(failed ? 1 : 0);
'

for dep in "${TRACK_A_DEPLOYMENTS[@]}"; do
  check "config-hash $(basename "$dep")" \
    node -e "$CONFIG_HASH_SCRIPT" "$dep" "${TRACK_A_CONFIGMAPS[@]}"
done

# --- 9b. 同步腳本必須存在且冪等 ----------------------------------------------
# 冪等的意思是「連跑兩次，第二次不會產生任何改動」。為什麼這件事值得檢查：
# 這支腳本是用【文字取代】改 manifest 的（不能用 y.dump 整份寫回去，那會把整個
# repo 的中文註解洗掉）。文字取代寫壞的典型症狀就是每跑一次就多改一點 ——
# 例如把行尾的 \r 吃掉、或每次都重新排版 —— 於是「跑一次同步腳本」變成一個
# 會製造雜訊 diff 的動作，而雜訊 diff 會讓人在 code review 時看不見真正的改動。
#
# 做法：先把兩份 Deployment 備份起來，跑一次腳本，比對位元組，然後【無論結果】
# 都從備份還原。這樣：
#   - 檔案裡的 hash 是對的（檢查 9a 已經確認）時，腳本什麼都不會改，比對通過；
#   - 檔案裡的 hash 過期時，腳本會把它改對 → 比對失敗 → 這裡也 FAIL，
#     跟 9a 指向同一個原因（忘了跑同步腳本），兩邊的訊息互相印證。
#   - 還原是無條件的：品質閘門不應該順手改你的工作目錄，即使改對了也一樣。
#
# 刻意不用 `git diff --quiet` 判定：那個指令比對的是 HEAD，所以只要工作目錄裡
# 有任何未 commit 的改動（而「改完 manifest 跑一次 validate.sh」正是這個 repo
# 的標準工作流程）它就會失敗 —— 一個在正常開發途中永遠是紅的檢查，下場是被
# 刪掉或被無視。備份比對問的是「跑這支腳本有沒有改到東西」，那才是冪等的定義，
# 而且不管工作目錄乾不乾淨都成立。
sync_config_hash_idempotent() {
  local tmp rc=0 f out
  tmp="$(mktemp -d)" || { echo "無法建立暫存目錄"; return 1; }

  for f in "${TRACK_A_DEPLOYMENTS[@]}"; do
    cp "$f" "$tmp/$(basename "$f").before" || rc=1
  done
  if [ "$rc" -ne 0 ]; then
    echo "備份 Deployment 失敗，這一項無法判定"
    rm -rf "$tmp"
    return 1
  fi

  if ! out="$(bash scripts/sync-config-hash.sh 2>&1)"; then
    echo "scripts/sync-config-hash.sh 執行失敗："
    printf '%s\n' "$out"
    rc=1
  fi

  for f in "${TRACK_A_DEPLOYMENTS[@]}"; do
    if ! cmp -s "$f" "$tmp/$(basename "$f").before"; then
      echo "$f: 跑一次 scripts/sync-config-hash.sh 之後檔案內容變了。"
      echo "  這代表 manifest 裡的 config-hash 是過期的（改了 ConfigMap 卻沒跑同步"
      echo "  腳本），或者腳本自己不冪等。前者請跑 bash scripts/sync-config-hash.sh"
      echo "  並把改動跟 ConfigMap 放進同一個 commit；後者請修腳本。"
      echo "  差異："
      diff "$tmp/$(basename "$f").before" "$f" | sed 's/^/    /'
      rc=1
    fi
    # 還原是無條件的：閘門不改你的工作目錄。
    cp "$tmp/$(basename "$f").before" "$f"
  done

  rm -rf "$tmp"
  return "$rc"
}

check "sync-script-exists" test -f scripts/sync-config-hash.sh
check "sync-config-hash-idempotent" sync_config_hash_idempotent

# =============================================================================
# 檢查 10：guide 裡每一個 ```yaml 區塊都要能被解析
# =============================================================================
# 這個檢查在防什麼：
#   k8s-ecosystem-guide.md 是教材，讀者會把裡面的 YAML 整段複製出去用。ralph/
#   guide-verification 這個 run 會逐 Part 改寫它，每一輪都可能動到 yaml 區塊 ——
#   少一格縮排、多一個重複的 key、`- ` 對錯層級，markdown 渲染出來看起來完全正常，
#   要等讀者 kubectl apply 才會發現。這一項讓「把 guide 的 YAML 改壞」在 commit
#   之前就 FAIL。
#
#   用的是跟檢查 [1] 同一套本地 js-yaml（require("js-yaml")）的 loadAll，所以
#   多文件（--- 分隔）的區塊照樣能過。只看語法、不看語意：能解析不代表欄位寫對，
#   欄位對不對是 code-review 對照帳本在把關。
#
# 刻意寫錯、或從大檔案截出而縮排不能獨立成立的片段：
#   在 fence 的【前一行】加
#       <!-- validate:skip-yaml 原因 -->
#   就略過那一個區塊。原因是必填的 —— 空的原因 FAIL。理由跟這個 repo 其他地方
#   一樣：一個沒寫原因的豁免，下一個人看不出它還該不該存在，最後就是越積越多、
#   檢查名存實亡。標記跟 fence 之間不能有空行；標記後面接的不是 yaml fence 也 FAIL
#   （那通常是區塊被搬走了、標記留在原地，或者被貼到 bash 區塊前面）。
#
#   同一個區塊並列兩種寫法（A／B、錯／對）造成 duplicated key 的，不要用 skip ——
#   拆成兩個區塊，讓兩邊都被驗證。skip 的區塊等於沒有閘門。
#
# 為什麼整份 guide 只算一項 check、而不是每個區塊一行 PASS：
#   guide 有一百多個 yaml 區塊，一個一行會把其他檢查的輸出淹掉。失敗時每個壞掉
#   的區塊各印一行（區塊起始行號＋錯誤原因＋錯誤在檔案裡的行號），不會漏報。
#   另外「一個區塊都沒找到」也算 FAIL —— 那代表 fence 的比對規則跟文件對不上了，
#   這時候這一項會變成永遠綠燈，比沒有這一項更糟。
GUIDE="k8s-ecosystem-guide.md"

# [10] 與 [11] 共用的 code fence 判定，接在兩段 node 腳本前面一起執行。
# 兩邊必須用同一組規則：各寫一份的話，同一行在 [10] 眼中是「區塊裡」、在 [11]
# 眼中是「區塊外」，兩項檢查就會對同一份文件給出互相矛盾的判斷。
# OPEN 允許語言後面接 info string（```yaml title=x）—— 只認 ```yaml 整行的話，
# 那種 fence 不會被當成 fence，它的結尾 ``` 反而被當成開頭，之後整份文件的
# 「區塊裡／外」全部顛倒，壞掉的 YAML 就靜靜地沒被檢查到。
# fence 也可能長在 blockquote 裡（`> ```yaml`，guide 的 Argo Rollouts「前置條件」
# 就是一個讀者會照抄的 VirtualService 片段）。只認行首 fence 的話，那種區塊對 [10]
# 來說根本不存在 —— 把它的縮排改壞照樣 PASS。所以這裡先剝掉 `>` 前綴（記下層數），
# 再對剩下的部分套 OPEN / CLOSE；區塊內容也要剝掉同樣層數的 `>`。
# 內容行少了 `>`（blockquote 在 ``` 之前就結束了）時 fenceBody 回傳 null：
# 渲染出來那個區塊已經斷了，[10] 把它當成壞區塊報出來，[11] 把它當成區塊結束。
#
# fence 的長相照 CommonMark：三個以上的反引號或波浪號；結尾必須是同一種字元、長度
# 不短於開頭（```` 開的區塊，裡面的 ``` 只是內容 —— 這正是有人用四個反引號的原因）。
# 反引號 fence 的 info string 不能含反引號，所以散文裡的行內程式碼 ```` ```yaml ````
# 不是 fence。之前只認 ``` 並把 ~~~／```` 一律 FAIL，結果是行內程式碼被誤報、
# ```` 收尾的區塊吞掉下一個 fence，報錯的位置與原因都不對；照規格認得它們就沒有這兩個問題。
#
# 「哪些行屬於哪個區塊」只在 fenceBlocks 走一次，[10] 與 [11] 都用它的結果 ——
# 各自寫一份 walk 的話，fence 沒關、blockquote 斷掉這類邊界情況兩邊遲早會分歧。
GUIDE_FENCE_JS='
const OPEN = /^(\s*)(`{3,}|~{3,})(.*)$/;
const CLOSE = /^(\s*)(`{3,}|~{3,})\s*$/;
// 最多剝 max 層 `>`（預設全剝）。
function splitQuote(l, max = Infinity) {
  let depth = 0, m;
  while (depth < max && (m = l.match(/^ {0,3}> ?/))) { depth++; l = l.slice(m[0].length); }
  return { depth, rest: l };
}
// 回傳 { depth, indent, ch, len, fence, lang } 或 null。
function fenceOpen(l) {
  const q = splitQuote(l);
  const m = q.rest.match(OPEN);
  if (!m) return null;
  const info = m[3].trim();
  if (m[2][0] === "`" && info.includes("`")) return null; // 行內程式碼，不是 fence
  return { depth: q.depth, indent: m[1], ch: m[2][0], len: m[2].length, fence: m[2], lang: info.split(/\s+/)[0] };
}
function fenceClose(l, open) {
  const q = splitQuote(l);
  const m = q.rest.match(CLOSE);
  // 結尾 fence 的縮排最多比開頭深 3 格（CommonMark 量的是容器內容欄；這裡用開頭 fence 的縮排近似它，
  // 開頭不在內容欄時會多放寬幾格，但真正的結尾那時會比開頭淺 → fenceBody 判 broken，是大聲 FAIL）。
  // 不擋的話，區塊內容裡縮排更深的 ```（例如 ConfigMap `|` 字串裡夾著一段 markdown）
  // 會被當成結尾：區塊提早結束，真正的結尾 ``` 變成一個沒有語言的新區塊，把後面的
  // ```yaml 區塊整個吞成內容 —— 那個區塊就永遠不被解析（無聲 PASS，實測過）。
  // 縮排算「欄」不算字元：tab 展開到下一個 4 的倍數（CommonMark）。用 .length 的話一個
  // tab 只算 1，內容裡 tab 縮排的 ``` 一樣會被當結尾 —— 同一個無聲 PASS 換條路進來（實測過）。
  return q.depth === open.depth && !!m && indentCols(m[1]) <= indentCols(open.indent) + 3 &&
    m[2][0] === open.ch && m[2].length >= open.len;
}
function indentCols(s) {
  let c = 0;
  for (const ch of s) c = ch === "\t" ? c + 4 - (c % 4) : c + 1;
  return c;
}
// 區塊內容行剝掉 blockquote 前綴與 fence 的縮排；區塊所在的容器已經結束時回傳 null：
//   - blockquote 結束了（這一行的 `>` 比 fence 少）；
//   - 非空白行的縮排比 fence 本身淺（fence 長在清單項目底下，這一行已經離開那個項目）。
// 第二條是為了擋一個無聲 PASS：縮排 4 格以上的 ``` 在 CommonMark 裡是縮排程式碼、
// 不是 fence，但 OPEN 允許任意縮排（清單底下的 fence 需要）。若沒有這條，那一行會被
// 當成開頭，接著吞掉後面一個頂格的 ```yaml 真區塊當內容 —— 那個區塊就永遠不被解析。
// 有了這條，頂格的 ```yaml 會讓前一個區塊在這裡斷掉並被報出來（大聲 FAIL）。
function fenceBody(l, open) {
  const q = splitQuote(l);
  if (q.depth < open.depth) return null;
  const rest = splitQuote(l, open.depth).rest;
  if (rest.trim() !== "" && indentCols(rest.match(/^\s*/)[0]) < indentCols(open.indent)) return null;
  return rest.startsWith(open.indent) ? rest.slice(open.indent.length) : rest;
}
// 整份文件走一次，回傳每個區塊：start 是開頭 fence 的行；內容是 start+1 .. end-1。
//   status "closed"   —— end 是結尾 fence 那一行。
//   status "broken"   —— end 是讓區塊所在容器提早結束的那一行（少了 `>`，或縮排比 fence
//                        淺；見 fenceBody）。那一行不屬於區塊，照一般行處理。
//   status "unclosed" —— 沒有結尾，end === lines.length（照 CommonMark 一路吃到檔尾）。
function fenceBlocks(lines) {
  const blocks = [];
  for (let i = 0; i < lines.length; i++) {
    const open = fenceOpen(lines[i]);
    if (!open) continue;
    let j = i + 1;
    while (j < lines.length && !fenceClose(lines[j], open) && fenceBody(lines[j], open) !== null) j++;
    const status = j >= lines.length ? "unclosed" : fenceClose(lines[j], open) ? "closed" : "broken";
    blocks.push({ start: i, end: j, open, status });
    i = status === "broken" ? j - 1 : j;
  }
  return blocks;
}
// 屬於某個區塊的行（fence 行與內容行）。標題、skip 標記、參考來源連結都只看這以外的行。
function fencedLines(blocks) {
  const s = new Set();
  for (const b of blocks) {
    const last = b.status === "closed" ? b.end : b.end - 1;
    for (let k = b.start; k <= last; k++) s.add(k);
  }
  return s;
}
'

echo
echo "== [10] guide 的 yaml 區塊都能解析（刻意寫錯的要有 skip-yaml 標記與原因）=="

GUIDE_YAML_SCRIPT='
const fs = require("fs");
const y = require("js-yaml");
const file = process.argv[1];
const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);

const MARKER = /^\s*<!--\s*validate:skip-yaml(?![\w-])(.*?)-->\s*$/;
const isYamlLang = s => /^(yaml|yml)$/i.test(s);

const errors = [];
let parsed = 0;
let skipped = 0;
let yamlBlocks = 0; // 找到的 yaml 區塊數（不論解析成敗），只用來判斷「比對規則是否對不上文件」

const blocks = fenceBlocks(lines);
const fenced = fencedLines(blocks);

for (const b of blocks) {
  const i = b.start, open = b.open;
  if (isYamlLang(open.lang)) yamlBlocks++;
  if (b.status === "unclosed") {
    errors.push("第 " + (i + 1) + " 行的 " + open.fence + open.lang + " 區塊沒有結尾的 " + open.fence + " —— 後面整份文件都會被當成程式碼");
    continue;
  }
  if (b.status === "broken") {
    errors.push("第 " + (i + 1) + " 行的 " + open.fence + open.lang + " 區塊在第 " + (b.end + 1) + " 行就斷了：那一行少了 \">\" 前綴，或縮排比 fence 淺 ——");
    errors.push("    區塊所在的 blockquote／清單項目在結尾的 " + open.fence + " 之前就結束了，渲染出來的區塊是斷的；");
    errors.push("    或者那個 fence 縮排 4 格以上，在 markdown 裡根本不是 fence（是縮排程式碼），後面的區塊被它吞掉了。");
    continue;
  }
  if (!isYamlLang(open.lang)) continue;
  // 前一行若屬於另一個區塊（例如斷掉的 blockquote 區塊的最後一行），那不是標記 —— 跟下面掃標記時的判定一致。
  const marker = i > 0 && !fenced.has(i - 1) ? splitQuote(lines[i - 1]).rest.match(MARKER) : null;
  if (marker) {
    // 原因是空的那種在下面掃標記時報，這裡只負責略過。
    skipped++;
    continue;
  }
  // fence 本身有縮排（例如在清單項目底下）或在 blockquote 裡時，內容也帶著同樣的
  // 縮排／`>` 前綴，先剝掉（fenceBody，見 GUIDE_FENCE_JS）。
  const body = lines.slice(i + 1, b.end).map(l => fenceBody(l, open)).join("\n");
  try {
    y.loadAll(body);
    parsed++;
  } catch (e) {
    const at = e.mark ? "（錯誤在檔案第 " + (i + 2 + e.mark.line) + " 行）" : "";
    errors.push("第 " + (i + 1) + " 行的 " + open.fence + open.lang + " 區塊解析失敗：" + (e.reason || e.message) + at);
  }
}

for (let i = 0; i < lines.length; i++) {
  const line = lines[i];
  if (fenced.has(i) || !line.includes("validate:skip-yaml")) continue;
  // blockquote 裡的區塊，標記也寫在 blockquote 裡（> <!-- ... -->），先剝掉 > 再比對。
  const m = splitQuote(line).rest.match(MARKER);
  if (!m) {
    errors.push("第 " + (i + 1) + " 行：skip-yaml 標記格式不對，要寫成一整行 <!-- validate:skip-yaml 原因 -->");
    continue;
  }
  if (m[1].trim() === "") {
    errors.push("第 " + (i + 1) + " 行：skip-yaml 標記沒有寫原因。略過一個區塊的檢查必須說明為什麼它不能被解析，");
    errors.push("    否則下一個人無從判斷這個豁免還該不該存在。");
  }
  const next = lines[i + 1];
  const nextOpen = next === undefined ? null : fenceOpen(next);
  if (!nextOpen || !isYamlLang(nextOpen.lang)) {
    errors.push("第 " + (i + 1) + " 行：skip-yaml 標記的下一行不是 yaml / yml fence。");
    errors.push("    標記只作用在緊接著的那一個區塊（中間不能有空行）；區塊被搬走了就把標記一起刪掉。");
  }
}

if (yamlBlocks === 0) {
  errors.push(file + "：一個 yaml 區塊都沒找到。這代表 fence 的比對規則跟文件對不上了，");
  errors.push("    這一項在這種狀態下會永遠綠燈 —— 先修比對規則。");
}

if (errors.length) {
  for (const e of errors) console.error(e);
  console.error("（共 " + parsed + " 個區塊解析成功、" + skipped + " 個有 skip-yaml 標記而略過）");
  process.exit(1);
}
'

check "guide-yaml $GUIDE" node -e "$GUIDE_FENCE_JS$GUIDE_YAML_SCRIPT" "$GUIDE"

# =============================================================================
# 檢查 11：修完的 Part 必須留著「參考來源」，且至少一個是官方網域
# =============================================================================
# 這個檢查在防什麼：
#   guide 的每一個 Part 修完時（ralph/guide-verification），結尾會加一個
#   `### 參考來源` 小節，列出這個 Part 的說法是對照哪些官方文件查證過的。那一段
#   是「這個 Part 被查證過」唯一留在文件裡的證據 —— 被刪掉、或被換成部落格連結，
#   文件看起來還是一樣完整，沒有任何症狀。這一項把已經修完的 Part 登記起來，
#   之後任何一輪改 guide 時誤刪了來源段落，就會在 commit 之前 FAIL。
#
# VERIFIED_PARTS 怎麼用：
#   - 某個 Part 的最後一個故事完成、加上 `### 參考來源` 之後，把 "Part N" 加進
#     下面的陣列（同一個 commit）。還沒修完的 Part 不要加 —— 它還沒有來源段落，
#     加了只會 FAIL。
#   - 判定範圍：guide 裡 `## Part N` 那個標題，到下一個 `## ` 標題（或更高層的 `# `）為止；
#     `### 參考來源` 小節到下一個 `###` 或更高層的標題為止。code fence 裡的
#     `## ...`（bash 註解）不算標題。"Part 1" 不會對到 "Part 10"。
#   - 「官方網域」的白名單寫在下面的 OFFICIAL_DOMAINS / GITHUB_ORGS。網域比對是
#     「完全相同或是它的子網域」，所以 evil-kubernetes.io 不會過。github.com 與
#     raw.githubusercontent.com 只認 kubernetes / istio / argoproj / envoyproxy
#     四個組織 —— 任何人都能在 github.com 上開 repo，網域本身不代表官方。
#   - 白名單只要求「至少一個」：參考來源裡同時列二手資料（部落格、issue 討論）是允許的，
#     但不能整段都是二手資料。
VERIFIED_PARTS=("Part 0" "Part 1" "Part 2" "Part 3" "Part 4" "Part 5" "Part 6" "Part 7" "Part 8" "Part 9" "Part 10" "Part 11" "Part 12" "Part 13" "Part 14" "Part 15" "Part 16")

echo
echo "== [11] 已修完的 Part 有參考來源（VERIFIED_PARTS）=="

GUIDE_SOURCES_SCRIPT='
const fs = require("fs");
const [file, part] = process.argv.slice(1);
const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);

const OFFICIAL_DOMAINS = [
  "kubernetes.io", "istio.io", "envoyproxy.io",
  "argo-rollouts.readthedocs.io", "argoproj.github.io",
  "keda.sh", "docs.flagger.app", "prometheus.io", "helm.sh",
  "keycloak.org", "metallb.io", "learn.microsoft.com", "rfc-editor.org",
];
const GITHUB_HOSTS = ["github.com", "raw.githubusercontent.com"];
const GITHUB_ORGS = ["kubernetes", "istio", "argoproj", "envoyproxy"];

if (!/^Part \d+$/.test(part)) {
  console.error("VERIFIED_PARTS 的項目要寫成 \"Part N\"，收到的是 " + JSON.stringify(part));
  process.exit(1);
}

// 只收 code fence 外面的標題：bash 區塊裡的 "## ..." 是註解，不是章節。
// fenceBlocks / fencedLines 來自 GUIDE_FENCE_JS，跟檢查 [10] 同一份 walk。
const heads = [];
const fenced = fencedLines(fenceBlocks(lines)); // [11] 收連結時也要跳過這些行
lines.forEach((l, i) => {
  if (fenced.has(i)) return;
  const h = l.match(/^(#{1,6})\s+(.*?)\s*$/);
  if (h) heads.push({ i, level: h[1].length, text: h[2] });
});

const partRe = new RegExp("^" + part + "(?!\\d)");
const starts = heads.filter(h => h.level === 2 && partRe.test(h.text));
if (starts.length !== 1) {
  console.error(file + "：找到 " + starts.length + " 個 \"## " + part + "\" 標題（應該剛好一個）");
  starts.forEach(h => console.error("    第 " + (h.i + 1) + " 行：" + h.text));
  process.exit(1);
}
const start = starts[0];
const endHead = heads.find(h => h.i > start.i && h.level <= 2);
const end = endHead ? endHead.i : lines.length;

const srcHeads = heads.filter(h => h.i > start.i && h.i < end && h.level === 3 && h.text === "參考來源");
if (srcHeads.length === 0) {
  console.error(part + "（第 " + (start.i + 1) + "–" + end + " 行）裡沒有 \"### 參考來源\" 小節。");
  console.error("    這個 Part 已登記在 VERIFIED_PARTS，代表它查證修正過；來源段落是那次查證留在");
  console.error("    文件裡的唯一證據，不可以刪。若是標題被改了名，請改回 \"### 參考來源\"。");
  process.exit(1);
}

const urls = [];
for (const s of srcHeads) {
  const next = heads.find(h => h.i > s.i && h.level <= 3);
  const stop = Math.min(next ? next.i : lines.length, end);
  // 只收讀者看得到的連結：code fence 裡的、和 <!-- --> 註解裡的都不算 —— 否則把官方連結
  // 註解掉、或只留在範例指令裡，這一項照樣 PASS（跟「grep 被註解行騙過」是同一種假 PASS）。
  const visible = [];
  for (let k = s.i + 1; k < stop; k++) if (!fenced.has(k)) visible.push(lines[k]);
  const text = visible.join("\n").replace(/<!--[\s\S]*?-->/g, "");
  for (const l of text.split("\n")) {
    // 排除全形標點：中文段落裡裸寫的 https://kubernetes.io。會把「。」吃進 hostname，
    // 官方連結反而被判成不在白名單。
    // 結尾的 ASCII 句讀（英文句子裡的 https://kubernetes.io. ）同理剝掉：URL 本身不會以這些字元結尾。
    for (const m of l.matchAll(/https?:\/\/[^\s<>()\[\]"`，。、；：！？（）「」『』【】]+/g)) urls.push(m[0].replace(/[.,;:!?]+$/, ""));
  }
}

function official(raw) {
  let u;
  try { u = new URL(raw); } catch (e) { return false; }
  const host = u.hostname.toLowerCase();
  if (OFFICIAL_DOMAINS.some(d => host === d || host.endsWith("." + d))) return true;
  if (GITHUB_HOSTS.includes(host)) {
    const org = (u.pathname.split("/")[1] || "").toLowerCase();
    return GITHUB_ORGS.includes(org);
  }
  return false;
}

if (!urls.some(official)) {
  console.error(part + " 的 \"### 參考來源\"（第 " + (srcHeads[0].i + 1) + " 行）裡沒有任何官方網域的連結。");
  console.error("    找到的連結：" + (urls.length ? "" : "（沒有）"));
  urls.forEach(u => console.error("      " + u));
  console.error("    官方網域白名單：" + OFFICIAL_DOMAINS.join("、"));
  console.error("    以及 github.com／raw.githubusercontent.com 底下的 " + GITHUB_ORGS.join("／") + " 組織。");
  process.exit(1);
}
'

if [ "${#VERIFIED_PARTS[@]}" -eq 0 ]; then
  echo "（VERIFIED_PARTS 目前是空的：還沒有任何 Part 修完，這一項沒有東西可檢查）"
fi
# ${arr[@]+"${arr[@]}"}：空陣列在 set -u 下也不會報 unbound variable（bash 4.4 以前會），
# 而且 "Part 0" 這種含空白的項目仍然是一個字。
for part in ${VERIFIED_PARTS[@]+"${VERIFIED_PARTS[@]}"}; do
  check "guide-sources $part" node -e "$GUIDE_FENCE_JS$GUIDE_SOURCES_SCRIPT" "$GUIDE" "$part"
done

# =============================================================================
# 檢查 12：track-a VirtualService 的位置與四項【修正】（US-104、US-113，CANARY-COMPLETE.md 第 2 章、3.4）
# =============================================================================
# 為什麼要有這一項：
#   VS 的每一個錯誤都不會讓 kubectl apply 失敗、也不會讓任何探針變紅 ——
#   它們只在正式流量上才現形，而且症狀都不會指回這份檔案：
#
#     1. retryOn 含 5xx（或 gateway-error／retriable-4xx）。Istio 的 HTTPRetry
#        沒有依 HTTP method 過濾的欄位，失敗的 POST 表單會被重送最多 attempts 次 → 重複送單。
#        後端看到的是「使用者送了三次」，沒有人會懷疑到路由設定。
#        也要求整組等於 3.4 的目標（reset,connect-failure,refused-stream）：只擋黑名單的話，
#        "503" 之類的值會靜靜通過。
#     2. 比對 canary=always cookie 的規則復活（aspect no-canary-cookie，US-112）。
#        app 層的 pilot 名單機制已停用（CANARY-COMPLETE.md 3.8），進新版的入口是
#        VS 的 ?track=。舊瀏覽器裡還可能留著那顆 cookie（Max-Age 8h，書籤小工具
#        也能手動設），規則一加回來就多出第二個、不受發布階段控制的入口。
#     3. 顏色指錯（aspect colors）。正式色＝default 規則的 subset：primary 要只有
#        正式色一個 destination、每個 destination 的 subset 都要是某份 Deployment 的
#        顏色（否則 503）、x-app-track 的值要等於該規則的 subset —— 錯了的話驗收的
#        唯一訊號會說謊。
#     4. gateways 加回 mesh。使用者 2026-11-28 確認公司叢集的 VS 不綁 mesh；
#        內部呼叫改由 US-108 的 AuthorizationPolicy 擋在門外（403；跟 gateway 同用
#        SA default 的 ea-pmc pod 除外，見 06 檔頭）。只把 mesh 加回來、不改 AP，
#        mesh 路由服務的大多是會被 403 的呼叫者。
#     （另外：catch-all 的 default 規則要有 timeout，且等於 primary 的 timeout ——
#      Istio 的 HTTP 請求 timeout 預設關閉，漏掉就是那一條規則永不逾時。
#      primary 要有 retries 區塊：整塊刪掉會退回 Istio 的預設重試設定。）
#     5. uri.prefix 跟 ConfigMap 的 app.context-prefix 漂移（aspect uri-prefix，US-113）。
#        default 以外的規則都要帶它；對不上時正式流量只剩 default 接得到（沒有 retry、
#        沒有 x-app-track）。
#     6. 位置與份數（virtualservice layer，US-113）：見下方 VS_LAYER_SCRIPT 的說明。
#
# 階段 2／2.9 沒有 primary（US-115）：它的位置由 split 取代，上面講 primary 的斷言改看 split
#   （split 兩個 destination 各自的 x-app-track 要等於自己的 subset）。
# 規則用 name 找（primary 或 split ／ default），找不到就 FAIL：
#   改名也是一種讓檢查靜靜消失的方式。
echo "== [12] VirtualService：在 release/、uri.prefix 對上 ConfigMap、retry 不含 5xx、不比對 canary=always、primary／split 的顏色、不綁 mesh =="

TRACK_A_VS="canary-manual/track-a/release/30-virtualservice.yaml"

VS_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [vsFile, aspect, ...depFiles] = process.argv.slice(1);

const vs = y.loadAll(fs.readFileSync(vsFile, "utf8")).filter(Boolean)
  .find(d => d.kind === "VirtualService");
if (!vs || !vs.spec || !Array.isArray(vs.spec.http)) {
  console.error(vsFile + ": 找不到 kind: VirtualService 或它沒有 spec.http");
  process.exit(1);
}
const http = vs.spec.http;
function rule(name) {
  const r = http.find(h => h && h.name === name);
  if (!r) {
    console.error(vsFile + ": 找不到 name: " + name + " 的 http 規則。");
    console.error("  這項檢查靠規則名稱定位；改名時要一起改 validate.sh 的檢查 [12]。");
    process.exit(1);
  }
  return r;
}
// 接「其餘所有人」的那條規則：休息與階段 1 是 primary，階段 2／2.9 是 split（3.4）
function mainRule() {
  return rule(!http.some(h => h && h.name === "primary") && http.some(h => h && h.name === "split") ? "split" : "primary");
}

if (aspect === "uri-prefix") {
  // 期望值推自 ConfigMap 的 app.context-prefix（這個 aspect 的其餘參數是 ConfigMap 檔）。
  const cmFiles = depFiles;
  if (cmFiles.length === 0) {
    console.error("沒有收到任何 ConfigMap，uri.prefix 無從對照。");
    process.exit(1);
  }
  const wants = [];
  for (const f of cmFiles) {
    const cm = y.load(fs.readFileSync(f, "utf8"));
    const app = y.load((cm && cm.data && cm.data["application.yml"]) || "") || {};
    const p = app.app && app.app["context-prefix"];
    if (typeof p !== "string" || !p.startsWith("/")) {
      console.error(f + ": 讀不到 app.context-prefix，uri.prefix 無從對照。");
      process.exit(1);
    }
    wants.push([f, p]);
  }
  mainRule();
  let failed = false;
  http.forEach((h, i) => {
    if (h && h.name === "default") return;   // catch-all，沒有 match（default-timeout 檢查）
    const where = vsFile + ": 規則 " + ((h && h.name) || "http[" + i + "]");
    const match = (h && h.match) || [];
    if (match.length === 0) {
      console.error(where + " 沒有 match —— 只有最後的 default 可以是 catch-all。");
      failed = true;
    }
    match.forEach((m, j) => {
      const got = m && m.uri && m.uri.prefix;
      for (const [f, p] of wants) {
        if (got !== p) {
          console.error(where + " 的 match[" + j + "] 的 uri.prefix 要等於 " + f + " 的 app.context-prefix (" + p + ")");
          console.error("  實際 uri: " + JSON.stringify(m && m.uri));
          failed = true;
        }
      }
    });
  });
  process.exit(failed ? 1 : 0);
}

if (aspect === "retry") {
  // 先擋「已知會重送 POST 的值」給出最具體的訊息；再要求整組等於 3.4 的目標集合 ——
  // 只擋黑名單的話，retriable-status-codes 或直接寫 "503" 之類的值會靜靜通過。
  const FORBIDDEN = ["5xx", "gateway-error", "retriable-4xx"];
  const WANT = ["reset", "connect-failure", "refused-stream"];
  let failed = false;
  if (!mainRule().retries) {
    console.error(vsFile + ": " + mainRule().name + " 規則沒有 retries —— 會退回 Istio 的預設重試設定，不是 3.4 的目標。");
    failed = true;
  }
  http.forEach((h, i) => {
    if (!h || !h.retries) return;   // 沒有 retries 區塊（default 規則）：不在這項的範圍
    const where = vsFile + ": http[" + i + "] (" + (h.name || "無名") + ")";
    if (typeof h.retries.retryOn !== "string") {
      console.error(where + " 有 retries 但沒有 retryOn —— 會退回 Istio 的預設重試條件，");
      console.error("  不是 3.4 的目標 " + WANT.join(",") + "。");
      failed = true;
      return;
    }
    const list = h.retries.retryOn.split(",").map(s => s.trim()).filter(Boolean);
    const bad = list.filter(s => FORBIDDEN.includes(s));
    if (bad.length) {
      console.error(where + " 的 retryOn 含 " + bad.join(", "));
      console.error("  實際: " + h.retries.retryOn);
      console.error("  Istio 的 HTTPRetry 沒有依 HTTP method 過濾的欄位：這會讓失敗的 POST 被重送 → 重複送單。");
      console.error("  只留連線層級的 " + WANT.join(",") + "。見 CANARY-COMPLETE.md 3.4。");
      failed = true;
      return;
    }
    const same = list.length === WANT.length && WANT.every(w => list.includes(w));
    if (!same) {
      console.error(where + " 的 retryOn 不等於 3.4 的目標");
      console.error("  期望: " + WANT.join(",") + "（順序不拘）");
      console.error("  實際: " + h.retries.retryOn);
      console.error("  要改重試條件（例如 reset 換成 reset-before-request）先改 CANARY-COMPLETE.md 3.4。");
      failed = true;
    }
  });
  process.exit(failed ? 1 : 0);
}

if (aspect === "no-canary-cookie") {
  // 不靠規則名稱：改名、或把條件塞進別條規則一樣要擋。regex 除了找字串，也真的拿
  // 舊 cookie 去跑一次（Istio 的 regex 是全字串比對），擋「canary=(always)」這類寫法。
  const SAMPLES = ["canary=always", "a=1; canary=always; b=2"];
  const OTHER = "a=1; b=2";
  let failed = false;
  http.forEach((h, i) => {
    ((h && h.match) || []).forEach((m, j) => {
      let bad = JSON.stringify(m).includes("canary=always");
      for (const [k, v] of Object.entries((m && m.headers) || {})) {
        if (k.toLowerCase() !== "cookie" || !v) continue;
        if (typeof v.exact === "string" && v.exact.includes("canary=")) bad = true;
        if (typeof v.prefix === "string" && v.prefix.includes("canary=")) bad = true;
        if (typeof v.regex === "string") {
          let re;
          try { re = new RegExp("^(?:" + v.regex + ")$"); } catch (e) {
            console.error(vsFile + ": http[" + i + "].match[" + j + "] 的 cookie regex 無法解析，判斷不了它比不比對 canary=always: " + v.regex);
            failed = true;
            continue;
          }
          // 連不含 canary 的 cookie 都比對到的 regex 不是在認這顆 cookie
          if (SAMPLES.some(s => re.test(s)) && !re.test(OTHER)) bad = true;
        }
      }
      if (bad) {
        console.error(vsFile + ": 規則 " + (h.name || "http[" + i + "]") + " 的 match[" + j + "] 比對 canary=always cookie。");
        console.error("  進新版的入口是 VS 的 ?track=，app 層的 pilot 名單機制已停用（CANARY-COMPLETE.md 3.8）。");
        failed = true;
      }
    });
  });
  process.exit(failed ? 1 : 0);
}

if (aspect === "colors") {
  // 正式色不寫死：default（catch-all）規則指到哪一色，哪一色就是正式色。
  const subsetsOf = n => (rule(n).route || []).map(r => r && r.destination && r.destination.subset);
  const def = subsetsOf("default");
  if (def.length !== 1 || !def[0]) {
    console.error(vsFile + ": default 規則要剛好一個帶 subset 的 destination（正式色由它決定），實際: " + JSON.stringify(def));
    process.exit(1);
  }
  const official = def[0];
  let failed = false;
  const main = mainRule();
  const got = subsetsOf(main.name);
  if (main.name === "primary" && (got.length !== 1 || got[0] !== official)) {
    console.error(vsFile + ": primary 規則的 destination subset 應該只有正式色 " + official + "（推自 default 規則）");
    console.error("  實際: " + JSON.stringify(got));
    console.error("  規則層級的 headers.response.set 套用到整條 route：多放一個 destination，它回來的東西");
    console.error("  也會被貼上同一個 x-app-track，驗證訊號就開始說謊。見 3.4。");
    failed = true;
  }
  if (main.name === "split" && (got.length !== 2 || got[0] === got[1] || !got.includes(official))) {
    console.error(vsFile + ": split 規則要剛好兩個不同顏色的 destination、其中一個是正式色 " + official + "，實際: " + JSON.stringify(got));
    failed = true;
  }
  // 合法的顏色＝Deployment 的 pod template version label（這個 aspect 的其餘參數是 Deployment 檔）。
  // [13b] 再保證 DR 的 subset 集合等於它，所以這裡過了就代表 VS 指到的 subset 存在。
  const colors = [];
  for (const f of depFiles) {
    for (const d of y.loadAll(fs.readFileSync(f, "utf8")).filter(Boolean)) {
      const l = d.kind === "Deployment" && d.spec && d.spec.template && d.spec.template.metadata
        && d.spec.template.metadata.labels;
      if (l && l.version) colors.push(l.version);
    }
  }
  if (colors.length === 0) {
    console.error("讀不到任何 Deployment 的 version label，VS 的 subset 無從對照。");
    process.exit(1);
  }
  for (const h of http) {
    for (const r of (h && h.route) || []) {
      const to = r && r.destination && r.destination.subset;
      if (!colors.includes(to)) {
        console.error(vsFile + ": 規則 " + (h.name || "無名") + " 指到 subset " + JSON.stringify(to) + "，不是任何一色（" + colors.join("／") + "）");
        console.error("  沒有 pod 的 subset：比對到這條規則的請求全部 503。");
        failed = true;
      }
    }
  }
  // x-app-track 是驗收唯一看得到的證據，值要等於那條規則（或那個 destination）真正送去的 subset
  const track = o => o && o.headers && o.headers.response && o.headers.response.set && o.headers.response.set["x-app-track"];
  const subsetOf = r => r && r.destination && r.destination.subset;
  for (const h of http) {
    const v = track(h);
    const to = (h.route || []).map(subsetOf);
    if (v !== undefined && (to.length !== 1 || to[0] !== v)) {
      console.error(vsFile + ": 規則 " + h.name + " 的 x-app-track = " + JSON.stringify(v) + "，但它送去的是 " + JSON.stringify(to));
      failed = true;
    }
    for (const r of h.route || []) {
      const rv = track(r);
      if (rv !== undefined && rv !== subsetOf(r)) {
        console.error(vsFile + ": 規則 " + h.name + " 的 destination " + subsetOf(r) + " 的 x-app-track = " + JSON.stringify(rv) + "，跟它的 subset 對不上");
        failed = true;
      }
    }
  }
  const carriers = main.name === "split" ? main.route || [] : [main];
  if (!carriers.every(track)) {
    console.error(vsFile + ": 規則 " + main.name + " 沒有 response header x-app-track（split 要每個 destination 各一個）—— 看不出請求落在哪一色。");
    failed = true;
  }
  process.exit(failed ? 1 : 0);
}

if (aspect === "default-timeout") {
  const def = rule("default");
  const main = mainRule();
  if (def.match !== undefined) {
    console.error(vsFile + ": default 規則有 match —— 它應該是沒有 match 的 catch-all。");
    process.exit(1);
  }
  if (http[http.length - 1] !== def) {
    console.error(vsFile + ": default（catch-all）不是最後一條規則；它後面的規則永遠不會被執行。");
    process.exit(1);
  }
  if (typeof main.timeout !== "string") {
    console.error(vsFile + ": " + main.name + " 規則沒有 timeout，default 的 timeout 無從對照。");
    process.exit(1);
  }
  if (def.timeout !== main.timeout) {
    console.error(vsFile + ": default 規則的 timeout 應該等於 " + main.name + " 的 (" + main.timeout + ")");
    console.error("  實際: " + def.timeout);
    console.error("  Istio 的 HTTP 請求 timeout 預設關閉：漏掉就是 catch-all 永不逾時。");
    process.exit(1);
  }
  process.exit(0);
}

if (aspect === "no-mesh") {
  const gws = (vs.spec.gateways || []).map(String);
  if (gws.includes("mesh")) {
    console.error(vsFile + ": spec.gateways 含 mesh");
    console.error("  使用者 2026-11-28 確認公司叢集的 VS 不綁 mesh（CANARY-COMPLETE.md 3.4）。");
    console.error("  內部呼叫改由 US-108 的 AuthorizationPolicy（只允許 ingress gateway 的");
    console.error("  principal）擋在門外。要加回 mesh，【先】改那份 AuthorizationPolicy ——");
    console.error("  否則 mesh 內呼叫（跟 gateway 同 SA 的除外）會被 403，加回來的 mesh 路由等於沒用。");
    process.exit(1);
  }
  if (gws.length === 0) {
    console.error(vsFile + ": spec.gateways 是空的 —— Istio 會把它當成只綁 mesh，");
    console.error("  gateway 進來的流量就完全不套用這份 VS。");
    process.exit(1);
  }
  // hosts 的內部 FQDN 跟 mesh 是同一個決定的兩半（US-104 一起刪掉的），
  // 復活路徑通常是「從舊版整段複製 spec 開頭」，所以也要擋。
  // 不寫死 FQDN：從 route 的 destination.host 推出「內部名字」，再看 hosts 有沒有它。
  const destHosts = new Set();
  for (const h of vs.spec.http) for (const r of (h && h.route) || [])
    if (r && r.destination && r.destination.host) destHosts.add(r.destination.host);
  if (destHosts.size === 0) {
    console.error(vsFile + ": 讀不到任何 route 的 destination.host，無從檢查 hosts。");
    process.exit(1);
  }
  const back = (vs.spec.hosts || []).filter(h => destHosts.has(h));
  if (back.length) {
    console.error(vsFile + ": spec.hosts 含內部 FQDN " + back.join(", "));
    console.error("  它跟 gateways 的 mesh 是一起刪掉的（CANARY-COMPLETE.md 3.4）：");
    console.error("  不綁 mesh 時列它沒有作用，留著只會讓人以為內部呼叫有被分軌。");
    console.error("  要加回來，先照上面 mesh 的說明改 US-108 的 AuthorizationPolicy。");
    process.exit(1);
  }
  process.exit(0);
}

console.error("VS_SCRIPT: 不認得的 aspect " + aspect);
process.exit(2);
'

for aspect in retry no-canary-cookie default-timeout no-mesh; do
  check "virtualservice $aspect" \
    node -e "$VS_SCRIPT" "$TRACK_A_VS" "$aspect"
done
check "virtualservice colors" \
  node -e "$VS_SCRIPT" "$TRACK_A_VS" colors "${TRACK_A_DEPLOYMENTS[@]}"
check "virtualservice uri-prefix" \
  node -e "$VS_SCRIPT" "$TRACK_A_VS" uri-prefix "${TRACK_A_CONFIGMAPS[@]}"

# 分層（US-113，CANARY-COMPLETE.md 第 2 章）：
#   整個 track-a 只能有一份 VS、就在 TRACK_A_VS：[12] 的其他斷言只讀那個檔案的第一份，
#   另一個檔案（release/31-*.yaml、黏在 Deployment 檔尾）或同檔第二份的 VS 一樣會被
#   apply，蓋掉受檢查的規則而閘門全綠。
#   base/ 裡的 VS 會讓 apply -f base/ 與 apply -f release/ 搶同一個 app-routing —— 誰後跑
#   誰贏，一次 base/ 發布就能無聲地把路由蓋回舊規則。VS 也要跟 ConfigMap／Deployment
#   同一個目錄且檔名排在它們後面：apply -f <dir>/ 依檔名順序送出，先有 workload 才導流量。
VS_LAYER_SCRIPT='
const fs = require("fs"), path = require("path"), y = require("js-yaml");
const [trackDir, vsFile, ...workloads] = process.argv.slice(1);
const baseDir = trackDir + "/base";
let failed = false;
function list(root) {
const files = [];
(function walk(dir) {
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = dir + "/" + e.name;
    if (e.isDirectory()) walk(p);
    else if (/\.(ya?ml|json)$/i.test(e.name)) files.push(p);
  }
})(root);
return files;
}
const files = list(baseDir);
if (files.length === 0) {
  console.error(baseDir + ": 讀不到任何 manifest，無從檢查。");
  process.exit(1);
}
// kind: List 要展開，否則包一層就看不到
const countVs = d => !d ? 0 : d.kind === "VirtualService" ? 1
  : Array.isArray(d.items) ? d.items.reduce((n, i) => n + countVs(i), 0) : 0;
const vsIn = f => y.loadAll(fs.readFileSync(f, "utf8")).reduce((n, d) => n + countVs(d), 0);
const found = [];
for (const f of list(trackDir)) for (let n = vsIn(f); n > 0; n--) found.push(f);
if (found.length !== 1 || path.resolve(found[0]) !== path.resolve(vsFile)) {
  console.error(trackDir + ": 整個 track 要剛好一份 VirtualService、而且在 " + vsFile + "，實際: " + JSON.stringify(found));
  console.error("  多出來的那份一樣會被 apply，而 [12] 的其他斷言讀不到它。");
  failed = true;
}
for (const f of files) {
  if (vsIn(f) > 0) {
    console.error(f + ": base/ 底下不得有 kind: VirtualService。");
    console.error("  VS 每次發布都會改，屬於 release/（跟 Deployment 同一個 commit、git revert 一次回滾）；");
    console.error("  base/ 留一份的話，apply -f base/ 會把路由蓋回那份舊規則（CANARY-COMPLETE.md 第 2 章）。");
    failed = true;
  }
}
if (workloads.length === 0) {
  console.error("沒有收到任何 ConfigMap／Deployment，VS 的套用順序無從對照。");
  failed = true;
}
for (const w of workloads) {
  if (path.dirname(w) !== path.dirname(vsFile) || !(path.basename(vsFile) > path.basename(w))) {
    console.error(vsFile + ": 要跟 " + w + " 同一個目錄、而且檔名排在它後面（先有 pod 才導流量）。");
    failed = true;
  }
}
process.exit(failed ? 1 : 0);
'
check "virtualservice layer" \
  node -e "$VS_LAYER_SCRIPT" canary-manual/track-a "$TRACK_A_VS" "${TRACK_A_CONFIGMAPS[@]}" "${TRACK_A_DEPLOYMENTS[@]}"

# =============================================================================
# [13] DestinationRule 的親和 cookie：名字不撞 app、TTL 不短於 session（US-105）
#
# 這個檢查在防什麼（CANARY-COMPLETE.md 3.3）：
#   consistentHash.httpCookie 設了 ttl 時，請求裡沒有那顆 cookie 就由 Envoy
#   自己產生一顆。兩種回歸都不會有任何錯誤訊息：
#     1. 名字改回 JSESSIONID（或跟 app 的 server.servlet.session.cookie.name 同名）
#        → Envoy 與 Spring 寫同一個 cookie，誰蓋誰不可預測，症狀是「偶爾掉登入」。
#        JSESSIONID 也要擋：ConfigMap 漏掉 cookie.name 時 Spring 就退回它。
#        另外要求名字等於 epmm-affinity（跟後端 repo 的 istio-stickiness.md 對齊），
#        否則打錯字或換成別的名字只擋黑名單會靜靜通過。
#        subset 自己寫了 loadBalancer 卻沒有 httpCookie 也 FAIL（它取代 spec 層級那份）。
#        session.timeout <= 0（Servlet：永不逾時）也 FAIL —— 任何 ttl 都比它短。
#     2. ttl 比 session timeout 短 → 親和 cookie 先過期、請求被重新雜湊到沒有這個
#        in-memory session 的 pod，session 還沒到期使用者就被靜默登出。
#
# 兩個都是綁定欄位，所以不釘常數：期望值從 TRACK_A_CONFIGMAPS 每一份讀出
#   server.servlet.session.cookie.name 與 server.servlet.session.timeout 來比。
#   讀不到就 FAIL，不 skip（跳過等於刪掉一個 key 就能讓這項檢查消失）。
#   改了 ConfigMap 的 timeout（例如 9h）卻沒回頭改 DR，這裡會 FAIL。
#
# Duration 解析刻意只認得少數幾種寫法，認不得就 FAIL、不要猜：
#   ConfigMap（Spring Duration）：純數字＝秒（Spring Boot 3.4.5 的
#     org.springframework.boot.web.servlet.server.Session 在 timeout 欄位上標了
#     @DurationUnit(ChronoUnit.SECONDS)）、或 <整數><s|m|h|d>。ms/ISO-8601（PT8H）之類的寫法 Spring 也吃，但這裡沒有
#     用到；真的要用時先擴充 toSeconds，不要讓它被當成 0 或被略過。
#   DR（protobuf Duration）：<整數><s|m|h>。
#
# 除了 spec.trafficPolicy，也檢查每個 subset 自己的 trafficPolicy —— 有人替某一色
#   單獨加 httpCookie 時，從舊版複製回 JSESSIONID 是最可能的復活路徑。
#   spec.trafficPolicy 那一份必須存在：拿掉它等於沒有親和，同一色的兩個 pod
#   之間每個請求都可能換 pod。
echo "== [13] DestinationRule：affinity cookie 不撞 session cookie、ttl ≥ session timeout =="

TRACK_A_DR="canary-manual/track-a/base/02-destinationrule.yaml"

# Spring Duration → 秒。[13] 與 [17] 共用同一份解析，兩邊對「8h 是幾秒」不會分歧。
SPRING_DURATION_JS='
function toSeconds(v, units) {
  if (typeof v === "number" && units.plain && Number.isInteger(v)) return v;
  if (typeof v !== "string") return null;
  const m = /^(\d+)([a-z]*)$/.exec(v.trim());
  if (!m) return null;
  if (m[2] === "") return units.plain ? Number(m[1]) : null;
  const mul = units.table[m[2]];
  return mul ? Number(m[1]) * mul : null;
}
const SPRING = { plain: true,  table: { s: 1, m: 60, h: 3600, d: 86400 } };
'

DR_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [drFile, aspect, ...cmFiles] = process.argv.slice(1);

const dr = y.loadAll(fs.readFileSync(drFile, "utf8")).filter(Boolean)
  .find(d => d.kind === "DestinationRule");
if (!dr || !dr.spec) {
  console.error(drFile + ": 找不到 kind: DestinationRule 或它沒有 spec");
  process.exit(1);
}
function cookieOf(tp) {
  return tp && tp.loadBalancer && tp.loadBalancer.consistentHash
    && tp.loadBalancer.consistentHash.httpCookie;
}
const cookies = [];
const top = cookieOf(dr.spec.trafficPolicy);
if (!top) {
  console.error(drFile + ": spec.trafficPolicy.loadBalancer.consistentHash.httpCookie 不存在");
  console.error("  沒有親和 cookie，同一色的兩個 pod 之間每個請求都可能換 pod，");
  console.error("  in-memory session 會跟著掉。見 CANARY-COMPLETE.md 3.3。");
  process.exit(1);
}
cookies.push(["spec.trafficPolicy", top]);
for (const [i, s] of (dr.spec.subsets || []).entries()) {
  const where = "subsets[" + ((s && s.name) || i) + "].trafficPolicy";
  const tp = s && s.trafficPolicy;
  const c = cookieOf(tp);
  if (c) { cookies.push([where, c]); continue; }
  // subset 自己寫了 loadBalancer 卻沒有 httpCookie（例如 simple: ROUND_ROBIN）：
  // subset 的 loadBalancer 取代 spec 層級那一份，這一軌就靜靜失去親和。
  if (tp && tp.loadBalancer) {
    console.error(drFile + ": " + where + " 有 loadBalancer 但沒有 consistentHash.httpCookie");
    console.error("  subset 的 loadBalancer 會取代 spec.trafficPolicy 的那一份 —— 這一軌失去親和，");
    console.error("  in-memory session 會在 pod 之間掉。要嘛整段拿掉，要嘛照 spec 層級寫 httpCookie。");
    process.exit(1);
  }
}

// 每一份 track-a ConfigMap 的 server.servlet.session
if (cmFiles.length === 0) {
  console.error("沒有收到任何 ConfigMap（TRACK_A_CONFIGMAPS 是空的？），無從對照。");
  process.exit(1);
}
const sessions = cmFiles.map(f => {
  const cm = y.load(fs.readFileSync(f, "utf8"));
  const raw = cm && cm.data && cm.data["application.yml"];
  const app = typeof raw === "string" ? y.load(raw) : null;
  const s = app && app.server && app.server.servlet && app.server.servlet.session;
  return [f, s || {}];
});

const PROTO  = { plain: false, table: { s: 1, m: 60, h: 3600 } };

let failed = false;

if (aspect === "cookie-name") {
  for (const [f, s] of sessions) {
    const name = s.cookie && s.cookie.name;
    if (typeof name !== "string" || name === "") {
      console.error(f + ": 讀不到 server.servlet.session.cookie.name，親和 cookie 的名字無從對照。");
      console.error("  （漏掉時 Spring 退回 JSESSIONID；檢查 [3] 也會抓到這一項，先修那邊。）");
      failed = true;
    }
  }
  if (failed) process.exit(1);
  const forbidden = [["JSESSIONID", "Spring 預設的 session cookie 名稱"]]
    .concat(sessions.map(([f, s]) => [s.cookie.name, f + " 的 server.servlet.session.cookie.name"]));
  // 除了擋撞名，也要求等於目標名字：epmm-affinity 同時是後端 repo 的
  // docs/istio-stickiness.md 寫的名字（3.3「兩邊對齊即可」），打錯字或換成
  // SESSION 之類 app 將來可能用的名字，只擋黑名單會靜靜通過。
  const WANT = "epmm-affinity";
  for (const [where, c] of cookies) {
    if (typeof c.name !== "string" || c.name === "") {
      console.error(drFile + ": " + where + " 的 httpCookie 沒有 name。");
      failed = true;
      continue;
    }
    if (c.name !== WANT) {
      console.error(drFile + ": " + where + " 的 httpCookie.name = " + c.name + "，應該是 " + WANT);
      console.error("  這個名字跟後端 repo 的 docs/istio-stickiness.md 對齊；要換名字先改 CANARY-COMPLETE.md 3.3。");
      failed = true;
    }
    for (const [bad, why] of forbidden) {
      // cookie 名稱比對不分大小寫：寧可多擋，也不要靠大小寫差異「剛好不撞」
      if (c.name.toLowerCase() === bad.toLowerCase()) {
        console.error(drFile + ": " + where + " 的 httpCookie.name = " + c.name);
        console.error("  跟 " + why + "（" + bad + "）撞名。");
        console.error("  Envoy 在請求沒有這顆 cookie 時會自己發一顆：同名就是兩個系統寫同一個 cookie，");
        console.error("  症狀是「偶爾掉登入」。用 app 不會用的名字（epmm-affinity）。見 3.3。");
        failed = true;
      }
    }
  }
  process.exit(failed ? 1 : 0);
}

if (aspect === "ttl") {
  const timeouts = [];
  for (const [f, s] of sessions) {
    if (s.timeout === undefined || s.timeout === null) {
      console.error(f + ": 讀不到 server.servlet.session.timeout，親和 cookie 的 ttl 無從對照。");
      console.error("  （漏掉時 Spring 退回 30 分鐘；檢查 [3] 也會抓到這一項。）");
      failed = true;
      continue;
    }
    const sec = toSeconds(s.timeout, SPRING);
    if (sec === null) {
      console.error(f + ": server.servlet.session.timeout = " + JSON.stringify(s.timeout) + " 解析不了");
      console.error("  這項檢查只認純數字（秒）或 <整數><s|m|h|d>；要用別的寫法先擴充 validate.sh [13] 的 toSeconds。");
      failed = true;
      continue;
    }
    if (sec <= 0) {
      // Jakarta Servlet HttpSession.setMaxInactiveInterval：「An interval value of zero
      // or less indicates that the session should never timeout.」—— 任何 ttl 都比它短。
      console.error(f + ": server.servlet.session.timeout = " + JSON.stringify(s.timeout) + " → session 永不逾時");
      console.error("  任何有限的親和 cookie ttl 都比它短：cookie 一過期就可能被換 pod。");
      failed = true;
      continue;
    }
    timeouts.push([f, s.timeout, sec]);
  }
  if (failed) process.exit(1);
  for (const [where, c] of cookies) {
    if (c.ttl === undefined || c.ttl === null) {
      console.error(drFile + ": " + where + " 的 httpCookie 沒有 ttl。");
      console.error("  沒有 ttl 時 Envoy 不會自己產生 cookie —— app 不發 epmm-affinity，就等於沒有親和。");
      failed = true;
      continue;
    }
    const ttl = toSeconds(c.ttl, PROTO);
    if (ttl === null) {
      console.error(drFile + ": " + where + " 的 httpCookie.ttl = " + JSON.stringify(c.ttl) + " 解析不了");
      console.error("  這項檢查只認 <整數><s|m|h>（例如 28800s）。");
      failed = true;
      continue;
    }
    for (const [f, raw, sec] of timeouts) {
      if (ttl < sec) {
        console.error(drFile + ": " + where + " 的 httpCookie.ttl = " + c.ttl + "（" + ttl + " 秒）");
        console.error("  短於 " + f + " 的 server.servlet.session.timeout = " + raw + "（" + sec + " 秒）");
        console.error("  親和 cookie 先過期 → 請求被重新雜湊到沒有這個 in-memory session 的 pod →");
        console.error("  session 還沒到期，使用者就被靜默登出。ttl 要 ≥ session timeout（3.3）。");
        failed = true;
      }
    }
  }
  process.exit(failed ? 1 : 0);
}

console.error("DR_SCRIPT: 不認得的 aspect " + aspect);
process.exit(2);
'

for aspect in cookie-name ttl; do
  check "destinationrule affinity $aspect" \
    node -e "$SPRING_DURATION_JS$DR_SCRIPT" "$TRACK_A_DR" "$aspect" "${TRACK_A_CONFIGMAPS[@]}"
done

# =============================================================================
# 檢查 14：兩色各一份 PodDisruptionBudget，而且 drain 得動（US-106／US-111，CANARY-COMPLETE.md 3.9）
# =============================================================================
# 這個檢查在防什麼：PDB 的幾種壞法在平時完全沒有症狀，要等到 node drain 那一天才會發現。
#   (a) 某一色沒有 PDB，或 selector 選不到它（pod template labels 改了、selector 沒跟著改）
#       → 靜靜失效；那一色是（或下一輪變成）正式色時，drain 可以一次拿光它。
#   (b) selector 同時選到兩色（拿掉 version、或寫成空的 {}）→ 兩份 PDB 重疊，
#       eviction API 拒絕驅逐，drain 卡住。拿掉 app 則會選到別的應用的 pod。
#   (c) maxUnavailable 是 0 → drain 不完；大到 >= 該色 replicas → 允許一次拿光那一色。
# 期望值全部用推的：顏色、selector、namespace、replicas、PDB 名稱都讀自 TRACK_A_DEPLOYMENTS。
# 刻意不看 VS：兩色對稱的用意就是切換正式色時不用改 PDB。讀不到就 FAIL，不 skip。
echo "== [14] PodDisruptionBudget：每色恰好一份、只選該色、0 < maxUnavailable < replicas =="

TRACK_A_PDB="canary-manual/track-a/base/04-poddisruptionbudget.yaml"

PDB_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
// 參數：<aspect> <TRACK_A_DEPLOYMENTS...> :: <要檢查的 PDB 所在 yaml...>
const [aspect, ...rest] = process.argv.slice(1);
const sep = rest.indexOf("::");
if (sep < 0) { console.error("PDB_SCRIPT: 參數裡缺 :: 分隔"); process.exit(2); }
const depFiles = rest.slice(0, sep), files = rest.slice(sep + 1);

let failed = false;
function fail(...lines) { for (const l of lines) console.error(l); failed = true; }
const load = f => y.loadAll(fs.readFileSync(f, "utf8")).filter(Boolean);

const deps = [];
for (const f of depFiles) {
  for (const d of load(f)) {
    if (d.kind !== "Deployment") continue;
    const labels = d.spec && d.spec.template && d.spec.template.metadata && d.spec.template.metadata.labels;
    if (!labels || !labels.app || !labels.version) {
      console.error(f + ": pod template 要有 app 與 version label，推不出 PDB 該選什麼");
      process.exit(1);
    }
    deps.push({ f, d, labels });
  }
}
if (deps.length !== 2 || deps[0].labels.version === deps[1].labels.version) {
  console.error("TRACK_A_DEPLOYMENTS 要剛好兩份、version label 不同的 Deployment。");
  process.exit(1);
}
const selects = (ml, labels) => Object.entries(ml).every(([k, v]) => labels[k] === v);

const pdbs = [];
for (const f of files) for (const d of load(f)) if (d.kind === "PodDisruptionBudget") pdbs.push({ f, d });

// 每一份 PDB 要剛好對到一個顏色
const matched = [];
for (const { f, d } of pdbs) {
  const name = f + ": PodDisruptionBudget " + (d.metadata && d.metadata.name);
  const sel = d.spec && d.spec.selector;
  const ml = sel && !sel.matchExpressions && sel.matchLabels;
  if (!ml || Object.keys(ml).length === 0) {
    fail(name + " 的 selector 要用非空的 matchLabels（這項檢查不解讀 matchExpressions）。",
      "  官方：\"An empty selector ({}) matches every pod in the namespace.\"");
    continue;
  }
  const hit = deps.filter(x => selects(ml, x.labels));
  if (hit.length !== 1) {
    fail(name + " 的 selector " + JSON.stringify(ml) + " 選到 " + hit.length + " 個顏色，應該恰好 1 個。",
      "  0 個 = 靜靜失效；2 個 = 跟另一份重疊，eviction API 拒絕驅逐、drain 卡住（3.9）。");
    continue;
  }
  matched.push({ name, d, ml, dep: hit[0] });
}

for (const dep of deps) {
  const mine = matched.filter(m => m.dep === dep);
  if (mine.length !== 1) {
    fail(dep.labels.version + "（" + dep.f + "）要恰好一份 PDB，實際 " + mine.length + " 份（3.9）。");
  }
}

for (const { name, d, ml, dep } of matched) {
  if (aspect === "selector") {
    if (d.apiVersion !== "policy/v1") fail(name + " 的 apiVersion = " + d.apiVersion + "，應該是 policy/v1（3.9）");
    const ns = d.metadata && d.metadata.namespace, depNs = dep.d.metadata && dep.d.metadata.namespace;
    if (!ns || ns !== depNs) {
      fail(name + " 的 namespace = " + JSON.stringify(ns) + "，跟 " + dep.f + " 的 " + JSON.stringify(depNs)
        + " 不同 —— 不同 namespace 就等於沒有 PDB。");
    }
    const want = dep.d.metadata.name + "-pdb";
    if (d.metadata.name !== want) fail(name + " 的名稱應該是 " + want + "（3.9；4.4 的指令也用這個名字）");
    const keys = Object.keys(ml).sort().join(",");
    if (keys !== "app,version") {
      fail(name + " 的 selector key 是 " + keys + "，應該剛好是 app ＋ version（3.9）。",
        "  少了 app 會選到同 namespace 別的應用裡同一個 version 值的 pod。");
    }
  } else if (aspect === "max-unavailable") {
    const max = d.spec.maxUnavailable;
    if (d.spec.minAvailable !== undefined) fail(name + " 寫了 minAvailable —— 3.9 用 maxUnavailable，兩者只能擇一。");
    if (!Number.isInteger(max) || max < 1) {
      fail(name + " 的 maxUnavailable = " + JSON.stringify(max) + "，應該是 >= 1 的整數（0 = drain 不完）。");
      continue;
    }
    const replicas = dep.d.spec.replicas;
    if (!Number.isInteger(replicas) || max >= replicas) {
      fail(name + " 的 maxUnavailable = " + max + "，沒有小於 " + dep.f + " 的 replicas = " + JSON.stringify(replicas),
        "  等於允許一次驅逐掉整個顏色（3.9）。");
    }
  } else {
    console.error("PDB_SCRIPT: 不認得的 aspect " + aspect);
    process.exit(2);
  }
}
process.exit(failed ? 1 : 0);
'

# 動態列出 track-a 底下全部 yaml：之後有人在別處另加一份 PDB 也會被檢查到。
mapfile -t TRACK_A_ALL_YAML < <(find canary-manual/track-a -type f -name '*.yaml' | sort)
check "pdb file exists" test -f "$TRACK_A_PDB"
for aspect in selector max-unavailable; do
  check "pdb $aspect" \
    node -e "$PDB_SCRIPT" "$aspect" "${TRACK_A_DEPLOYMENTS[@]}" :: "${TRACK_A_ALL_YAML[@]}"
done

# =============================================================================
# 檢查 15：canary.sh 的 promote / rollback / undo 已停用（US-107，CANARY-COMPLETE.md 8.2／8.3）
# =============================================================================
# 這個檢查在防什麼：
#   canary-manual/scripts/canary.sh 原本的 promote / rollback 以 `kubectl scale ... --replicas=0`
#   收尾（8.2：還握著 canary cookie 的人吃 503 UH 卡到 cookie 過期），undo 則是
#   `kubectl rollout undo`（8.3 列為絕對不要做：還原 pod template 卻不還原固定名稱的
#   ConfigMap，沒有錯誤訊息）。US-107 把三個指令改成「印原因 → exit 1」。
#   會讓它們復活的路徑是「從 git 歷史或別的腳本把舊實作貼回來」—— 貼回來不會有任何
#   症狀，直到有人照著跑、製造一次 outage。
#
# 為什麼不 grep：
#   這支腳本的橫幅與停用說明本身就寫著 `rollout undo`、`replicas=0`、`kubectl` 這些字，
#   grep 會被自己的說明文字打到、變成永遠 FAIL。shell 沒有 parser 可用，所以這裡先用一個
#   認得引號的小掃描器剝掉註解（`#` 只有在引號外、且位於字首時才是註解；`${x#y}`、`$#`
#   不是），再對剩下的可執行內容下斷言。
#
# 三種斷言：
#   no-rollout-undo   剝掉註解後，整支腳本任何地方都不得出現 `rollout undo`
#                     （含 `rollout \` 換行接 `undo`）。所以停用訊息刻意不寫這兩個字連在一起。
#   disabled-cmds     cmd_promote / cmd_rollback / cmd_undo 三個函式必須存在，而且它們的本體
#                     ——連同它們**呼叫到的任何函式**（遞移展開）—— 都不含 `kubectl`、要有 `exit 1`；
#                     case 分派的 promote) / rollback) / undo) 三個分支必須存在、只呼叫對應的
#                     cmd_ 函式。只檢查函式本體的話，把舊實作搬進一個 helper 再呼叫它就繞過去了；
#                     分派分支查不到就 FAIL（不 skip：改個名字就讓檢查靜靜消失，是永遠綠燈的另一種長相）。
#   runtime           真的跑一次：PATH 最前面放一支假的 kubectl（被呼叫就記一筆），對三個指令
#                     各跑一次，必須 exit 1、印出「已停用」與 CANARY-COMPLETE.md、而且假 kubectl
#                     一次都沒被叫到。先跑一次 status 當正向對照 —— 它照舊會呼叫 kubectl，
#                     假 kubectl 沒被記到就代表這個測法本身失效（例如 PATH 沒生效），也算 FAIL。
#                     只用 mktemp -d ＋ bash，不經過 node，避開 node 看不見 /tmp 的坑。
echo "== [15] canary.sh：promote / rollback / undo 已停用、不跑 kubectl、沒有 rollout undo =="

CANARY_SH="canary-manual/scripts/canary.sh"

CANARY_SH_SCRIPT='
const fs = require("fs");
const [file, aspect] = process.argv.slice(1);
if (!fs.existsSync(file)) { console.error(file + " 不存在 —— 被搬走或改名了？[15] 無從檢查。"); process.exit(1); }
const src = fs.readFileSync(file, "utf8").replace(/\r\n/g, "\n");

// --- 剝掉註解：認得單引號、雙引號、反斜線跳脫；# 只有在引號外且位於字首時才是註解 ---
// code = 剝掉註解後的內容；mask = 同長度，但引號內與跳脫字元換成空白（換行保留）。
// 找函式定義與配對大括號一律看 mask：否則 echo "}" 會讓函式本體提早結束，
// 後面的 kubectl 就不在「本體」裡了（review 實測過的假 PASS）。
let code = "", mask = "", q = null;
const put = (t, hide) => { code += t; mask += hide ? t.replace(/[^\n]/g, " ") : t; };
for (let i = 0; i < src.length; i++) {
  const c = src[i];
  if (q === "\x27") { put(c, true); if (c === "\x27") q = null; continue; }
  if (c === "\\") { put(c + (src[i + 1] || ""), true); i++; continue; }
  if (q === "\"") { put(c, true); if (c === "\"") q = null; continue; }
  if (c === "\x27" || c === "\"") { q = c; put(c, true); continue; }
  if (c === "#" && (i === 0 || /[\s;|&(]/.test(src[i - 1]))) {
    while (i < src.length && src[i] !== "\n") i++;
    put("\n", false);
    continue;
  }
  put(c, false);
}

if (aspect === "no-rollout-undo") {
  // 比對前先拿掉引號與反斜線：rollout "undo"、rollout \x27undo\x27、rollout 反斜線換行 undo
  // 在 shell 裡都等於 rollout undo。
  const lines = code.split("\n");
  const norm = t => t.replace(/["\x27\\]/g, "");
  const bad = [];
  lines.forEach((l, i) => {
    if (/\brollout\b/.test(norm(l)) && /\brollout\s+undo\b/.test(norm(l + "\n" + (lines[i + 1] || ""))))
      bad.push((i + 1) + ": " + l.trim());
  });
  if (bad.length) {
    console.error(file + ": 可執行的內容出現 rollout undo（註解已排除）：");
    for (const b of bad) console.error("  " + b);
    console.error("  8.3 列為絕對不要做：還原 pod template（含舊 config-hash）卻不還原固定名稱的 ConfigMap，沒有錯誤訊息。");
    console.error("  回滾照 8.1／8.4 用 git revert。");
    process.exit(1);
  }
  process.exit(0);
}

if (aspect === "disabled-cmds") {
  // 函式定義：name() { ... }、name ( ) 換行再 { ... }、function name { ... }；
  // 定義與大括號配對都在 mask 上找（引號內的 { } 不算），本體從 code 切出來
  const funcs = {};
  const re = /^[ \t]*(?:function[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)[ \t]*(?:\([ \t]*\))?\s*\{/gm;
  let m;
  while ((m = re.exec(mask))) {
    if (!/\([ \t]*\)/.test(m[0]) && !/^\s*function/.test(m[0])) continue;
    let depth = 1, j = re.lastIndex;
    for (; j < mask.length && depth > 0; j++) {
      if (mask[j] === "{") depth++; else if (mask[j] === "}") depth--;
    }
    funcs[m[1]] = code.slice(re.lastIndex, j - 1);
  }
  const names = Object.keys(funcs);
  function reach(text, seen) {
    for (const n of names) {
      if (!seen.has(n) && new RegExp("(^|[^A-Za-z0-9_$-])" + n + "([^A-Za-z0-9_-]|$)", "m").test(text)) {
        seen.add(n); reach(funcs[n], seen);
      }
    }
    return seen;
  }
  let failed = false;
  function fail(...ls) { for (const l of ls) console.error(l); failed = true; }
  function inspect(label, text, needExit) {
    const used = [...reach(text, new Set())];
    const all = [text, ...used.map(n => funcs[n])].join("\n");
    const via = used.length ? "（含它呼叫到的函式：" + used.join(", ") + "）" : "";
    if (/\bkubectl\b/.test(all)) {
      fail(file + ": " + label + via + " 會執行 kubectl。",
        "  promote／rollback 以 canary replicas=0 收尾 → 503 UH 卡到 cookie 過期（8.2）；undo 是 8.3 禁止的動作。",
        "  這三個指令只能印原因並 exit 1；正確流程是 CANARY-COMPLETE.md 第 5 章、8.1、8.4。");
    }
    if (needExit && !/\bexit[ \t]+1\b/.test(all)) {
      fail(file + ": " + label + via + " 沒有 exit 1 —— 停用的指令要以非 0 結束，CI 或包裝腳本才知道它沒做事。");
    }
  }
  const pairs = { promote: "cmd_promote", rollback: "cmd_rollback", undo: "cmd_undo" };
  for (const [sub, fn] of Object.entries(pairs)) {
    if (!(fn in funcs)) {
      fail(file + ": 找不到函式 " + fn + "() —— 改名或刪掉了？無從確認 " + sub + " 已停用，不 skip。");
    } else {
      inspect(fn + "()", funcs[fn], true);
    }
    const arm = new RegExp("^[ \\t]*" + sub + "\\)([^\\n]*?);;", "m").exec(code);
    if (!arm) {
      fail(file + ": case 分派裡找不到 \"" + sub + ")\" 分支（要寫成一行、以 ;; 結尾）—— 無從確認它叫的是停用版本。");
      continue;
    }
    if (!new RegExp("(^|[^A-Za-z0-9_])" + fn + "([^A-Za-z0-9_]|$)").test(arm[1])) {
      fail(file + ": \"" + sub + ")\" 分支是 " + JSON.stringify(arm[1].trim()) + "，沒有呼叫 " + fn + "。");
    }
    inspect("\"" + sub + ")\" 分支", arm[1], false);
  }
  process.exit(failed ? 1 : 0);
}

console.error("CANARY_SH_SCRIPT: 不認得的 aspect " + aspect);
process.exit(2);
'

for aspect in no-rollout-undo disabled-cmds; do
  check "canary.sh $aspect" node -e "$CANARY_SH_SCRIPT" "$CANARY_SH" "$aspect"
done

canary_sh_runtime() {
  local dir rc out failed=0
  [ -f "$CANARY_SH" ] || { echo "$CANARY_SH 不存在，無從執行。"; return 1; }
  dir="$(mktemp -d)" || { echo "mktemp -d 失敗"; return 1; }
  printf '#!/bin/sh\necho "kubectl $*" >> "%s/called"\n' "$dir" > "$dir/kubectl"
  chmod +x "$dir/kubectl"

  # 正向對照：status 照舊呼叫 kubectl，假 kubectl 必須被記到，否則這個測法本身沒效
  PATH="$dir:$PATH" bash "$CANARY_SH" status </dev/null >/dev/null 2>&1
  if [ ! -s "$dir/called" ]; then
    echo "正向對照失敗：跑 status 時假 kubectl 沒被呼叫到 —— PATH 上的假 kubectl 沒生效，下面的斷言不可信。"
    failed=1
  fi
  rm -f "$dir/called"

  for sub in promote rollback undo; do
    out="$(PATH="$dir:$PATH" bash "$CANARY_SH" "$sub" </dev/null 2>&1)"; rc=$?
    if [ "$rc" -ne 1 ]; then
      echo "$sub：exit code = $rc，應該是 1（停用的指令要以非 0 結束）"; failed=1
    fi
    if [ -e "$dir/called" ]; then
      echo "$sub：執行了 kubectl —— $(tr '\n' ';' < "$dir/called")"
      echo "  這三個指令會造成 8.2 的 503 UH 或 8.3 的 rollout undo，只能印原因並 exit 1。"
      failed=1
      rm -f "$dir/called"
    fi
    case "$out" in
      # 比對完整的「這個動作已停用：」—— 用法說明（*) 分支）也含「【已停用】…CANARY-COMPLETE.md」，
      # 分派分支被刪掉時落到用法說明一樣 exit 1，寬鬆的比對會讓這項照樣 PASS。
      *這個動作已停用：*CANARY-COMPLETE.md*) ;;
      *) echo "$sub：輸出沒有「這個動作已停用：…；請照 CANARY-COMPLETE.md <章節>」：$out"; failed=1 ;;
    esac
  done
  rm -rf "$dir"
  return "$failed"
}
check "canary.sh runtime: promote/rollback/undo exit 1 without kubectl" canary_sh_runtime

# =============================================================================
# [16] PeerAuthentication ＋ AuthorizationPolicy：只有 ingress gateway 進得來（US-108）
#
# 這個檢查在防什麼（CANARY-COMPLETE.md 附錄 B.3）：AuthorizationPolicy 的每一種
# 壞法都【沒有症狀】—— 變寬的 policy 照樣「正常運作」，只是 namespace 內的任何
# pod 又能繞過 gateway 與 VS 的路由規則直接打任一色或 actuator。
#   ap-selector：selector 要同時選到兩色的 pod template。只選到一色
#     （例如加上 version）時，另一色沒被擋；選不到任何一色
#     （labels 改了 selector 沒跟著改）時整份靜靜失效；拿掉 selector 則套用到整個
#     namespace。期望值從 TRACK_A_DEPLOYMENTS 讀（以 pod template 的 version label
#     分軌），不寫死 labels；namespace 也要跟 Deployment 一致。action 要明寫 ALLOW。
#   ap-principals：每一條 rule 都要有 from、每一個 source 都要有非空的 principals，
#     而且不得含 "*"。多個 rule／from 之間是 OR：只要有一條比對得到 gateway 以外的來源
#     （沒有 from ＝任何來源；source 只寫 namespaces ＝那個 namespace 的所有來源；
#     principals 含萬用字元），整份就放寬到那些來源。所以也要求「等於目標集合」：
#     全部 rule 裡的 principal 只能有【一個】值，而且不得是 BFF 自己的身分。這個環境的
#     gateway 跟 BFF 同在 ea-pmc（SA default，使用者 2026-11-29 確認），所以不能再用
#     「namespace 不同」判斷；BFF 的身分從 TRACK_A_DEPLOYMENTS 推（pod template 的
#     serviceAccountName ＋ metadata.namespace → /ns/<ns>/sa/<sa>，不釘常數；trust domain
#     不比，只比 ns 與 sa 兩段）。推不出來（沒寫 serviceAccountName）就 FAIL。
#     寫成 BFF 自己的身分 ＝ 只放行 BFF 自己 → 正式流量全部 403，而且看不出原因。
#     principal 必須長成 <trust-domain>/ns/<ns>/sa/<sa>（擋寫成 SA 名稱、SPIFFE URI 之類一定比對
#     不到的形狀），而且要跟 CANARY-COMPLETE.md 附錄 B.3 那段 YAML 的 principals 相同：值是使用者
#     確認過的實際環境（2026-11-29），文件是唯一真實來源，兩邊互相對照、不在這裡釘常數 ——
#     改回 B.3 舊的 istio-system 預設值會讓正式流量全部 403，卻不會有任何其他檢查發現。
#     B.3 裡找不到那段 AuthorizationPolicy 就 FAIL。換環境時兩邊一起改（4.1 第 (5) 項）。
#   vs-no-mesh：VS 的 gateways 含 mesh（或空的＝只綁 mesh）就 FAIL。跟 [12] 的 no-mesh
#     互相指向：mesh 內的呼叫（跟 gateway 同 SA 的除外）會被這份 AP 403，加回 mesh 之前要先改 AP。
#   pa-mode：PeerAuthentication 的 mode（含 portLevelMtls）只能是 PERMISSIVE／STRICT。
#     DISABLE 會讓 principals 永遠比對不到，連 gateway 都被 403；不寫 mode（UNSET）則是
#     繼承上一層，這份檔案就不再代表任何決定。namespace 也要跟 Deployment 一致。
# 兩份都要 apiVersion security.istio.io/v1（B.3；Istio < 1.22 改 v1beta1 時這裡一起改）。
# 檔案不在、或找不到對應的 kind，一律 FAIL，不 skip。
echo "== [16] PeerAuthentication ＋ AuthorizationPolicy：只允許 ingress gateway principal =="

TRACK_A_PA="canary-manual/track-a/base/05-peerauthentication.yaml"
TRACK_A_AP="canary-manual/track-a/base/06-authorizationpolicy.yaml"

AUTHZ_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [paFile, apFile, vsFile, aspect, ...depFiles] = process.argv.slice(1);

let failed = false;
function fail(...lines) { for (const l of lines) console.error(l); failed = true; }
// B.3；Istio < 1.22 的叢集改 v1beta1 時，這裡一起改
const SEC_V1 = "security.istio.io/v1";
const DOC_FILE = "canary-manual/CANARY-COMPLETE.md";   // ap-principals 拿 B.3 的 YAML 對照
function loadKind(file, kind, apiVersion) {
  if (!fs.existsSync(file)) { console.error(file + " 不存在（B.3 的 " + kind + "）"); process.exit(1); }
  const doc = y.loadAll(fs.readFileSync(file, "utf8")).filter(Boolean).find(d => d.kind === kind);
  if (!doc || !doc.spec) { console.error(file + ": 找不到 kind: " + kind + " 或它沒有 spec"); process.exit(1); }
  if (apiVersion && doc.apiVersion !== apiVersion) {
    console.error(file + ": apiVersion = " + doc.apiVersion + "，應該是 " + apiVersion + "（B.3）");
    console.error("  Istio < 1.22 的叢集才改 v1beta1，那時連這項檢查一起改。");
    process.exit(1);
  }
  return doc;
}

// --- 兩份 Deployment：以 pod template 的 version label 分軌（同 [14]）---
function tracksOf() {
  if (depFiles.length === 0) {
    console.error("沒有收到任何 Deployment（TRACK_A_DEPLOYMENTS 是空的？），無從對照。");
    process.exit(1);
  }
  const tracks = {};
  for (const f of depFiles) {
    for (const d of y.loadAll(fs.readFileSync(f, "utf8")).filter(Boolean)) {
      if (d.kind !== "Deployment") continue;
      const labels = d.spec && d.spec.template && d.spec.template.metadata
        && d.spec.template.metadata.labels;
      const v = labels && labels.version;
      if (typeof v !== "string" || !v) {
        fail(f + ": pod template 沒有 version label（" + JSON.stringify(v) + "）");
        continue;
      }
      if (tracks[v]) { fail(f + ": 第二份 version: " + v + " 的 Deployment（另一份在 " + tracks[v].file + "）"); continue; }
      const podSpec = d.spec.template.spec;
      tracks[v] = { file: f, labels, ns: d.metadata && d.metadata.namespace,
        sa: podSpec && podSpec.serviceAccountName };
    }
  }
  if (Object.keys(tracks).length !== 2) {
    fail("TRACK_A_DEPLOYMENTS 要推出兩個不同顏色的 Deployment，實際: " + JSON.stringify(Object.keys(tracks)));
  }
  if (failed) process.exit(1);
  return tracks;
}
function checkNs(file, obj, tracks) {
  const ns = obj.metadata && obj.metadata.namespace;
  for (const t of Object.values(tracks)) {
    if (!ns || ns !== t.ns) {
      fail(file + ": metadata.namespace = " + JSON.stringify(ns) + "，跟 " + t.file + " 的 "
        + JSON.stringify(t.ns) + " 不同 —— 不同 namespace 就管不到這支 BFF。");
    }
  }
}

if (aspect === "ap-selector") {
  const tracks = tracksOf();
  const ap = loadKind(apFile, "AuthorizationPolicy", SEC_V1);
  checkNs(apFile, ap, tracks);
  if (ap.spec.action !== "ALLOW") {
    fail(apFile + ": spec.action = " + JSON.stringify(ap.spec.action) + "，應該明寫 ALLOW（B.3）。");
  }
  if (ap.spec.targetRef || ap.spec.targetRefs) {
    fail(apFile + ": 用了 targetRef(s) —— 這項檢查只解讀 selector.matchLabels（B.3 的寫法）。");
  }
  const ml = ap.spec.selector && ap.spec.selector.matchLabels;
  if (!ml || typeof ml !== "object" || Object.keys(ml).length === 0) {
    fail(apFile + ": spec.selector.matchLabels 是空的或不存在 —— 沒有 selector 的 policy 套用到整個 namespace。",
      "  要寫 app label，同時選到兩色（B.3）。");
    process.exit(1);
  }
  for (const [v, t] of Object.entries(tracks)) {
    if (!Object.entries(ml).every(([k, val]) => t.labels[k] === val)) {
      fail(apFile + ": selector " + JSON.stringify(ml) + " 選不到 " + t.file + "（" + v + "）的 pod template labels "
        + JSON.stringify(t.labels),
        "  " + v + " pod 沒被 policy 保護：namespace 內任何 pod 都能繞過 gateway 直接打它。",
        "  selector 只用兩色共有的 label（app），不含 version；labels 改了要跟著改。");
    }
  }
  process.exit(failed ? 1 : 0);
}

if (aspect === "ap-principals") {
  const tracks = tracksOf();
  const ap = loadKind(apFile, "AuthorizationPolicy", SEC_V1);
  const seen = new Set();
  const rules = ap.spec.rules;
  if (!Array.isArray(rules) || rules.length === 0) {
    // ALLOW ＋ 沒有 rules 等於什麼都不放行（連 gateway 都 403）；這裡一樣擋
    fail(apFile + ": spec.rules 是空的 —— ALLOW policy 沒有規則就是全部拒絕，正式流量會全部 403。");
    process.exit(1);
  }
  // principal 的形狀：<trust-domain>/ns/<namespace>/sa/<serviceaccount>
  const SHAPE = /^[A-Za-z0-9.-]+\/ns\/[a-z0-9-]+\/sa\/[a-z0-9.-]+$/;
  rules.forEach((r, i) => {
    const where = apFile + ": rules[" + i + "]";
    const from = r && r.from;
    if (!Array.isArray(from) || from.length === 0) {
      fail(where + " 沒有 from —— 這條規則比對得到任何來源，整份 policy 等於全部放行。");
      return;
    }
    from.forEach((f, j) => {
      const p = f && f.source && f.source.principals;
      if (!Array.isArray(p) || p.length === 0) {
        fail(where + ".from[" + j + "].source 沒有 principals —— 這個 source 不限定 gateway，",
          "  多個 from 之間是 OR：只要一個 source 變寬，整份就變寬。");
        return;
      }
      for (const v of p) {
        if (typeof v !== "string" || v.includes("*")) {
          fail(where + ".from[" + j + "] 的 principal " + JSON.stringify(v) + " 含萬用字元 * 或不是字串",
            "  萬用字元會把放行範圍放寬到 gateway 以外（\"*\" 是任何經過 mTLS 驗證的來源）。只能寫 ingress gateway 的 principal（B.3）。");
        } else if (!SHAPE.test(v)) {
          fail(where + ".from[" + j + "] 的 principal " + JSON.stringify(v)
            + " 不是 <trust-domain>/ns/<namespace>/sa/<serviceaccount> 的形狀",
            "  形狀不對永遠比對不到 → 正式流量全部 403。實際值照 CANARY-COMPLETE.md 4.1 第 (5) 項查。");
        } else {
          seen.add(v);
        }
      }
    });
  });
  if (seen.size > 1) {
    fail(apFile + ": principals 出現 " + seen.size + " 個不同的值：" + JSON.stringify([...seen]),
      "  只能有 ingress gateway 那一個（B.3）。多一個就是多放行一個繞過 gateway 與 VS 路由規則的來源。");
  }
  // BFF 自己的身分：從兩份 Deployment 推，推不出來就 FAIL（不 skip）
  for (const t of Object.values(tracks)) {
    if (typeof t.sa !== "string" || !t.sa || typeof t.ns !== "string" || !t.ns) {
      fail(t.file + ": 推不出 BFF 的 principal（serviceAccountName = " + JSON.stringify(t.sa)
        + "，metadata.namespace = " + JSON.stringify(t.ns) + "），無從確認 AP 沒有寫成 BFF 自己。");
      continue;
    }
    const self = "/ns/" + t.ns + "/sa/" + t.sa;
    for (const v of seen) {
      if (v.endsWith(self) && v.split("/").length === 5) {
        fail(apFile + ": principal " + JSON.stringify(v) + " 是 BFF 自己的身分（" + t.file + " 的 "
          + t.ns + "/" + t.sa + "）",
          "  那只放行 BFF 自己，ingress gateway 進不來 → 正式流量全部 403。要寫 gateway 的 SA（4.1 第 (5) 項）。");
      }
    }
  }
  // 跟 CANARY-COMPLETE.md 附錄 B.3 的 YAML 互相對照（文件是唯一真實來源）
  const doc = fs.readFileSync(DOC_FILE, "utf8").replace(/\r\n/g, "\n");
  const b3 = doc.indexOf("\n### B.3 ");
  // B.3 之後的第一個 yaml 區塊，而且區塊開頭之前不能越過下一個標題（否則 B.3 的 YAML
  // 被刪掉時會對到別節）。只檢查「標題 → fence 開頭」那段：fence 裡行首的 YAML 註解 # 不算標題。
  const after = b3 < 0 ? "" : doc.slice(b3 + 1);
  const found = after.match(/\n```yaml\n([\s\S]*?)\n```/);
  const m = found && !/\n#{1,3} /.test(after.slice(0, found.index + 1)) ? found : null;
  const docAp = m && y.loadAll(m[1]).filter(Boolean).find(d => d.kind === "AuthorizationPolicy");
  const docP = docAp && docAp.spec && Array.isArray(docAp.spec.rules)
    ? [...new Set(docAp.spec.rules.flatMap(r => (r.from || []).flatMap(f => (f.source && f.source.principals) || [])))]
    : null;
  if (!docP || docP.length === 0) {
    fail(DOC_FILE + ": 附錄 B.3 找不到含 principals 的 AuthorizationPolicy YAML —— 無從對照 " + apFile + "。");
  } else if (JSON.stringify(docP) !== JSON.stringify([...seen])) {
    fail(apFile + ": principals " + JSON.stringify([...seen]) + " 跟 " + DOC_FILE + " 附錄 B.3 的 "
      + JSON.stringify(docP) + " 不同",
      "  B.3 寫的是已確認的實際 gateway 身分；兩邊不一致時先查 4.1 第 (5) 項，再把兩邊改成同一個值。");
  }
  process.exit(failed ? 1 : 0);
}

if (aspect === "vs-no-mesh") {
  const vs = loadKind(vsFile, "VirtualService", null);
  const gws = vs.spec.gateways;
  if (!Array.isArray(gws) || gws.length === 0) {
    fail(vsFile + ": spec.gateways 是空的 —— Istio 會把它當成只綁 mesh。");
  } else if (gws.includes("mesh")) {
    fail(vsFile + ": spec.gateways 含 mesh。");
  }
  if (failed) {
    console.error("  " + apFile + " 只允許 ingress gateway 的 principal：mesh 內的呼叫（跟 gateway 同 SA 的除外）會被 403，");
    console.error("  VS 綁 mesh 等於替永遠進不來的呼叫者寫路由。要加回 mesh，先改那份 AuthorizationPolicy（3.4、B.3）。");
  }
  process.exit(failed ? 1 : 0);
}

if (aspect === "pa-mode") {
  const tracks = tracksOf();
  const pa = loadKind(paFile, "PeerAuthentication", SEC_V1);
  checkNs(paFile, pa, tracks);
  const OK = ["PERMISSIVE", "STRICT"];
  const mode = pa.spec.mtls && pa.spec.mtls.mode;
  if (!OK.includes(mode)) {
    fail(paFile + ": spec.mtls.mode = " + JSON.stringify(mode) + "，只能是 PERMISSIVE 或 STRICT（B.3）。",
      mode === "DISABLE"
        ? "  DISABLE 關掉 mTLS：AuthorizationPolicy 的 principals 永遠比對不到，連 gateway 都 403。"
        : "  不寫（UNSET）就是繼承上一層，這份檔案不再代表任何決定。");
  }
  const plm = pa.spec.portLevelMtls || {};
  for (const [port, m] of Object.entries(plm)) {
    const pm = m && m.mode;
    if (!OK.includes(pm)) {
      fail(paFile + ": portLevelMtls[" + port + "].mode = " + JSON.stringify(pm)
        + " —— 這個 port 上的 principals 會比對不到（DISABLE）或不再代表任何決定，只能是 PERMISSIVE／STRICT。");
    }
  }
  process.exit(failed ? 1 : 0);
}

console.error("AUTHZ_SCRIPT: 不認得的 aspect " + aspect);
process.exit(2);
'

for aspect in ap-selector ap-principals vs-no-mesh pa-mode; do
  check "authz $aspect" \
    node -e "$AUTHZ_SCRIPT" "$TRACK_A_PA" "$TRACK_A_AP" "$TRACK_A_VS" "$aspect" "${TRACK_A_DEPLOYMENTS[@]}"
done

# =============================================================================
# [13b] blue / green 兩色對稱（US-110，CANARY-COMPLETE.md 第 2 章、3.3、3.7）
#
# 這個檢查在防什麼：
#   replicas  任何一色都可能是正式色。某一色被縮成 1（或兩色不相等）在它閒置時
#             完全沒有症狀，等 VS 把正式流量切過去才發現容量減半／整色單點。
#   colors    「顏色」綁在四個地方：Deployment 的名稱、metadata label、selector、
#             pod template 的 version label，以及 DR 的 subset 名稱與 labels。DR 的
#             subset 對不上任何 pod → 空 subset → 503 UH；多一個沒有 pod 的 subset
#             （例如改名前的 canary 復活）則是任何人把 VS 指過去就 503。
# 顏色集合不寫死，從 TRACK_A_DEPLOYMENTS 讀；讀不到就 FAIL。
echo "== [13b] blue / green 兩色對稱：replicas 相等且 >= 2、DR subset 等於 version label 集合 =="

COLOR_SYMMETRY_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [drFile, aspect, ...depFiles] = process.argv.slice(1);
let failed = false;
function fail(...lines) { for (const l of lines) console.error(l); failed = true; }
const deps = [];
for (const f of depFiles) {
  for (const d of y.loadAll(fs.readFileSync(f, "utf8")).filter(Boolean)) {
    if (d.kind === "Deployment") deps.push({ f, d });
  }
}
if (deps.length !== 2) {
  console.error("TRACK_A_DEPLOYMENTS 裡有 " + deps.length + " 個 Deployment，應該剛好 2 個（兩色各一）。");
  process.exit(1);
}
const colorOf = x => {
  const l = x.d.spec && x.d.spec.template && x.d.spec.template.metadata && x.d.spec.template.metadata.labels;
  return l && l.version;
};

if (aspect === "replicas") {
  for (const x of deps) {
    const r = x.d.spec && x.d.spec.replicas;
    if (!Number.isInteger(r) || r < 2) {
      fail(x.f + ": spec.replicas = " + JSON.stringify(r) + "，兩色都要明寫整數且 >= 2。",
        "  任何一色都可能是正式色：0 或 1 的那一色一旦接手正式流量就是中斷或單點（3.7）。");
    }
  }
  const [a, b] = deps;
  if (!failed && a.d.spec.replicas !== b.d.spec.replicas) {
    fail("兩色的 replicas 不相等：" + a.f + " = " + a.d.spec.replicas + "，" + b.f + " = " + b.d.spec.replicas,
      "  兩份規格要對稱；切換時不應該同時改容量（3.7）。");
  }
  process.exit(failed ? 1 : 0);
}

if (aspect === "colors") {
  for (const x of deps) {
    const v = colorOf(x);
    if (typeof v !== "string" || !v) { fail(x.f + ": pod template 沒有 version label，推不出它是哪一色。"); continue; }
    const name = x.d.metadata && x.d.metadata.name;
    if (typeof name !== "string" || !name.endsWith("-" + v)) {
      fail(x.f + ": metadata.name = " + JSON.stringify(name) + " 沒有以 -" + v + "（pod template version label）結尾。");
    }
    const top = x.d.metadata && x.d.metadata.labels && x.d.metadata.labels.version;
    const sel = x.d.spec.selector && x.d.spec.selector.matchLabels && x.d.spec.selector.matchLabels.version;
    if (top !== v || sel !== v) {
      fail(x.f + ": version label 三處不一致：metadata " + JSON.stringify(top) + "、selector "
        + JSON.stringify(sel) + "、pod template " + JSON.stringify(v));
    }
    for (const t of x.d.spec.template.spec.topologySpreadConstraints || []) {
      const tv = t.labelSelector && t.labelSelector.matchLabels && t.labelSelector.matchLabels.version;
      if (tv !== undefined && tv !== v) {
        fail(x.f + ": topologySpreadConstraints 選的是 version " + JSON.stringify(tv) + "，不是自己的 " + v);
      }
    }
  }
  if (failed) process.exit(1);
  const colors = deps.map(colorOf).sort();
  if (colors[0] === colors[1]) fail("兩份 Deployment 的 version label 相同（" + colors[0] + "）。");
  const dr = y.loadAll(fs.readFileSync(drFile, "utf8")).filter(Boolean).find(d => d.kind === "DestinationRule");
  const subsets = (dr && dr.spec && dr.spec.subsets) || [];
  const names = subsets.map(s => s && s.name).sort();
  if (JSON.stringify(names) !== JSON.stringify(colors)) {
    fail(drFile + ": subset 名稱集合 " + JSON.stringify(names) + " 不等於兩份 Deployment 的 version label 集合 " + JSON.stringify(colors),
      "  沒有對應 pod 的 subset 是空的 → VS 指過去就 503 UH；少一個 subset 則那一色接不到流量。");
  }
  for (const s of subsets) {
    const v = s && s.labels && s.labels.version;
    if (v !== (s && s.name)) {
      fail(drFile + ": subset " + JSON.stringify(s && s.name) + " 的 labels.version = " + JSON.stringify(v) + "，要跟 subset 名稱相同。",
        "  名稱是 blue、選到 green 的 pod：VS 以為切到某一色，實際流量去了另一色。");
    }
  }
  process.exit(failed ? 1 : 0);
}

console.error("COLOR_SYMMETRY_SCRIPT: 不認得的 aspect " + aspect);
process.exit(2);
'

for aspect in replicas colors; do
  check "blue-green symmetry $aspect" \
    node -e "$COLOR_SYMMETRY_SCRIPT" "$TRACK_A_DR" "$aspect" "${TRACK_A_DEPLOYMENTS[@]}"
done

# =============================================================================
# [12b] app 層 pilot 名單機制已停用（US-112，CANARY-COMPLETE.md 3.8）
#
# 這個檢查在防什麼：
#   進新版的入口只能有一個（VS 的 ?track=）。名單機制復活不會有任何錯誤訊息：
#     1. pilot 名單 ConfigMap 或掛它的 volume 長回來（roster）。
#     2. APP_CANARY_ENABLED 打開 → app 依名單發 canary=always 並轉址（env）。
#        要求兩份 Deployment 明寫 "false"：env 優先於 ConfigMap 的 app.canary.enabled。
#     3. 任一色的 APP_TRACK 是 canary → 即使 enabled=false，那一色仍會把握著舊
#        canary=always cookie 的人 302 轉址（後端 CanaryTrackDecider 的 off＋canary 列）。
#        兩色也要相同：它不再用來分軌。
#     4. APP_TRACK 只透過 ConfigMap 的佔位生效：把 app.canary.track 寫死（例如
#        canary），env 的值就沒人讀了；另一個 env APP_CANARY_TRACK 則會直接蓋過它。
echo "== [12b] app 層 pilot 名單已停用 =="

PILOT_OFF_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [aspect, ...files] = process.argv.slice(1);
const WHY = "  進新版的入口是 VS 的 ?track=，名單機制已停用（CANARY-COMPLETE.md 3.8）。";
const ROSTER = "pmc-epmmformquery-canary-pilot";
let failed = false;
function fail(...lines) { for (const l of lines) console.error(l); failed = true; }
if (files.length === 0) fail("沒有收到任何檔案，無從檢查。");
const load = f => y.loadAll(fs.readFileSync(f, "utf8")).filter(Boolean);

if (aspect === "roster") {
  // 找「值剛好等於名單名稱」的欄位：metadata.name、volume／projected／envFrom 的引用都算。
  // 解析後比對，所以註解、以及 ConfigMap 內嵌設定字串裡提到它不算。
  const walk = (o, path, f) => {
    if (o === ROSTER) fail(f + ": " + path + " = " + ROSTER, WHY);
    else if (o && typeof o === "object") for (const [k, v] of Object.entries(o)) walk(v, path + "." + k, f);
  };
  for (const f of files) load(f).forEach(d => walk(d, d.kind || "?", f));
} else if (aspect === "env") {
  const tracks = [];
  for (const f of files) {
    const dep = load(f).find(d => d.kind === "Deployment");
    const cs = dep && dep.spec && dep.spec.template && dep.spec.template.spec && dep.spec.template.spec.containers;
    if (!cs || !cs.length) { fail(f + ": 找不到 Deployment 的 containers。"); continue; }
    for (const c of cs) {
      const get = n => (c.env || []).filter(e => e.name === n);
      const en = get("APP_CANARY_ENABLED");
      if (en.length !== 1 || en[0].value !== "false") {
        fail(f + ": container " + c.name + " 的 APP_CANARY_ENABLED 要明寫一次 \"false\"，實際: " + JSON.stringify(en), WHY);
      }
      if (get("APP_CANARY_TRACK").length) {
        fail(f + ": container " + c.name + " 設了 APP_CANARY_TRACK —— 它直接蓋掉 app.canary.track，繞過 APP_TRACK。", WHY);
      }
      const tr = get("APP_TRACK");
      const v = tr.length === 1 ? tr[0].value : undefined;
      if (typeof v !== "string" || v === "" || v.toLowerCase() === "canary") {
        fail(f + ": container " + c.name + " 的 APP_TRACK 要明寫一次、且不能是 canary，實際: " + JSON.stringify(tr),
          "  canary 角色在 APP_CANARY_ENABLED=false 時仍會驅逐握著舊 canary=always cookie 的人。", WHY);
      } else tracks.push([f, v]);
    }
  }
  if (new Set(tracks.map(t => t[1])).size > 1) {
    fail("兩份 Deployment 的 APP_TRACK 要相同（不再用來分軌），實際: " + tracks.map(t => t.join(" = ")).join("、"), WHY);
  }
} else {
  console.error("PILOT_OFF_SCRIPT: 不認得的 aspect " + aspect);
  process.exit(2);
}
process.exit(failed ? 1 : 0);
'

check "pilot disabled roster" node -e "$PILOT_OFF_SCRIPT" roster "${TRACK_A_ALL_YAML[@]}"
check "pilot disabled env" node -e "$PILOT_OFF_SCRIPT" env "${TRACK_A_DEPLOYMENTS[@]}"
# 寫死 canary 的話 Deployment 的 APP_TRACK 沒人讀，名單停用的那一色照樣驅逐轉址。
assert_cm_key "app.canary.track" '${APP_TRACK:stable}'

# =============================================================================
# [17] VS 的發布階段辨識與各階段不變式（US-114／US-115，CANARY-COMPLETE.md 3.4）
#
# 這個檢查在防什麼（每一種 kubectl apply 都照收、探針照綠）：
#   1. VS 停在「不屬於任何階段」的半套狀態（刪了一條、順序錯、規則改名、match 多塞條件）。
#      例：只有 to-<色> 沒有 pin-<色> —— JS／XHR 與 OIDC callback 不帶 ?track，登入從新色
#      開始、callback 落到正式色，OIDC state 對不上，登入必定失敗。
#   2. Set-Cookie 寫在 headers.*.set：覆寫掉 app 的 session cookie，登入壞掉。
#   3. cookie 屬性錯：SameSite=Strict（Keycloak 跨站導回不帶 cookie → callback 換邊）、
#      Max-Age 短於 session timeout（session 還在、人卻被換色）、Path 對不上 context prefix。
#   4. pin 的 regex 沒有邊界或比對到別的值：不該進新色的人被送進新色。
#   4b. 某條規則（或範本）的 timeout／retries／port／x-app-track 跟 manifest 走樣，
#      或用 headers.request 改寫請求。
#   5. 3.4 的 YAML 範本跟閘門脫鉤：範本是拿來整段複製的，壞掉要在 commit 前就知道。
#
#   6. 階段 2／2.9（US-115）：少了 pin-<正式色> 或排在 split 之後 → 已分到正式色的人每個請求
#      重抽一次顏色（DR 的 consistentHash 只在選定的 subset 內選 pod，補不了）；split 的
#      Set-Cookie 顏色跟自己的 destination 對不上、或寫在規則層級（兩色貼同一個值）→ 下一個
#      請求換色、被登出；weight 沒寫或加起來不是 100 → 比例跟讀到的數字不一樣。
#
# 階段靠規則的 name 序列判斷（命名規則在 3.4）；歸不到任何一階段 → FAIL。
# 期望值全部用推的：正式色＝default 的 subset、新色＝to-<色>；subset／host 推自 DR；
# context prefix 與 session timeout 推自每一份 track-a ConfigMap；範本的
# apiVersion／name／namespace／hosts／gateways、各規則的 timeout／retries／port 要等於實際的 VS manifest
# （timeout／retries 的對照基準是 manifest 的 primary，階段 2／2.9 沒有 primary 就用 split）。
echo "== [17] VS 發布階段辨識：休息／1／2／2.9 的規則、pin 與 Set-Cookie（manifest ＋ 3.4 範本）=="

VS_PHASE_SCRIPT='
const fs = require("fs"), y = require("js-yaml");
const [aspect, drFile, vsFile, docFile, ...cmFiles] = process.argv.slice(1);
let failed = false;
function fail(...lines) { for (const l of lines) console.error(l); failed = true; }
function die(...lines) { fail(...lines); process.exit(1); }
const loadVs = f => y.loadAll(fs.readFileSync(f, "utf8")).filter(Boolean).find(d => d.kind === "VirtualService");

const dr = y.loadAll(fs.readFileSync(drFile, "utf8")).filter(Boolean).find(d => d.kind === "DestinationRule");
const subsets = ((dr && dr.spec && dr.spec.subsets) || []).map(s => s && s.name);
const drHost = dr && dr.spec && dr.spec.host;
if (subsets.length < 2 || !drHost) die(drFile + ": 讀不到 DestinationRule 的 host 與兩個 subset，VS 無從對照。");

if (cmFiles.length === 0) die("沒有收到任何 ConfigMap，uri.prefix 與 Max-Age 無從對照。");
const cms = cmFiles.map(f => {
  const cm = y.load(fs.readFileSync(f, "utf8"));
  const app = y.load((cm && cm.data && cm.data["application.yml"]) || "") || {};
  const prefix = app.app && app.app["context-prefix"];
  const raw = app.server && app.server.servlet && app.server.servlet.session && app.server.servlet.session.timeout;
  const sec = toSeconds(raw, SPRING);
  if (typeof prefix !== "string" || !prefix.startsWith("/")) die(f + ": 讀不到 app.context-prefix。");
  if (sec === null || sec <= 0) die(f + ": server.servlet.session.timeout = " + JSON.stringify(raw) + " 讀不到、解析不了或永不逾時，Max-Age 無從對照。");
  return { f, prefix, raw, sec };
});

const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const keysOf = o => Object.keys(o || {}).sort();
const onlyKeys = (o, allowed) => keysOf(o).filter(k => !allowed.includes(k));
const cookieHeaders = o => keysOf(o).filter(k => k.toLowerCase() === "set-cookie");

// 依 name 序列判斷階段。回傳 { phase, fresh（新色）, official（正式色） }，歸不到回傳字串原因。
function classify(http) {
  const names = http.map(h => (h && h.name) || "(無名)");
  const def = http[http.length - 1];
  if (!def || def.name !== "default") return "最後一條規則要是 default";
  const dest = (def.route || []).map(r => r && r.destination && r.destination.subset);
  if (dest.length !== 1 || !subsets.includes(dest[0])) return "default 要剛好一個指向 DR subset 的 destination（正式色由它決定），實際: " + JSON.stringify(dest);
  const official = dest[0];
  if (same(names, ["primary", "default"])) return { phase: "休息", official };
  const m = /^to-(.+)$/.exec(names[0]);
  if (!m) return "規則序列 " + names.join("、") + " 不是任何一個階段";
  const fresh = m[1];
  if (!subsets.includes(fresh)) return "to-" + fresh + " 的顏色不在 DR subsets（" + subsets.join("／") + "）裡";
  if (fresh === official) return "to-" + fresh + " 指的是正式色（default 也指向 " + official + "）：?track 入口要指向新色";
  if (same(names, ["to-" + fresh, "pin-" + fresh, "primary", "default"])) return { phase: "1", fresh, official };
  if (same(names, ["to-" + fresh, "pin-" + fresh, "pin-" + official, "split", "default"])) {
    const w = c => (http[3].route || []).filter(r => r && r.destination && r.destination.subset === c).map(r => r.weight);
    return { phase: same(w(fresh), [100]) && same(w(official), [0]) ? "2.9" : "2", fresh, official };
  }
  return "規則序列 " + names.join("、") + " 不是任何一個階段（階段 1 要剛好是 to-" + fresh + "、pin-" + fresh + "、primary、default；"
    + "階段 2／2.9 要剛好是 to-" + fresh + "、pin-" + fresh + "、pin-" + official + "、split、default —— 兩個 pin 都要排在 split 之前）";
}

function checkSetCookie(where, value, color) {
  if (typeof value !== "string") return fail(where + ": Set-Cookie 要是字串。");
  const [pair, ...rest] = value.split(";").map(s => s.trim());
  if (pair !== "epmm-track=" + color) fail(where + ": Set-Cookie 的值要是 epmm-track=" + color + "，實際: " + pair);
  const attrs = new Map();
  for (const a of rest) {
    const i = a.indexOf("=");
    const k = (i < 0 ? a : a.slice(0, i)).trim().toLowerCase();
    if (attrs.has(k)) fail(where + ": Set-Cookie 的屬性 " + k + " 重複。");
    attrs.set(k, i < 0 ? true : a.slice(i + 1).trim());
  }
  const want = ["httponly", "max-age", "path", "samesite", "secure"];
  if (!same([...attrs.keys()].sort(), want)) {
    fail(where + ": Set-Cookie 的屬性要剛好是 Path、Max-Age、HttpOnly、Secure、SameSite，實際: " + rest.join("; "));
  }
  for (const k of ["httponly", "secure"]) if (attrs.get(k) !== true) fail(where + ": Set-Cookie 要有 " + k + "（不帶值）。");
  if (String(attrs.get("samesite")).toLowerCase() !== "lax") {
    fail(where + ": SameSite 要是 Lax，實際: " + attrs.get("samesite"),
      "  Keycloak 導回是跨站 top-level GET：Strict 不帶 cookie → callback 換色 → 登入失敗。");
  }
  const age = String(attrs.get("max-age"));
  for (const c of cms) {
    if (attrs.get("path") !== c.prefix) fail(where + ": Path 要等於 " + c.f + " 的 app.context-prefix（" + c.prefix + "），實際: " + attrs.get("path"));
    if (!/^[0-9]+$/.test(age) || Number(age) < c.sec) {
      fail(where + ": Max-Age = " + age + "，要 >= " + c.f + " 的 session timeout " + c.raw + "（" + c.sec + " 秒）。",
        "  cookie 先過期：session 還在的使用者被換色，等於被登出。");
    }
  }
}

function checkPinRegex(where, re, color) {
  if (typeof re !== "string") return fail(where + ": pin 要用 headers.cookie.regex。");
  let r;
  try { r = new RegExp("^(?:" + re + ")$"); } catch (e) { return fail(where + ": regex 無法解析: " + re); }
  const other = subsets.filter(s => s !== color);
  const t = "epmm-track=" + color;
  const yes = [t, "a=1; " + t, t + "; b=2", "a=1; " + t + "; b=2"];
  const no = ["x" + t, t + "x", "a=1; x" + t, t + "x; b=2", "a=" + color, "other=" + t, "a=1; b=2",
    ...other.map(o => "epmm-track=" + o)];
  for (const s of yes) if (!r.test(s)) fail(where + ": regex 應該比對到 " + JSON.stringify(s) + "，實際沒有: " + re);
  for (const s of no) if (r.test(s)) fail(where + ": regex 不應該比對到 " + JSON.stringify(s) + ": " + re);
  // 樣本抽不完所有寫法（多接一個 |其他條件、分隔符放寬），所以再要求整串就是 3.4 的形式
  const want = "^(.*;\\s*)?" + t + "(\\s*;.*)?$";
  if (re !== want) fail(where + ": regex 要剛好是 " + want + "，實際: " + re);
}

// destination 本身：subset 在 DR 裡、host／port 對得上；顏色對不對由呼叫端判斷
function checkDestination(at, d) {
  if (!subsets.includes(d.subset)) fail(at + ": subset " + JSON.stringify(d.subset) + " 不在 DR subsets 裡。");
  if (d.host !== drHost) fail(at + ": destination.host 要等於 DR 的 host " + drHost + "，實際: " + JSON.stringify(d.host));
  if (!same(d.port, ref.port)) fail(at + ": destination.port 要等於 " + vsFile + " 的 default（" + JSON.stringify(ref.port) + "），實際: " + JSON.stringify(d.port));
}

// headers（規則層級或 destination 層級）：x-app-track 要等於 track；cookie 給定時 add 剛好一個該色的 Set-Cookie，否則不得有 add。
// 回傳放行的 add 物件（給下面走遍整份 http 的 Set-Cookie 掃描用）。
function checkHeaders(at, headers, track, cookie) {
  const res = headers && headers.response;
  const set = res && res.set;
  const wantSet = track === undefined ? undefined : { "x-app-track": track };
  if (!same(set, wantSet)) fail(at + ": headers.response.set 要是 " + JSON.stringify(wantSet) + "，實際: " + JSON.stringify(set));
  const add = res && res.add;
  // 不認 headers.request：request.set 的 cookie 會蓋掉使用者送來的 session cookie
  const extra = onlyKeys(headers, ["response"]).concat(onlyKeys(res, ["set", "add"]));
  if (extra.length) fail(at + ": headers 底下只認 response 的 set／add，實際多了 " + extra.join("、"));
  if (cookie === undefined) {
    if (add !== undefined) fail(at + ": 不該有 headers.response.add。");
    return undefined;
  }
  const ks = cookieHeaders(add);
  if (ks.length !== 1 || keysOf(add).length !== 1) {
    fail(at + ": headers.response.add 要剛好是一個 Set-Cookie（讓後續請求被 pin 認得），實際: " + JSON.stringify(add));
    return undefined;
  }
  checkSetCookie(at, add[ks[0]], cookie);
  return add;
}

// split：兩色各一個 destination，weight 總和 100，header 全部寫在 destination 自己身上
function checkSplit(at, h, c, allowed) {
  if (h.headers !== undefined) {
    fail(at + ": split 不可以有規則層級的 headers —— 它套用到整條 route，兩色回來的回應會拿到同一個值。",
      "  x-app-track 與 Set-Cookie 寫在各個 destination 的 headers.response。");
  }
  const route = h.route || [];
  const got = route.map(r => r && r.destination && r.destination.subset);
  if (route.length !== 2 || !same([...got].sort(), [c.fresh, c.official].sort())) {
    return fail(at + ": 要剛好兩個 destination（" + c.official + "、" + c.fresh + " 各一），實際: " + JSON.stringify(got));
  }
  let sum = 0;
  route.forEach((r, i) => {
    const color = got[i];
    const where = at + " 的 destination " + color;
    checkDestination(where, r.destination);
    const rx = onlyKeys(r, ["destination", "weight", "headers"]);
    if (rx.length) fail(where + ": 不認得的欄位 " + rx.join("、") + "。");
    if (!Number.isInteger(r.weight) || r.weight < 0 || r.weight > 100) fail(where + ": weight 要寫成 0～100 的整數，實際: " + JSON.stringify(r.weight));
    else sum += r.weight;
    const add = checkHeaders(where, r.headers, color, color);
    if (add) allowed.add(add);
  });
  if (sum !== 100) fail(at + ": 兩個 weight 加起來要是 100，實際: " + sum);
}

function checkVs(where, vs) {
  const http = vs && vs.spec && vs.spec.http;
  if (!Array.isArray(http) || http.length === 0) { fail(where + ": 沒有 spec.http。"); return null; }
  const c = classify(http);
  if (typeof c === "string") { fail(where + ": 無法歸類發布階段 —— " + c, "  命名與各階段的規則序列見 CANARY-COMPLETE.md 3.4。"); return null; }
  const allowed = new Set();   // 允許出現 Set-Cookie 的 add 物件
  for (const h of http) {
    const at = where + "（階段 " + c.phase + "）規則 " + h.name;
    const kind = h.name.startsWith("to-") ? "to" : h.name.startsWith("pin-") ? "pin" : h.name;
    // 這條規則的顏色：to-／pin- 看名字（classify 已保證是新色或正式色），primary／default 是正式色
    const target = kind === "to" || kind === "pin" ? h.name.slice(h.name.indexOf("-") + 1) : c.official;
    const extra = onlyKeys(h, ["name", "match", "route", "headers", "timeout", "retries"]);
    if (extra.length) fail(at + ": 不認得的欄位 " + extra.join("、") + " —— 它會改變這條規則的行為。");

    if (kind === "default") {
      if (h.match !== undefined) fail(at + ": default 不可以有 match。");
    } else {
      const ms = h.match || [];
      const m = ms[0] || {};
      const want = kind === "to" ? ["queryParams", "uri"] : kind === "pin" ? ["headers", "uri"] : ["uri"];
      if (ms.length !== 1 || !same(keysOf(m), want)) {
        fail(at + ": 要剛好一個 match，條件剛好是 " + want.join(" ＋ ") + "，實際: " + JSON.stringify(h.match));
      }
      for (const cm of cms) {
        if (!same(m.uri, { prefix: cm.prefix })) fail(at + ": match 的 uri 要是 prefix " + cm.prefix + "（" + cm.f + "），實際: " + JSON.stringify(m.uri));
      }
      if (kind === "to" && !same(m.queryParams, { track: { exact: c.fresh } })) {
        fail(at + ": queryParams 要剛好是 track.exact = " + c.fresh + "（新色），實際: " + JSON.stringify(m.queryParams));
      }
      if (kind === "pin") {
        if (!same(keysOf(m.headers), ["cookie"]) || !same(keysOf(m.headers.cookie), ["regex"])) {
          fail(at + ": match.headers 要剛好是 cookie.regex，實際: " + JSON.stringify(m.headers));
        } else checkPinRegex(at, m.headers.cookie.regex, target);
      }
    }

    // 逾時／重試跟著實際 manifest 走（retryOn 的值由 [12] 把關）：範本與各規則不能各寫各的
    if (h.timeout !== ref.main.timeout) fail(at + ": timeout 要等於 " + vsFile + " 的 " + ref.main.name + "（" + ref.main.timeout + "），實際: " + h.timeout);
    const wantRetries = kind === "default" ? undefined : ref.main.retries;
    if (!same(h.retries, wantRetries)) fail(at + ": retries 要是 " + JSON.stringify(wantRetries) + "，實際: " + JSON.stringify(h.retries));

    if (kind === "split") { checkSplit(at, h, c, allowed); continue; }

    const add = checkHeaders(at, h.headers, kind === "default" ? undefined : target, kind === "to" ? target : undefined);
    if (add) allowed.add(add);
    const route = h.route || [];
    const d = route[0] && route[0].destination;
    if (route.length !== 1 || !d) fail(at + ": 要剛好一個 destination。");
    else {
      checkDestination(at, d);
      if (d.subset !== target) fail(at + ": 要送去 " + target + "（" + (target === c.fresh ? "新色" : "正式色") + "），實際: " + JSON.stringify(d.subset));
      const rx = onlyKeys(route[0], ["destination", "weight"]);
      if (rx.length) fail(at + ": route[0] 不認得的欄位 " + rx.join("、") + "。");
    }
  }
  // Set-Cookie 走遍整份 http：任何 set 裡都不行；add 只允許上面放行的那幾個
  // （to-<新色> 規則層級、split 的各個 destination）。
  (function walk(o, path) {
    if (!o || typeof o !== "object") return;
    for (const [k, v] of Object.entries(o)) {
      if (k === "set" && cookieHeaders(v).length) {
        fail(where + ": " + path + ".set 含 Set-Cookie —— set 會覆寫掉 app 的 session cookie，登入壞掉；只能用 add。");
      }
      if (k === "add" && !allowed.has(v) && cookieHeaders(v).length) {
        fail(where + ": " + path + ".add 的 Set-Cookie 沒有通過上面的檢查或放錯位置（只有 to-<新色> 的規則層級與 split 的各個 destination 可以發）。");
      }
      walk(v, path + "." + k);
    }
  })(http, "spec.http");
  return c;
}

const manifest = loadVs(vsFile);
if (!manifest) die(vsFile + ": 找不到 kind: VirtualService。");
const manifestRule = n => ((manifest.spec && manifest.spec.http) || []).find(h => h && h.name === n);
const mm = manifestRule("primary") || manifestRule("split"), md = manifestRule("default");
const ref = { main: mm, port: md && md.route && md.route[0] && md.route[0].destination && md.route[0].destination.port };
if (!mm || !mm.timeout || !mm.retries || !ref.port) die(vsFile + ": 讀不到 primary（階段 2／2.9 是 split）的 timeout／retries 或 default 的 destination.port，無從對照。");

if (aspect === "manifest") {
  const c = checkVs(vsFile, manifest);
  if (!failed) console.log("目前階段: " + c.phase + "（正式色 " + c.official + "）");
} else if (aspect === "templates") {
  const lines = fs.readFileSync(docFile, "utf8").split(/\r?\n/);
  const blocks = fenceBlocks(lines);
  const fenced = fencedLines(blocks);
  const head = i => !fenced.has(i) && /^#{1,3} /.test(lines[i]);
  const start = lines.findIndex((l, i) => head(i) && l.startsWith("### 3.4 "));
  if (start < 0) die(docFile + ": 找不到 ### 3.4 標題，範本無從檢查。");
  let end = start + 1;
  while (end < lines.length && !head(end)) end++;
  const seen = [];
  for (const b of blocks.filter(b => b.start > start && b.start < end)) {
    const where = docFile + " 第 " + (b.start + 1) + " 行的區塊";
    const body = lines.slice(b.start + 1, b.end).map(l => fenceBody(l, b.open)).join("\n");
    if (b.status !== "closed") { fail(where + ": 沒有正常結束。"); continue; }
    if (!/^(yaml|yml)$/i.test(b.open.lang)) {
      if (/VirtualService|^\s*http:/m.test(body)) fail(where + ": 看起來是 VS，但 fence 沒標 yaml —— 會逃過檢查。");
      continue;
    }
    let docs;
    try { docs = y.loadAll(body).filter(Boolean); } catch (e) { fail(where + ": YAML 解析失敗: " + e.reason); continue; }
    if (docs.length !== 1 || docs[0].kind !== "VirtualService") {
      fail(where + ": 3.4 的每個 yaml 區塊都要是一份完整的 VirtualService（可直接複製）。");
      continue;
    }
    const t = docs[0];
    const pick = v => [v.apiVersion, v.metadata && v.metadata.name, v.metadata && v.metadata.namespace, v.spec && v.spec.hosts, v.spec && v.spec.gateways];
    if (!same(pick(t), pick(manifest))) {
      fail(where + ": apiVersion／name／namespace／hosts／gateways 要等於 " + vsFile,
        "  範本: " + JSON.stringify(pick(t)), "  manifest: " + JSON.stringify(pick(manifest)));
    }
    const c = checkVs(where, t);
    if (c) seen.push(c.phase);
  }
  for (const p of ["休息", "1", "2", "2.9"]) {
    if (!seen.includes(p)) fail(docFile + ": 3.4 缺少階段「" + p + "」的 VS 範本（找到: " + (seen.join("、") || "沒有") + "）。");
  }
} else {
  die("VS_PHASE_SCRIPT: 不認得的 aspect " + aspect);
}
process.exit(failed ? 1 : 0);
'

TRACK_A_DOC="canary-manual/CANARY-COMPLETE.md"
for aspect in manifest templates; do
  check "virtualservice phase $aspect" \
    node -e "$GUIDE_FENCE_JS$SPRING_DURATION_JS$VS_PHASE_SCRIPT" "$aspect" "$TRACK_A_DR" "$TRACK_A_VS" "$TRACK_A_DOC" "${TRACK_A_CONFIGMAPS[@]}"
done

# =============================================================================
# [18] 發布與回滾 SOP（CANARY-COMPLETE.md 第 5、8 章）不得退回舊的 pilot 流程（US-116）
#
# 這個檢查在防什麼：manifest 已經是 VS 驅動的分階段 blue/green，SOP 若被從舊版本整段貼回來
# （canary 權重永遠 0、pilot 名單、APP_CANARY_ENABLED 排空），照著做的人會去改已經不存在的機制，
# 而 manifest 的檢查全部照樣 PASS。只看讀者看得到的散文：code fence 與 HTML 註解不算。
# 另要求目標內容在：第 5 章每個階段各有一個小節標題，第 8 章有 git revert 與 rollout undo 的禁令。
# =============================================================================
echo "== [18] 發布／回滾 SOP：第 5、8 章沒有舊的 pilot／canary 規則，且涵蓋每個階段 =="

SOP_SCRIPT='
const fs = require("fs");
const [file, chapter] = process.argv.slice(1);
const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);
const fenced = fencedLines(fenceBlocks(lines));
// 先拿掉 fence 的行，再剝 HTML 註解（可跨行），剩下的就是讀者看到的散文。
const prose = lines.map((l, i) => fenced.has(i) ? "" : l).join("\n")
  .replace(/<!--[\s\S]*?(-->|$)/g, m => m.replace(/[^\n]/g, "")).split("\n");
const start = prose.findIndex(l => l.startsWith("## " + chapter + ". "));
if (start < 0) { console.error(file + ": 找不到第 " + chapter + " 章的 ## 標題，SOP 無從檢查。"); process.exit(1); }
let end = start + 1;
while (end < prose.length && !/^#{1,2} /.test(prose[end])) end++;
const body = prose.slice(start, end);
let failed = false;
const fail = m => { console.error(file + ": " + m); failed = true; };
const banned = [
  [/\bcanary\b(?!\.sh|-manual|-complete)/i, "用 canary 稱呼某一色（角色由 VS 決定，只寫 blue／green）"],
  [/\bstable\b/i, "用 stable 稱呼某一色"],
  [/APP_CANARY_ENABLED/, "app 層 pilot 開關（已停用，3.8）"],
  [/pilot[ -]?(run|名單)/i, "pilot 名單流程（已停用，3.8）"],
  // 權重的兩條要帶「新版那一色」當主詞：階段 2.9 的舊色權重固定 0 是正確的敘述（canary 這個詞上面已經整個擋掉）。
  [/(新版|新色|另一色)[^。|\n]{0,20}(權重|weight)[^。|\n]{0,10}(永遠|一直|固定|維持|保持|一律|始終)[^。|\n]{0,6}0(?![\d.%])/, "新版那一色權重固定 0 的舊規則"],
  [/(永遠|一直|固定|維持|保持|一律|始終)[^。|\n]{0,12}(新版|新色|另一色)[^。|\n]{0,12}(權重|weight)[^。|\n]{0,6}0(?![\d.%])/, "新版那一色權重固定 0 的舊規則"],
  [/(加進|加入)[^。|\n]{0,6}名單/, "pilot 名單流程（已停用，3.8）"],
];
body.forEach((l, i) => {
  for (const [re, why] of banned) if (re.test(l)) fail("第 " + (start + i + 1) + " 行：" + why + " —— " + l.trim());
});
const heads = body.filter(l => /^### /.test(l));
const text = body.join("\n");
if (chapter === "5") {
  for (const [name, re] of [["休息", /休息/], ["階段 1", /階段 1(?![\d.])/], ["階段 2", /階段 2(?![\d.])/], ["階段 2.9", /階段 2\.9/], ["階段 3", /階段 3/]])
    if (!heads.some(h => re.test(h))) fail("第 5 章沒有「" + name + "」的 ### 小節 —— 發布人員走到這個階段時沒有步驟可照。");
} else {
  if (!/git revert/.test(text)) fail("第 8 章的散文沒有 git revert —— 回滾的唯一做法不見了。");
  if (!body.some(l => /kubectl rollout undo/.test(l) && /禁止/.test(l))) fail("第 8 章沒有一行同時寫出 kubectl rollout undo 與「禁止」（理由見 2.2）。");
}
process.exit(failed ? 1 : 0);
'

for chapter in 5 8; do
  check "release-sop chapter $chapter" node -e "$GUIDE_FENCE_JS$SOP_SCRIPT" "$TRACK_A_DOC" "$chapter"
done

# =============================================================================
# [19] 流程圖（canary-manual/blue-green-flow.excalidraw）跟 CANARY-COMPLETE.md 3.4 一致（US-117）
#
# 這個檢查在防什麼：圖是給「不讀 3.4 的人」看的，它壞掉或過期不會有任何症狀 —— JSON 少一個逗號
# 要到有人在 excalidraw.com 開啟才發現；3.4 改了 cookie 名／param／Max-Age／階段名稱而圖沒改，
# 讀圖的人會照舊值操作。期望值全部從 3.4 讀出來（階段表第一欄、yaml 範本的 queryParams 與
# Set-Cookie），讀不到就 FAIL。另要求第 5 章指向這張圖，改檔名才不會留下死連結。
# 圖的版面、箭頭與規則清單的內容不在檢查範圍。
# =============================================================================
echo "== [19] 發布流程圖：合法的 excalidraw JSON，用詞與數值對得上 3.4 =="

FLOW_SCRIPT='
const fs = require("fs"), path = require("path"), y = require("js-yaml");
const [flowFile, docFile] = process.argv.slice(1);
let failed = false;
const fail = m => { console.error(m); failed = true; };
const die = m => { fail(m); process.exit(1); };

let flow;
try { flow = JSON.parse(fs.readFileSync(flowFile, "utf8")); } catch (e) { die(flowFile + ": 讀不到或不是合法 JSON: " + e.message); }
if (!flow || flow.type !== "excalidraw") die(flowFile + ": type 要是 excalidraw，實際: " + JSON.stringify(flow && flow.type));
if (!Array.isArray(flow.elements) || flow.elements.length === 0) die(flowFile + ": elements 是空的。");
const texts = flow.elements.filter(e => e && e.type === "text" && !e.isDeleted).map(e => String(e.text));
const all = texts.join("\n");

const lines = fs.readFileSync(docFile, "utf8").split(/\r?\n/);
const blocks = fenceBlocks(lines);
const fenced = fencedLines(blocks);
const head = (i, re) => !fenced.has(i) && re.test(lines[i]);
const section = prefix => {
  const start = lines.findIndex((l, i) => head(i, /^#{1,3} /) && l.startsWith(prefix));
  if (start < 0) die(docFile + ": 找不到 " + prefix + "標題。");
  let end = start + 1;
  while (end < lines.length && !head(end, prefix.startsWith("## ") ? /^#{1,2} / : /^#{1,3} /)) end++;
  return [start, end];
};
const [s34, e34] = section("### 3.4 ");

// 階段名稱：3.4 階段表的第一欄
const table = lines.slice(s34, e34);
const th = table.findIndex(l => /^\|\s*階段\s*\|/.test(l));
if (th < 0) die(docFile + ": 3.4 找不到以「| 階段 |」開頭的表格。");
const states = [];
for (let i = th + 2; i < table.length && table[i].startsWith("|"); i++) states.push(table[i].split("|")[1].trim());
if (states.length < 5) die(docFile + ": 3.4 的階段表要有五個階段，只讀到: " + states.join("、"));
// 每個階段要有一個文字方塊以它的名稱開頭：只比子字串的話，「休息」在說明文字裡到處都是，整個狀態被刪掉也照過
for (const s of states) {
  if (!texts.some(t => t.split("\n")[0].trim() === s)) fail(flowFile + ": 沒有第一行是「" + s + "」的文字元素（3.4 的階段名稱）。");
}

// param 名與 cookie：3.4 yaml 範本裡的 queryParams 與 Set-Cookie
const params = new Set(), cookies = [];
for (const b of blocks.filter(b => b.start > s34 && b.start < e34 && /^(yaml|yml)$/i.test(b.open.lang))) {
  const body = lines.slice(b.start + 1, b.end).map(l => fenceBody(l, b.open)).join("\n");
  let docs;
  try { docs = y.loadAll(body); } catch (e) { die(docFile + " 第 " + (b.start + 1) + " 行的區塊: YAML 解析失敗: " + e.reason); }
  (function walk(o) {
    if (!o || typeof o !== "object") return;
    for (const [k, v] of Object.entries(o)) {
      if (k === "queryParams") Object.keys(v || {}).forEach(p => params.add(p));
      if (k === "Set-Cookie") cookies.push(String(v));
      walk(v);
    }
  })(docs);
}
if (params.size === 0 || cookies.length === 0) die(docFile + ": 3.4 的 yaml 範本讀不到 queryParams 或 Set-Cookie，無從對照。");
// 要連前面的 ? 一起比：cookie 名 epmm-track= 本身就含 track=，只比 track= 的話 param 整個被改掉也照過
for (const p of params) if (!all.includes("?" + p + "=")) fail(flowFile + ": 圖裡沒有 ?" + p + "=（3.4 的 query 參數）。");
const want = { name: new Set(), "Max-Age": new Set(), SameSite: new Set() };
for (const c of cookies) {
  want.name.add(c.split("=")[0].trim());
  for (const k of ["Max-Age", "SameSite"]) {
    const m = new RegExp(k + "=([A-Za-z0-9]+)").exec(c);
    if (!m) die(docFile + ": 3.4 的 Set-Cookie 沒有 " + k + ": " + c);
    want[k].add(m[1]);
  }
}
for (const n of want.name) if (!all.includes(n)) fail(flowFile + ": 圖裡沒有 cookie 名 " + n + "。");
for (const k of ["Max-Age", "SameSite"]) {
  for (const v of want[k]) if (!all.includes(k + "=" + v)) fail(flowFile + ": 圖裡沒有 " + k + "=" + v + "（3.4 的值）。");
  // 反方向：圖裡不得同時留著別的值
  for (const m of all.matchAll(new RegExp(k + "=([A-Za-z0-9]+)", "g"))) {
    if (!want[k].has(m[1])) fail(flowFile + ": 圖裡寫了 " + m[0] + "，3.4 是 " + [...want[k]].join("／") + "。");
  }
}

// 排空時間在圖上寫成「N 秒」，不帶 Max-Age=，一樣要等於 3.4 的值
for (const m of all.matchAll(/([0-9]+) *秒/g)) {
  if (!want["Max-Age"].has(m[1])) fail(flowFile + ": 圖裡寫了 " + m[0] + "，3.4 的 Max-Age 是 " + [...want["Max-Age"]].join("／") + "。");
}

const [s5, e5] = section("## 5. ");
const link = "](" + path.basename(flowFile) + ")";
const prose = lines.slice(s5, e5).filter((l, i) => !fenced.has(s5 + i)).join("\n").replace(/<!--[\s\S]*?(-->|$)/g, "");
if (!prose.includes(link)) fail(docFile + ": 第 5 章沒有指向 " + path.basename(flowFile) + " 的連結。");
process.exit(failed ? 1 : 0);
'

check "release-flow diagram" node -e "$GUIDE_FENCE_JS$FLOW_SCRIPT" "canary-manual/blue-green-flow.excalidraw" "$TRACK_A_DOC"

# --- 總結 --------------------------------------------------------------------
echo
if [ "$FAIL_COUNT" -eq 0 ]; then
  echo "ALL PASS — $CHECK_COUNT 項檢查全部通過"
  exit 0
else
  echo "FAILED — $CHECK_COUNT 項檢查中有 $FAIL_COUNT 項失敗"
  exit 1
fi
