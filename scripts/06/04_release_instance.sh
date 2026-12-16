#!/usr/bin/env bash
# ============================================================
# 06 层子步骤 04：释放实例
#
# DeleteInstance --Force true：运行中的按量/抢占实例必须 Force 才删。
# 系统盘是否跟着走由创建时的 DeleteWithInstance 决定（本项目建实例时关掉了，
# 所以盘默认留下 → 05 步按 --release-disk 决定要不要删）。
# 幂等：实例已不存在直接跳过。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

pf_sec "4. 释放实例"

if [[ -z "$INST_IID" ]]; then
  pf_warn "没有实例 ID —— 没有可释放的实例（只做遗留兜底）"
  inst_finish 06_04 "04_release_instance" "释放实例"
  exit 0
fi

STATUS="$(inst_status)"
if [[ -z "$STATUS" ]]; then
  pf_ok "实例 $INST_IID 已不存在，幂等跳过"
  inst_finish 06_04 "04_release_instance" "释放实例"
  exit 0
fi

pf_line "目标：$INST_IID（$INST_REGION）状态：$STATUS"
if [[ "$DRY_RUN" == "1" ]]; then
  _dry_note "DeleteInstance $INST_IID --Force true"
  pf_line "演练：未实际删除"
  inst_finish 06_04 "04_release_instance" "释放实例"
  exit 0
fi

if OUT="$(az ecs DeleteInstance --RegionId "$INST_REGION" --InstanceId "$INST_IID" --Force true 2>&1)"; then
  pf_ok "DeleteInstance 已受理"
else
  if printf '%s' "$OUT" | grep -qi "NotFound"; then
    pf_ok "实例已不存在（幂等）"
  else
    printf '%s\n' "$OUT" | head -6 | sed 's/^/  /'
    pf_fail "DeleteInstance 失败 —— 到控制台手动释放，或检查 ecs:DeleteInstance 权限"
    inst_finish 06_04 "04_release_instance" "释放实例"
    exit 1
  fi
fi

GONE=0
for n in $(seq 1 12); do
  if [[ -z "$(inst_status)" ]]; then GONE=1; break; fi
  printf '\r  等待实例消失… %d/12' "$n"
  sleep 5
done
[[ "$GONE" == "1" ]] && printf '\r%*s\r' 30 '' && pf_ok "实例已消失" \
  || pf_warn "60s 内还能查到实例（可能正在删除）—— 稍后重跑 06 核对"

inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_ACTION "destroy-instance"
inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_AT "$(date -Is)"
inst_finish 06_04 "04_release_instance" "释放实例"
