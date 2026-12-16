#!/usr/bin/env bash
# ============================================================
# 02 层子步骤 03：远端环境体检（硬件指纹）
# 对应旧 02_setup_remote.sh 的阶段 5
# 受 CHECK_ONLY / NO_BOOTSTRAP / SKIP_VERIFY 控制
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/remote.sh"
remote_init

CHECK_ONLY="${CHECK_ONLY:-0}"
NO_BOOTSTRAP="${NO_BOOTSTRAP:-0}"
SKIP_VERIFY="${SKIP_VERIFY:-0}"

pf_sec "5. 远端环境体检（硬件指纹）"
if [[ "$CHECK_ONLY" == "1" || "$NO_BOOTSTRAP" == "1" || "$SKIP_VERIFY" == "1" ]]; then
  pf_line "按参数跳过环境体检（--check-only / --no-bootstrap / --skip-verify）"
elif rssh "cd '$REMOTE_DIR' && bash scripts/server/01_verify_env.sh"; then
  pf_ok "体检完成，报告在远端 /data/reports/ 下"
else
  pf_warn "verify_env 返回非零，但报告通常已生成"
fi

step_finish 03 "03_verify_env" "环境体检"
