#!/usr/bin/env bash
# ============================================================
# 01 层子步骤 05：模型文件 OSS 中转（默认不调用）
#
# 设计原则：模型下载很贵，必须在服务器启动前完成；已经下载并校验过的
# 直接跳过。本脚本只是旧 10_stage_to_oss.sh 的受控入口，不自动触发。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"

ENABLE_MODEL_TO_OSS="${ENABLE_MODEL_TO_OSS:-0}"
MODEL_TO_OSS_CMD="${MODEL_TO_OSS_CMD:-status}"
DRY_RUN="${DRY_RUN:-0}"

pf_sec "7. 模型文件 OSS 中转（显式触发）"

if [[ "$ENABLE_MODEL_TO_OSS" != "1" ]]; then
  pf_line "未指定 --with-model-to-oss，跳过（默认行为）"
  pf_line "需要时用：bash scripts/01_create_instance.sh --with-model-to-oss --oss-cmd run"
else
  CMD="$MODEL_TO_OSS_CMD"
  if [[ "$DRY_RUN" == "1" && "$CMD" != "plan" && "$CMD" != "status" ]]; then
    pf_warn "dry-run：把 OSS 命令降级为 plan（原命令：$CMD）"
    CMD="plan"
  fi
  pf_line "执行旧中转脚本命令：$CMD"
  RC=0
  bash "$ROOT/scripts/local/aliyun/10_stage_to_oss.sh" "$CMD" || RC=$?
  if [[ "$RC" -ne 0 ]]; then
    pf_fail "OSS 中转脚本返回 $RC"
  else
    pf_ok "OSS 中转命令完成（$CMD）"
  fi
fi

if [[ -n "${FRAGMENT_DIR:-}" ]]; then
  pf_write_fragment "$FRAGMENT_DIR/01_05.json" "05_model_to_oss"
fi
pf_summary "模型 OSS 中转"
