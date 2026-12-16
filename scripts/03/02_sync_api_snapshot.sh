#!/usr/bin/env bash
# ============================================================
# 03 层子步骤 02：API 快照同步（代理的后端目标来源）
#
# 旧 23_sync_api_snapshot.sh 命令：status（只读）/ sync / fetch / offline / sweep
# 产物：app/config/active-api-{ip}.json 或 offline-api-{ip}.json
#
# 默认 status（只读盘点），不写任何快照。
# 显式 --snapshot-cmd sync|fetch|offline|sweep 才做有副作用的动作，
# 且成功后会调代理 /admin/reload 让新目标立即生效。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/manual.sh"

SNAPSHOT_CMD="${SNAPSHOT_CMD:-status}"
SYNC_SCRIPT="$ROOT/scripts/local/aliyun/23_sync_api_snapshot.sh"

pf_sec "2. API 快照（代理的后端目标来源）"
pf_line "命令：$SNAPSHOT_CMD　目录：$CONFIG_DIR"

pf_line "本地快照盘点："
snapshot_list || true

if [[ ! -f "$SYNC_SCRIPT" ]]; then
  pf_fail "找不到 $SYNC_SCRIPT"
  step_finish 02 "02_sync_api_snapshot" "快照同步"
  exit 1
fi

case "$SNAPSHOT_CMD" in
  status)
    if [[ "$DRY_RUN" == "1" ]]; then
      m_note "bash scripts/local/aliyun/23_sync_api_snapshot.sh status（看本地快照 + 云端实例状态）"
      pf_line "演练：不查云端、不写快照"
    else
      pf_line "查询云端实例状态（只读）"
      bash "$SYNC_SCRIPT" status | sed 's/^/     /' || pf_warn "status 查询返回非零"
    fi
    ;;
  sync|fetch|offline|sweep)
    if [[ "$DRY_RUN" == "1" ]]; then
      m_note "bash scripts/local/aliyun/23_sync_api_snapshot.sh $SNAPSHOT_CMD"
      m_note "若代理在跑，随后 curl -X POST ${PROXY_BASE}/admin/reload 让新目标生效"
      pf_line "演练：不写快照、不调 reload"
    else
      pf_line "执行快照命令：$SNAPSHOT_CMD"
      if bash "$SYNC_SCRIPT" "$SNAPSHOT_CMD" | sed 's/^/     /'; then
        pf_ok "快照命令完成"
        if proxy_is_up; then
          proxy_admin "/admin/reload" POST >/dev/null && pf_ok "已触发代理 reload" || pf_warn "reload 调用失败（代理会 5 分钟内自动重载）"
        else
          pf_line "代理未运行，跳过 reload"
        fi
      else
        pf_fail "快照命令失败：$SNAPSHOT_CMD"
      fi
    fi
    ;;
  *) pf_fail "未知 --snapshot-cmd：$SNAPSHOT_CMD" ;;
esac

if [[ "${SNAPSHOT_ACTIVE_COUNT:-0}" == "0" ]]; then
  pf_line "提示：当前没有 active 快照，代理的 /v1/* 会返回 503 no_active_target"
  pf_line "需要 01 层建实例 + 02 层起服务后，跑 --snapshot-cmd sync 生成"
fi

step_finish 02 "02_sync_api_snapshot" "快照同步"
