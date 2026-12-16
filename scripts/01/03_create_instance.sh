#!/usr/bin/env bash
# ============================================================
# 01 层子步骤 03：真正创建 ECS（委托旧 01_create_instance.sh）
# 已存在实例时跳过；dry-run 只做 CLI 本地参数校验。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"
source "$ROOT/scripts/_lib/state.sh"

ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
PLAN_FILE="${PLAN_FILE:-$ROOT/results/01-plan.env}"
RUN_DIR="${RUN_DIR:-$ROOT/results}"
DRY_RUN="${DRY_RUN:-0}"
POSTPAID="${POSTPAID:-0}"
USE_NAT_IP="${USE_NAT_IP:-0}"

pf_sec "5. 创建 ECS 实例"

NEED_CREATE="$(state_get "$PLAN_FILE" PLAN_NEED_CREATE)"
if [[ "$NEED_CREATE" != "1" ]]; then
  IID="$(state_get "$PLAN_FILE" PLAN_INSTANCE_ID)"
  pf_line "实例已存在（$IID），跳过创建"
  if [[ -n "${FRAGMENT_DIR:-}" ]]; then pf_write_fragment "$FRAGMENT_DIR/01_03.json" "03_create_instance"; fi
  pf_summary "创建实例"
  exit 0
fi

mkdir -p "$RUN_DIR"
OVERLAY="$RUN_DIR/01-aliyun.overlay.env"
cp "$ENV_FILE" "$OVERLAY"
chmod 600 "$OVERLAY"

state_set "$OVERLAY" ALIYUN_REGION "$(state_get "$PLAN_FILE" PLAN_REGION)"
state_set "$OVERLAY" ALIYUN_ZONE "$(state_get "$PLAN_FILE" PLAN_ZONE)"
state_set "$OVERLAY" ALIYUN_INSTANCE_TYPE "$(state_get "$PLAN_FILE" PLAN_INSTANCE_TYPE)"
state_set "$OVERLAY" ALIYUN_SYSTEM_DISK_SIZE "100"
# 交换机跟着 00 层选中的可用区走：为空时旧脚本按 ALIYUN_ZONE 自建交换机
state_set "$OVERLAY" ALIYUN_VSWITCH_ID "$(state_get "$PLAN_FILE" PLAN_VSWITCH_ID)"
state_set "$OVERLAY" ALIYUN_SSH_SOURCE_CIDR "$(state_get "$PLAN_FILE" PLAN_SSH_CIDR)"
state_set "$OVERLAY" ALIYUN_SSH_KEY_PATH "$(state_get "$PLAN_FILE" PLAN_SSH_KEY_PATH)"
PUB="$(state_get "$PLAN_FILE" PLAN_PUBLIC_KEY)"
[[ -n "$PUB" ]] && state_set "$OVERLAY" ALIYUN_PUBLIC_KEY "$PUB"

# 公网策略：默认让新实例不分配 NAT 公网 IP，公网入口交给 01/04 的 EIP。
# InternetMaxBandwidthOut=0 时阿里云不会分配公网 IP；旧脚本的就绪循环也要
# 允许「Running 即完成」，否则会白等公网 IP。显式 --use-nat-ip 时保留原行为。
if [[ "$USE_NAT_IP" == "1" ]]; then
  pf_line "公网策略：--use-nat-ip —— 新实例分配 NAT 公网 IP（带宽沿用配置，默认 30Mbps）"
  state_set "$OVERLAY" ALIYUN_WAIT_FOR_PUBLIC_IP "1"
else
  pf_line "公网策略：默认 EIP —— 新实例不分配 NAT 公网 IP（带宽 0），由 01/04 申请按流量 200Mbps EIP"
  state_set "$OVERLAY" ALIYUN_INTERNET_MAX_BANDWIDTH_OUT "0"
  state_set "$OVERLAY" ALIYUN_WAIT_FOR_PUBLIC_IP "0"
  state_set "$OVERLAY" ALIYUN_PUBLIC_IP ""
fi

pf_line "规格：$(state_get "$PLAN_FILE" PLAN_INSTANCE_TYPE)"
pf_line "可用区：$(state_get "$PLAN_FILE" PLAN_ZONE)"
OVERLAY_VSW="$(state_get "$PLAN_FILE" PLAN_VSWITCH_ID)"
if [[ -n "$OVERLAY_VSW" ]]; then
  pf_line "交换机：$OVERLAY_VSW（复用）"
else
  pf_line "交换机：由旧脚本在可用区 $(state_get "$PLAN_FILE" PLAN_ZONE) 自建"
fi
pf_line "系统盘：100 GiB cloud_essd PL1"
pf_line "旧创建脚本读取临时 overlay：$OVERLAY（含凭据，权限 600）"

ARGS=()
[[ "$DRY_RUN" == "1" ]] && ARGS+=(--dry-run)
[[ "$POSTPAID" == "1" ]] && ARGS+=(--postpaid)

RC=0
ENV_FILE="$OVERLAY" bash "$ROOT/scripts/local/aliyun/01_create_instance.sh" "${ARGS[@]}" || RC=$?
if [[ "$RC" -ne 0 ]]; then
  pf_fail "旧创建脚本返回 $RC，实例未确认创建成功"
else
  if [[ "$DRY_RUN" == "1" ]]; then
    pf_ok "dry-run 参数校验通过，没有创建资源"
  else
    pf_ok "创建流程执行完成"
    for key in ALIYUN_INSTANCE_ID ALIYUN_PUBLIC_IP ALIYUN_VPC_ID ALIYUN_VSWITCH_ID \
               ALIYUN_SECURITY_GROUP_ID ALIYUN_KEY_PAIR_NAME ALIYUN_SYSTEM_DISK_ID \
               ALIYUN_ZONE ALIYUN_INSTANCE_TYPE ALIYUN_SSH_SOURCE_CIDR \
               ALIYUN_SSH_KEY_PATH ALIYUN_PUBLIC_KEY; do
      val="$(state_get "$OVERLAY" "$key")"
      [[ -n "$val" ]] && state_set "$ENV_FILE" "$key" "$val"
    done
    IID="$(state_get "$ENV_FILE" ALIYUN_INSTANCE_ID)"
    IP="$(state_get "$ENV_FILE" ALIYUN_PUBLIC_IP)"
    state_set "$PLAN_FILE" PLAN_INSTANCE_ID "$IID"
    state_set "$PLAN_FILE" PLAN_PUBLIC_IP "$IP"
    pf_ok "状态已回填 secrets/aliyun.env：实例 $IID，公网 IP ${IP:-（暂无）}"
  fi
fi

if [[ -n "${FRAGMENT_DIR:-}" ]]; then
  pf_write_fragment "$FRAGMENT_DIR/01_03.json" "03_create_instance"
fi
pf_summary "创建实例"
[[ "$RC" -eq 0 ]]
