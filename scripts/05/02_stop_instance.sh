#!/usr/bin/env bash
# ============================================================
# 05 层子步骤 02：停止实例（省计算费，保留云盘与数据）
#
# StopInstance 的两种模式：
#   StopCharging（停机不收费）—— 按量付费实例用这个，停下来就不收计算费
#   KeepCharging（停机仍收费）—— 抢占式实例一般只支持这个，停它省不了多少钱
# 抢占式实例建议直接 06 销毁（权重在 OSS/系统盘快照里，重建比停着划算）。
#
# --release-eip：停止后一并解绑并释放 EIP（不再需要公网入口时用；下次启动要重新申请）。
# 默认保留 EIP（闲置费很低，恢复快）。
#
# 幂等：已经 Stopped 直接跳过；实例已不存在则提示走 06。
# 并发：02 层正在跑时拒绝（除非 --force）。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

RELEASE_EIP="${RELEASE_EIP:-0}"

pf_sec "2. 停止实例"

if [[ "$CLOUD_READY" != "1" ]]; then
  pf_fail "云侧不可用（aliyun CLI / 凭据 / profile）"
  inst_finish 05_02 "02_stop_instance" "停止实例"
  exit 1
fi
if [[ -z "$INST_IID" ]]; then
  pf_fail "没有实例 ID —— 先跑 01_create_instance.sh 或加 --instance-id"
  inst_finish 05_02 "02_stop_instance" "停止实例"
  exit 1
fi

inst_require_not_busy || { inst_finish 05_02 "02_stop_instance" "停止实例"; exit 1; }

STATUS="$(inst_status)"
pf_line "目标：$INST_IID（$INST_REGION）当前状态：${STATUS:-查不到}"

if [[ -z "$STATUS" ]]; then
  pf_warn "实例不存在（可能已销毁）—— 没有可停止的对象"
  pf_line "核对遗留资源：bash scripts/06_destroy_instance.sh --dry-run"
  inst_finish 05_02 "02_stop_instance" "停止实例"
  exit 0
fi
if [[ "$STATUS" == "Stopped" ]]; then
  pf_ok "已经是 Stopped，幂等跳过"
  inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_ACTION "stop-skipped"
  inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_AT "$(date -Is)"
  inst_finish 05_02 "02_stop_instance" "停止实例"
  exit 0
fi

# ---- 计费方式决定停机模式 ----
CHARGE=""; SPOT=""
IFS='|' read -r CHARGE SPOT <<< "$(inst_describe 2>/dev/null | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit
xs=d.get('Instances',{}).get('Instance',[])
if xs:
    i=xs[0]
    print('%s|%s' % (i.get('InstanceChargeType',''), i.get('SpotStrategy','') or ''))
" 2>/dev/null)"

STOPPED_MODE="StopCharging"
if [[ "$SPOT" == "Spot"* || "$SPOT" == "SpotAsPriceGo" || "$SPOT" == "SpotWithPriceLimit" ]]; then
  STOPPED_MODE="KeepCharging"
  pf_warn "抢占式实例（$SPOT）：停机通常不支持「停机不收费」，停着仍会少量计费"
  pf_line "更划算：先 --snapshot 备份，再用 06_destroy_instance.sh 销毁，下次重建"
elif [[ -n "$CHARGE" && "$CHARGE" != "PostPaid" ]]; then
  STOPPED_MODE="KeepCharging"
  pf_warn "计费方式 $CHARGE 不是按量付费，停机仍会计费"
fi
pf_line "停机模式：$STOPPED_MODE"

if [[ "$DRY_RUN" == "1" ]]; then
  _dry_note "StopInstance $INST_IID --StoppedMode $STOPPED_MODE"
  _dry_note "轮询状态直到 Stopped（最多 180s）"
  [[ "$RELEASE_EIP" == "1" ]] && _dry_note "解绑并释放 EIP ${INST_EIP_ADDR:-?}（${INST_EIP_ALLOC:-无分配ID}）"
fi

inst_confirm "停止实例 $INST_IID（$STOPPED_MODE）" || {
  pf_line "已取消，未做任何变更"
  inst_finish 05_02 "02_stop_instance" "停止实例"
  exit 0
}

if [[ "$DRY_RUN" != "1" ]]; then
  if ! OUT="$(az ecs StopInstance --RegionId "$INST_REGION" --InstanceId "$INST_IID" \
              --StoppedMode "$STOPPED_MODE" 2>&1)"; then
    if printf '%s' "$OUT" | grep -qi "NotFound"; then
      pf_warn "实例已不存在（StopInstance 返回 NotFound）"
    elif [[ "$STOPPED_MODE" == "StopCharging" ]]; then
      pf_warn "StopCharging 被拒绝，回退 KeepCharging 再试一次"
      az ecs StopInstance --RegionId "$INST_REGION" --InstanceId "$INST_IID" \
         --StoppedMode KeepCharging >/dev/null 2>&1 \
        && pf_ok "已受理（KeepCharging）" || pf_fail "StopInstance 失败：$(printf '%s' "$OUT" | head -3)"
    else
      pf_fail "StopInstance 失败：$(printf '%s' "$OUT" | head -3)"
    fi
  else
    pf_ok "StopInstance 已受理"
  fi

  if inst_wait_status Stopped 36 5; then
    pf_ok "实例已 Stopped"
  else
    pf_warn "180s 内还没到 Stopped（可能仍在停止中）——稍后重跑本步骤即可"
  fi
fi

# ---- EIP 释放（可选）----
if [[ "$RELEASE_EIP" == "1" ]]; then
  pf_sec "2b. 释放 EIP"
  if [[ -z "$INST_EIP_ALLOC" ]]; then
    pf_warn "记录里没有 EIP AllocationId —— 跳过（可能本来就是 NAT 公网 IP）"
  elif [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "UnassociateEipAddress + ReleaseEipAddress（$INST_EIP_ALLOC）"
  else
    az vpc UnassociateEipAddress --RegionId "$INST_REGION" --AllocationId "$INST_EIP_ALLOC" >/dev/null 2>&1 \
      && pf_ok "EIP 已解绑" || pf_line "解绑返回非 0（可能已解绑），继续释放"
    if az vpc ReleaseEipAddress --RegionId "$INST_REGION" --AllocationId "$INST_EIP_ALLOC" >/dev/null 2>&1; then
      pf_ok "EIP 已释放：${INST_EIP_ADDR:-$INST_EIP_ALLOC}"
      inst_state_set "$INST_GPU_ENV" GPU_EIP_ALLOC ""
      inst_state_set "$INST_GPU_ENV" GPU_EIP_ADDR ""
      inst_state_set "$INST_ENV_FILE" ALIYUN_PUBLIC_IP ""
      inst_state_set "$INST_PLAN_FILE" PLAN_PUBLIC_IP ""
      pf_warn "下次启动会重新分配公网 IP —— 03 层要用 --snapshot-cmd sync 重新同步快照"
    else
      pf_fail "EIP 释放失败 —— 控制台「弹性公网 IP」页面手动释放"
    fi
  fi
fi

inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_ACTION "stop"
inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_AT "$(date -Is)"
inst_state_set "$INST_STATE_FILE" MAINTAIN_INSTANCE_ID "$INST_IID"
inst_state_set "$INST_STATE_FILE" MAINTAIN_STOP_MODE "$STOPPED_MODE"
inst_state_set "$INST_PLAN_FILE" PLAN_EXIST_STATUS "Stopped"

pf_line "云盘与 EIP 仍按量计费；数据（权重/venv/证书）都在，--start 可快速恢复"
inst_finish 05_02 "02_stop_instance" "停止实例"
