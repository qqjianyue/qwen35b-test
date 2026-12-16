#!/usr/bin/env bash
# ============================================================
# 03 层子步骤 01：中间代理生命周期（status / start / check / reload）
#
# 代理是 harness 的固定入口：http://127.0.0.1:8001/v1
# 每 5 分钟扫描 app/config/active-api-{ip}.json，后端 IP 变了自动切换。
#
# 重要：绝不误动已经在跑的代理。
#   status —— 只读探测 /health
#   start  —— 已在跑则跳过；没在跑才后台启动并写 pid/log
#   check  —— 起完后的健康检查（start 会自动带上）
#   reload —— 调 /admin/reload 立即重载配置
# 默认 status；受 --proxy-cmd 控制。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/manual.sh"

PROXY_CMD="${PROXY_CMD:-status}"

pf_sec "1. 中间代理（固定入口 ${PROXY_BASE}/v1）"
pf_line "命令：$PROXY_CMD　配置目录：$CONFIG_DIR"
[[ -n "$ADMIN_TOKEN" ]] && pf_line "管理接口鉴权：已启用（token 隐藏）" || pf_line "管理接口鉴权：未启用"

# ---- 只读探测当前状态 ----
if proxy_is_up; then
  pf_ok "代理已在运行（/health 有响应），不会重启或停止它"
  HEALTH="$(proxy_health)"
  if [[ -n "$HEALTH" ]]; then
    "$PY" -c "
import json,sys
try:
    d=json.loads(sys.argv[1])
    t=d.get('target') or {}
    print('     target =', t.get('base_url') or t.get('ip') or '?', '| status =', d.get('status','?'))
except Exception:
    pass
" "$HEALTH" 2>/dev/null || true
  fi
  PROXY_RUNNING=1
else
  pf_warn "代理当前未运行（/health 无响应）"
  PROXY_RUNNING=0
fi

case "$PROXY_CMD" in
  status)
    pf_line "status：只做只读探测，不启动/不停止"
    ;;
  start|check)
    if [[ "$PROXY_RUNNING" == "1" ]]; then
      pf_ok "已在运行，跳过启动（幂等）"
    elif [[ "$DRY_RUN" == "1" ]]; then
      m_note "后台启动：python app/api_proxy.py --host $PROXY_HOST --port $PROXY_PORT --config-dir $CONFIG_DIR"
      m_note "写 pid → $PROXY_PID_FILE，日志 → $PROXY_LOG_FILE"
      m_note "轮询 /health 直到有响应（最多 20 次 × 0.5s）"
      pf_line "演练：不启动进程、不写 pid/log"
    else
      mkdir -p "$(dirname "$PROXY_PID_FILE")" "$(dirname "$PROXY_LOG_FILE")"
      pf_line "后台启动代理……"
      nohup "$PY" "$ROOT/app/api_proxy.py" \
        --host "$PROXY_HOST" --port "$PROXY_PORT" --config-dir "$CONFIG_DIR" \
        > "$PROXY_LOG_FILE" 2>&1 &
      echo $! > "$PROXY_PID_FILE"
      for i in $(seq 1 20); do
        proxy_is_up && break
        sleep 0.5
      done
      if proxy_is_up; then
        pf_ok "代理已启动（pid $(cat "$PROXY_PID_FILE")，日志 $PROXY_LOG_FILE）"
      else
        pf_fail "代理启动后 /health 仍无响应 —— 看 $PROXY_LOG_FILE"
      fi
    fi
    ;;
  reload)
    if [[ "$PROXY_RUNNING" != "1" ]]; then
      pf_warn "代理未运行，无法 reload（先用 --proxy-cmd start）"
    else
      pf_line "触发配置重载"
      if proxy_admin "/admin/reload" POST; then
        pf_ok "reload 已调用（返回体略）"
      else
        pf_fail "reload 调用失败"
      fi
    fi
    ;;
  *) pf_fail "未知 --proxy-cmd：$PROXY_CMD" ;;
esac

# 常用入口提示
pf_line "文档：${PROXY_BASE}/docs　OpenAPI：${PROXY_BASE}/openapi.json"
pf_line "手工重载：curl -X POST ${PROXY_BASE}/admin/reload"

step_finish 01 "01_start_proxy" "代理生命周期"
