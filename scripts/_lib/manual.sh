#!/usr/bin/env bash
# ============================================================
# 03 层公共库：本地代理与快照的只读探测 + dry-run 演练支持
#
# 03 层定位是「人工体验的准备工作与入口指引」，人工体验本身仍是手工动作。
# 所以这里的封装区分清楚：
#   - 只读探测（proxy_is_up / proxy_health / snapshot_list）在 dry-run 下也不改任何东西，
#     但不能凭空假装探测成功 —— 演练时要如实说明「未探测」。
#   - 有副作用的动作（起/停代理、同步快照、调管理接口、发模型请求）统一走
#     manual_run / proxy_admin，dry-run 时只打印「将执行什么」并返回 0。
#
# 依赖：common.sh、preflight.sh、state.sh
# ============================================================

source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"
source "$ROOT/scripts/_lib/state.sh"

DRY_RUN="${DRY_RUN:-0}"
PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-8001}"
ADMIN_TOKEN="${PROXY_ADMIN_TOKEN:-}"
CONFIG_DIR="${API_CONFIG_DIR:-$ROOT/app/config}"
ENDPOINTS_FILE="${ENDPOINTS_FILE:-$ROOT/secrets/endpoints.env}"
PROXY_PID_FILE="${PROXY_PID_FILE:-$ROOT/results/proxy.pid}"
PROXY_LOG_FILE="${PROXY_LOG_FILE:-$ROOT/results/proxy.log}"

PROXY_BASE="http://${PROXY_HOST}:${PROXY_PORT}"

export DRY_RUN PROXY_HOST PROXY_PORT CONFIG_DIR ENDPOINTS_FILE
export PROXY_PID_FILE PROXY_LOG_FILE PROXY_BASE

# 演练打印
m_note() { pf_line "演练：$1"; }

# 只读探测代理 /health（不修改任何东西）
# 返回 0 = 代理在跑；输出 health 的 JSON
proxy_health() {
  curl -sS --max-time 3 "${PROXY_BASE}/health" 2>/dev/null
}

proxy_is_up() {
  [[ -n "$(proxy_health)" ]]
}

# 调管理接口（带 token）；dry-run 只打印
# $1 = 路径（/admin/reload 等）  $2 = 方法（GET/POST）
proxy_admin() {
  local path="$1" method="${2:-GET}"
  if [[ "$DRY_RUN" == "1" ]]; then
    m_note "curl -X $method ${PROXY_BASE}${path}（带管理 token）"
    return 0
  fi
  local hdr=()
  [[ -n "$ADMIN_TOKEN" ]] && hdr=(-H "X-Admin-Token: $ADMIN_TOKEN")
  curl -sS --max-time 8 -X "$method" "${hdr[@]}" "${PROXY_BASE}${path}" 2>/dev/null
}

# 任意有副作用的本地命令；dry-run 只打印
# 用法：manual_run "说明" cmd args...
manual_run() {
  local desc="$1"; shift
  if [[ "$DRY_RUN" == "1" ]]; then
    m_note "$desc"
    pf_line "     $*"
    return 0
  fi
  "$@"
}

# 快照盘点（只读）：打印 active / offline 数量与文件名
snapshot_list() {
  local n_active=0 n_offline=0 f
  [[ -d "$CONFIG_DIR" ]] || { pf_line "快照目录不存在：$CONFIG_DIR"; return 0; }
  for f in "$CONFIG_DIR"/active-api-*.json; do
    [[ -f "$f" ]] || continue
    n_active=$((n_active + 1))
    pf_line "  active  : $(basename "$f")"
  done
  for f in "$CONFIG_DIR"/offline-api-*.json; do
    [[ -f "$f" ]] || continue
    n_offline=$((n_offline + 1))
    pf_line "  offline : $(basename "$f")"
  done
  SNAPSHOT_ACTIVE_COUNT="$n_active"
  SNAPSHOT_OFFLINE_COUNT="$n_offline"
  export SNAPSHOT_ACTIVE_COUNT SNAPSHOT_OFFLINE_COUNT
  pf_line "合计：active ${n_active} · offline ${n_offline}"
  [[ "$n_active" -gt 0 ]]
}

# 端点配置盘点（只读，不打印 key）
endpoints_status() {
  [[ -f "$ENDPOINTS_FILE" ]] || { pf_warn "端点配置不存在：$ENDPOINTS_FILE"; return 1; }
  load_env_file "$ENDPOINTS_FILE"
  local k
  for k in SELF_BASE_URL SELF_MODEL BAILIAN_BASE_URL BAILIAN_MODEL; do
    if [[ -n "${!k:-}" ]]; then
      pf_ok "$k 已配置：${!k}"
    else
      pf_warn "$k 未配置"
    fi
  done
  for k in SELF_API_KEY BAILIAN_API_KEY; do
    [[ -n "${!k:-}" ]] && pf_ok "$k 已配置（值隐藏）" || pf_warn "$k 未配置（值隐藏）"
  done
}

# 子步骤统一收尾
step_finish() {
  local num="$1" name="$2" label="$3"
  if [[ -n "${FRAGMENT_DIR:-}" ]]; then
    pf_write_fragment "$FRAGMENT_DIR/03_${num}.json" "$name"
  fi
  pf_summary "$label"
}
