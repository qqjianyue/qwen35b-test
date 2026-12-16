#!/usr/bin/env bash
# ============================================================
# 02 层子步骤 01：登录检验 + 同步项目
# 对应旧 02_setup_remote.sh 的阶段 1、2
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/remote.sh"
remote_init

pf_sec "1. 登录检验"

pf_line "目标来源：$TARGET_IP_SOURCE"
if [[ -z "$TARGET_IP" ]]; then
  pf_warn "没有可用目标（01 层判定实例未创建）"
  pf_line "真跑需要：先 bash scripts/01_create_instance.sh，或用 --ip 指定已有实例"
  [[ -n "${STALE_IP:-}" ]] && pf_line "注意：secrets 里有残留 IP ${STALE_IP}，按约定不采用（避免 SSH 错目标）"
elif [[ -f "$KEY_PATH" ]]; then
  pf_ok "私钥就绪：$KEY_PATH"
else
  pf_warn "找不到私钥 $KEY_PATH —— 真跑时只能密码登录，脚本无法自动登录"
fi
pf_line "目标：$SSH_TARGET　远端目录：$REMOTE_DIR"

if [[ "$DRY_RUN" == "1" ]]; then
  pf_line "演练模式：不实际连接，不等待重试"
  rssh_check || true
  _dry_note "读远端指纹：hostname; id -un; uptime -p"
else
  SSH_OK=0
  for i in $(seq 1 30); do
    if rssh_check; then SSH_OK=1; break; fi
    printf '\r  已尝试 %d/30 次…' "$i"
    sleep 10
  done
  echo
  if [[ "$SSH_OK" -ne 1 ]]; then
    pf_fail "连不上 SSH —— 检查 cloud-init 是否还在跑、安全组 22 来源 IP 是否匹配"
    step_finish 01 "01_sync_repo" "登录检验与项目同步"
    exit 1
  fi
  pf_ok "SSH 免密登录正常"
  RSOUT="$(rssh 'hostname; id -un; uptime -p' 2>/dev/null || true)"
  [[ -n "$RSOUT" ]] && pf_ok "远端：$(printf '%s' "$RSOUT" | tr '\n' ' ')"
fi

pf_sec "2. 同步项目到远端"
if rsync_project; then
  pf_ok "项目同步完成（$SSH_TARGET:$REMOTE_DIR/）"
else
  pf_fail "项目同步失败"
fi

step_finish 01 "01_sync_repo" "登录检验与项目同步"
