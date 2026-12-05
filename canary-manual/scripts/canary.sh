#!/usr/bin/env bash
# =============================================================================
# ⚠ **已被 CANARY-COMPLETE.md 取代**（../CANARY-COMPLETE.md）。
#   內容保留供對照，但發布與關閉流程一律以總集手冊第 5、8 章為準。
#   這支腳本仍假設 stable／canary 名稱，status 在新命名下不可用於發布判斷（它用 app label 查，
#   列得出 -blue／-green，但 config-version 欄已不存在，也不顯示 x-app-track；哪一色是正式色要自己從 VS 權重那段推）。
#
#   - promote / rollback / undo 已停用（執行只會印出原因並 exit 1，不跑任何 kubectl）：
#     promote 與 rollback 都以「canary replicas → 0」收尾，還握著 canary cookie 的人
#     會吃 503 UH 直到 cookie 過期（8.2）；undo 是 8.3 列為絕對不要做的動作
#     （還原 pod template 但不還原固定名稱的 ConfigMap，沒有錯誤訊息）。
#     發布與放量改照第 5 章（改 VS 的規則）、任一階段回滾改照 8.1（git revert）。
#   - deploy / cleanup 行為沒有改，但它們仍假設 US-008 之前的版本化 ConfigMap
#     （pmc-epmmformquery-config-<版本> ＋ config-version annotation）—— 跟現在 track-a 的
#     固定名稱 -blue／-green ＋ config-hash 對不上，不要用；改照第 5 章用 git ＋ apply。
#   - status 是唯讀的（限制見上）。verify 也沒有改，但它從叢集內直接打 Service，而 3.4 的
#     VirtualService 不綁 mesh —— 內部呼叫本來就不套用 cookie 路由，結果不能證明 pilot 路由有效。
#   這個停用由 scripts/validate.sh 的檢查 [15] 擋住被改回去。
# =============================================================================
# ⚠ 這個腳本需要 kubectl 的 patch / scale 權限。
#   （SOP-apply-only.md 也已被取代；只能 kubectl apply 的 CD 照 CANARY-COMPLETE.md 第 5 章。）
# =============================================================================
# Track A 的 canary 操作腳本（不需要 Argo Rollouts）
#
# 用法：
#   ./canary.sh deploy 1.3.0     # 【過時】仍假設版本化 ConfigMap（見腳本開頭橫幅），不要用
#   ./canary.sh status           # 【過時】不要拿來做發布判斷（見腳本開頭橫幅）
#   ./canary.sh verify           # 驗證 cookie 路由（從叢集內打，見腳本開頭橫幅）
#   ./canary.sh promote          # 【已停用】改照 CANARY-COMPLETE.md 第 5 章
#   ./canary.sh rollback         # 【已停用】改照 CANARY-COMPLETE.md 8.1
#   ./canary.sh undo             # 【已停用】改照 CANARY-COMPLETE.md 8.1（git revert）
#   ./canary.sh cleanup          # 【過時】仍假設版本化 ConfigMap（見腳本開頭橫幅），不要用
#
# 【以下是 US-008 之前的設計，留作對照】ConfigMap 是版本化的，所以 deploy 和 promote 都會同時處理三個地方：
#   1. container image tag
#   2. volumes[0].configMap.name
#   3. pod template annotation config-version
# 少改任何一個，都會出現「新版程式配舊版設定」的問題。
# =============================================================================
set -euo pipefail

NS="${NS:-ea-pmc}"
APP="pmc-epmmformquerygui"
STABLE="${APP}-stable"
CANARY="${APP}-canary"
CONTAINER="app"
CM_PREFIX="pmc-epmmformquery-config"
REGISTRY="${REGISTRY:-your-registry}"
CTX_PATH="/gui_epmmFormQuery"
KEEP_CONFIGMAPS="${KEEP_CONFIGMAPS:-3}"

die() { echo "ERROR: $*" >&2; exit 1; }

get_image() {
  kubectl -n "$NS" get deploy "$1" \
    -o jsonpath="{.spec.template.spec.containers[?(@.name=='${CONTAINER}')].image}" 2>/dev/null || echo ""
}

get_config() {
  kubectl -n "$NS" get deploy "$1" \
    -o jsonpath='{.spec.template.spec.volumes[0].configMap.name}' 2>/dev/null || echo ""
}

# 一次改掉 image + configMap 引用 + annotation
patch_deploy() {
  local deploy="$1" ver="$2"
  kubectl -n "$NS" patch deploy "$deploy" --type=json -p="[
    {\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/image\",
     \"value\":\"${REGISTRY}/${APP}:${ver}\"},
    {\"op\":\"replace\",\"path\":\"/spec/template/spec/volumes/0/configMap/name\",
     \"value\":\"${CM_PREFIX}-${ver}\"},
    {\"op\":\"replace\",\"path\":\"/spec/template/metadata/annotations/config-version\",
     \"value\":\"${ver}\"}
  ]"
}

cmd_deploy() {
  local ver="${1:-}"
  [ -n "$ver" ] || die "用法: $0 deploy <version>   例如: $0 deploy 1.3.0"

  # 前置檢查：ConfigMap 一定要先存在
  kubectl -n "$NS" get cm "${CM_PREFIX}-${ver}" >/dev/null 2>&1 \
    || die "ConfigMap ${CM_PREFIX}-${ver} 不存在。請先建立它（見 track-a/release/10-configmap-*.yaml）"

  echo "==> 目前 stable : $(get_image "$STABLE")  /  $(get_config "$STABLE")"
  echo "==> 部署到 canary: ${REGISTRY}/${APP}:${ver}  /  ${CM_PREFIX}-${ver}"
  echo ""

  patch_deploy "$CANARY" "$ver"
  kubectl -n "$NS" scale "deploy/${CANARY}" --replicas=1
  kubectl -n "$NS" rollout status "deploy/${CANARY}" --timeout=10m

  echo ""
  echo "canary 已就緒。正式流量仍 100% 在 stable，未受任何影響。"
  echo "下一步：執行 '$0 verify' 確認 cookie 路由，再把 pilot-run-guide.md 發給驗證人員。"
}

cmd_status() {
  echo "=== Deployment（image 與 ConfigMap 要成對）==="
  kubectl -n "$NS" get deploy -l "app=${APP}" -o custom-columns=\
'NAME:.metadata.name,READY:.status.readyReplicas,DESIRED:.spec.replicas,IMAGE:.spec.template.spec.containers[0].image,CONFIG:.spec.template.spec.volumes[0].configMap.name'
  echo ""
  echo "=== Pod ==="
  kubectl -n "$NS" get pods -l "app=${APP}" -L version
  echo ""
  echo "=== VirtualService 權重（正式流量分配）==="
  kubectl -n "$NS" get virtualservice app-routing \
    -o jsonpath='{range .spec.http[*]}{.name}{"\t"}{range .route[*]}{.destination.subset}{"="}{.weight}{" "}{end}{"\n"}{end}' 2>/dev/null || true
  echo ""
  echo "=== ConfigMap 版本 ==="
  kubectl -n "$NS" get cm -l "app=${APP}" \
    --sort-by=.metadata.creationTimestamp \
    -o custom-columns='NAME:.metadata.name,VERSION:.metadata.labels.config-version,AGE:.metadata.creationTimestamp'
}

cmd_verify() {
  local pod="canary-verify-$$"
  echo "=== 驗證 cookie 路由 ==="
  kubectl -n "$NS" run "$pod" --rm -i --restart=Never --image=curlimages/curl:8.5.0 --quiet -- sh -c "
    echo '--- 不帶 cookie（應該回 stable）---'
    curl -sS -o /dev/null -D - \
      http://${APP}-svc.${NS}:8080${CTX_PATH}/actuator/health | grep -i x-app-track || echo '  (沒有 x-app-track header)'
    echo '--- 帶 cookie（應該回 canary）---'
    curl -sS -o /dev/null -D - -H 'Cookie: canary=always' \
      http://${APP}-svc.${NS}:8080${CTX_PATH}/actuator/health | grep -i x-app-track || echo '  (沒有 x-app-track header)'
  " 2>/dev/null || true

  echo ""
  echo "兩次都是 stable、或完全沒有 header 的話，最可能的原因："
  echo "  1. 這個指令本身就是從叢集內打的：3.4 的 VirtualService 不綁 mesh，內部呼叫不套用 cookie 路由 ——"
  echo "     兩次都是 stable 不代表分軌壞了；改照 CANARY-COMPLETE.md 6.1 從 gateway 外面測"
  echo "  2. Service 的 port 沒有 name: http / appProtocol: http（L7 功能沒啟用）"
  echo "  3. cookie 規則沒有放在 VirtualService 的 match 最前面"
}

# --- 已停用的三個指令（US-107）-------------------------------------------------
# 原本的實作以 kubectl patch／scale／rollout undo 直接改叢集，三條都會造成
# CANARY-COMPLETE.md 8.2／8.3 描述的事故，所以本體只剩「印原因 → exit 1」。
# 原始實作在 git 歷史裡（US-107 之前的 commit），要對照時去那裡看，不要貼回來 ——
# scripts/validate.sh 檢查 [15] 會擋：這三個函式（以及它們呼叫的任何函式）裡出現
# kubectl、或任何可執行行出現 rollout undo，都會 FAIL。
disabled() {
  echo "這個動作已停用：$1；請照 CANARY-COMPLETE.md $2" >&2
  exit 1
}

cmd_promote() {
  disabled "promote 以 canary replicas=0 收尾，還握著 canary cookie 的人會吃 503 UH 直到 cookie 過期（8.2）；它也還在改版本化 ConfigMap 的名字與 config-version，跟現在的固定名稱 ConfigMap 對不上" \
    "第 5 章（改 VS 分階段放量，階段 3 讓新色成為正式色；兩色 replicas 都不動）"
}

cmd_rollback() {
  disabled "rollback 直接把 canary 縮成 0，還握著 canary cookie 的人會吃 503 UH 直到 cookie 過期（8.2）" \
    "8.1（git revert VS 的階段 commit 回到休息、指向舊正式色；不動 Deployment）"
}

cmd_undo() {
  disabled "undo 會還原 pod template（含舊的 config-hash）卻不還原固定名稱的 ConfigMap，pod 用舊 annotation 掛到新設定、沒有錯誤訊息（8.3 列為絕對不要做）" \
    "8.1（回滾流量）與 8.4（git revert 部署 commit 再 apply）"
}

cmd_cleanup() {
  local in_use total to_delete
  in_use="$(get_config "$STABLE")
$(get_config "$CANARY")"

  echo "=== 目前使用中的 ConfigMap（不會刪）==="
  echo "$in_use" | grep -v '^$' | sed 's/^/  /'
  echo ""

  total=$(kubectl -n "$NS" get cm -l "app=${APP}" --no-headers 2>/dev/null | wc -l)
  echo "共有 ${total} 個 ConfigMap，保留最近 ${KEEP_CONFIGMAPS} 個"

  to_delete=$(kubectl -n "$NS" get cm -l "app=${APP}" \
    --sort-by=.metadata.creationTimestamp -o name 2>/dev/null \
    | head -n -"${KEEP_CONFIGMAPS}" || true)

  [ -n "$to_delete" ] || { echo "沒有需要清理的"; return; }

  echo ""
  echo "=== 準備刪除 ==="
  local safe=""
  for cm in $to_delete; do
    local name="${cm#configmap/}"
    if echo "$in_use" | grep -qx "$name"; then
      echo "  跳過（使用中）: $name"
    else
      echo "  刪除: $name"
      safe="$safe $cm"
    fi
  done

  [ -n "$safe" ] || { echo "沒有可以安全刪除的"; return; }
  echo ""
  read -r -p "輸入 yes 確認刪除: " ans
  [ "$ans" = "yes" ] || { echo "已取消"; exit 0; }
  # shellcheck disable=SC2086
  kubectl -n "$NS" delete $safe
}

case "${1:-}" in
  deploy)   shift; cmd_deploy "$@" ;;
  status)   cmd_status ;;
  verify)   cmd_verify ;;
  promote)  cmd_promote ;;
  rollback) cmd_rollback ;;
  undo)     cmd_undo ;;
  cleanup)  cmd_cleanup ;;
  *)
    # 印出開頭的「用法：」區塊。用標記而不是行號：前面加了橫幅之後，原本的
    # '7,15p' 會印到橫幅中段、看不到【已停用】的標示。
    sed -n '/^# 用法：/,/^#$/p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
