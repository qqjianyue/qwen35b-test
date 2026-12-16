#!/usr/bin/env bash
# ============================================================
# 01 层子步骤 01：确定地域/规格/可用区，并判断实例是否已经存在
# 只读：不创建任何资源。决策写入 results/01-plan.env。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"
source "$ROOT/scripts/_lib/state.sh"

ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
GPU_ENV="${GPU_ENV:-$ROOT/secrets/gpu.env}"
SELECTED_ENV="${SELECTED_ENV:-$ROOT/results/preflight-selected.env}"
PLAN_FILE="${PLAN_FILE:-$ROOT/results/01-plan.env}"
DRY_RUN="${DRY_RUN:-0}"
FORCE_CREATE="${FORCE_CREATE:-0}"
INSTANCE_ID_OPT="${INSTANCE_ID_OPT:-}"

load_env_file "$ENV_FILE"
[[ -f "$GPU_ENV" ]] && load_env_file "$GPU_ENV"

REGION="${REGION:-${ALIYUN_REGION:-cn-hangzhou}}"
PLAN_REGION="$REGION"

pf_sec "1. 读取 00 层结果"
if [[ ! -f "$SELECTED_ENV" ]]; then
  pf_fail "缺少 $SELECTED_ENV —— 请先跑 bash scripts/00_preflight.sh"
else
  SEL_TYPE="$(state_get "$SELECTED_ENV" SELECTED_INSTANCE_TYPE)"
  SEL_ZONE="$(state_get "$SELECTED_ENV" SELECTED_ZONE)"
  SEL_PRICE="$(state_get "$SELECTED_ENV" SELECTED_SPOT_PRICE)"
  [[ -n "$SEL_TYPE" ]] && pf_ok "选中规格：$SEL_TYPE（抢占价 ¥${SEL_PRICE:-?}/h）" || pf_fail "选中规格为空"
  [[ -n "$SEL_ZONE" ]] && pf_ok "选中可用区：$SEL_ZONE" || pf_fail "选中可用区为空"
fi

if [[ -z "${ALIYUN_BIN:-}" ]]; then
  ALIYUN_BIN="$(resolve_cli 2>/dev/null || true)"; export ALIYUN_BIN
fi
if load_aliyun_credentials && ensure_cli_profile; then
  pf_ok "阿里云凭据与 CLI profile 就绪"
else
  pf_fail "阿里云凭据不可用"
fi

pf_sec "2. 实例是否已存在"
EXIST_ID="${INSTANCE_ID_OPT:-$(state_get "$ENV_FILE" ALIYUN_INSTANCE_ID)}"
[[ -n "$EXIST_ID" ]] || EXIST_ID="$(state_get "$GPU_ENV" GPU_INSTANCE_ID)"

FOUND_STATUS=""; FOUND_IP=""; FOUND_TYPE=""; FOUND_ZONE=""
if [[ -n "$EXIST_ID" && "$FORCE_CREATE" != "1" && -n "$ALIYUN_BIN" ]]; then
  INFO="$(ali_compat ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$EXIST_ID\"]" 2>&1)" || INFO=""
  IFS=$'\t' read -r FOUND_STATUS FOUND_IP FOUND_TYPE FOUND_ZONE <<< "$(printf '%s' "$INFO" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit
items=d.get('Instances',{}).get('Instance',[])
if not items:
    raise SystemExit
i=items[0]
# 公网 IP 可能在 PublicIpAddress（NAT IP）或 EipAddress（EIP 绑定）里
ip=i.get('PublicIpAddress') or {}
if isinstance(ip,dict): ip=ip.get('IpAddress')
if isinstance(ip,list): ip=ip[0] if ip else ''
if not ip:
    eip=i.get('EipAddress') or {}
    if isinstance(eip,dict): eip=eip.get('IpAddress')
    if isinstance(eip,list): eip=eip[0] if eip else ''
    ip=eip or ''
# ZoneId 在顶层（部分 API 版本落在 Placement 里），都要兼容
zone=i.get('ZoneId') or (i.get('Placement') or {}).get('ZoneId') or ''
# 用 tab 分隔：空字段不会塌陷导致后续字段错位
print('\t'.join([str(i.get('Status','')), str(ip or ''),
                  str(i.get('InstanceType','')), str(zone)]))
" 2>/dev/null)"
fi

if [[ -n "$FOUND_STATUS" && "$FOUND_STATUS" != "Deleted" ]]; then
  PLAN_NEED_CREATE=0
  PLAN_INSTANCE_ID="$EXIST_ID"
  PLAN_EXIST_STATUS="$FOUND_STATUS"
  PLAN_PUBLIC_IP="$FOUND_IP"
  PLAN_INSTANCE_TYPE="${FOUND_TYPE:-${SEL_TYPE:-}}"
  PLAN_ZONE="${FOUND_ZONE:-${SEL_ZONE:-}}"
  pf_ok "实例已存在：$EXIST_ID（状态 $FOUND_STATUS，规格 ${FOUND_TYPE:-?}，可用区 ${FOUND_ZONE:-?}）"
  [[ -n "$FOUND_IP" ]] && pf_ok "公网 IP：$FOUND_IP" || pf_warn "实例暂无公网 IP，01/04 会检查 EIP"
  pf_line "按约定跳过创建；如需强制新建，显式传 --force-create"
else
  PLAN_NEED_CREATE=1
  PLAN_INSTANCE_ID=""
  PLAN_EXIST_STATUS=""
  PLAN_PUBLIC_IP=""
  PLAN_INSTANCE_TYPE="${SEL_TYPE:-${ALIYUN_INSTANCE_TYPE:-}}"
  PLAN_ZONE="${SEL_ZONE:-${ALIYUN_ZONE:-}}"
  if [[ "$FORCE_CREATE" == "1" ]]; then
    pf_warn "已设置 --force-create：忽略已有实例 ID，准备新建"
  else
    pf_ok "没有可用实例，准备新建"
  fi
fi

pf_sec "3. 交换机可用区匹配"
# 原则：00 层按价格/库存选出的可用区优先，交换机要跟着可用区走，而不是反过来。
# 旧脚本只在 ALIYUN_VSWITCH_ID 为空时才会按 ALIYUN_ZONE 自建交换机，
# 所以在选中区没有可用交换机时，PLAN_VSWITCH_ID 置空、由 01/03 传给 overlay。
PLAN_VSWITCH_ID=""
if [[ -n "${ALIYUN_VSWITCH_ID:-}" && -n "$ALIYUN_BIN" ]]; then
  VSW_JSON="$(ali_compat ecs DescribeVSwitches --RegionId "$REGION" --VSwitchId "$ALIYUN_VSWITCH_ID" 2>&1)" || VSW_JSON=""
  VSW_ZONE="$(printf '%s' "$VSW_JSON" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    xs=d.get('VSwitches',{}).get('VSwitch',[])
    print(xs[0].get('ZoneId','') if xs else '')
except Exception:
    print('')
" 2>/dev/null)"
  if [[ "$VSW_ZONE" == "$PLAN_ZONE" ]]; then
    PLAN_VSWITCH_ID="$ALIYUN_VSWITCH_ID"
    pf_ok "交换机可用区一致：$VSW_ZONE（复用 $PLAN_VSWITCH_ID）"
  elif [[ -n "$VSW_ZONE" ]]; then
    pf_warn "配置里的交换机 $ALIYUN_VSWITCH_ID 在 $VSW_ZONE，但选中可用区是 $PLAN_ZONE"
    # 找同 VPC、目标可用区下已有的交换机
    VPC_ID_FOR_QUERY="${ALIYUN_VPC_ID:-}"
    CAND_JSON="$(ali_compat ecs DescribeVSwitches --RegionId "$REGION" \
                 --VpcId "$VPC_ID_FOR_QUERY" --ZoneId "$PLAN_ZONE" --PageSize 50 2>&1)" || CAND_JSON=""
    PLAN_VSWITCH_ID="$(printf '%s' "$CAND_JSON" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    xs=d.get('VSwitches',{}).get('VSwitch',[])
    print(xs[0].get('VSwitchId','') if xs else '')
except Exception:
    print('')
" 2>/dev/null)"
    if [[ -n "$PLAN_VSWITCH_ID" ]]; then
      pf_ok "已找到 $PLAN_ZONE 的交换机：$PLAN_VSWITCH_ID（复用）"
    else
      pf_warn "$PLAN_ZONE 下没有交换机，将让旧创建脚本在该区自建一个"
      pf_line "  旧脚本会在 VPC ${VPC_ID_FOR_QUERY:-（默认）} 内挑空闲 /24 子网并 CreateVSwitch"
    fi
  else
    pf_warn "查不到交换机 $ALIYUN_VSWITCH_ID 的可用区，改为让旧脚本按 $PLAN_ZONE 自建"
  fi
else
  pf_line "未指定交换机，旧脚本会按 $PLAN_ZONE 自建"
fi

state_set "$PLAN_FILE" PLAN_REGION "$PLAN_REGION"
state_set "$PLAN_FILE" PLAN_NEED_CREATE "$PLAN_NEED_CREATE"
state_set "$PLAN_FILE" PLAN_INSTANCE_TYPE "$PLAN_INSTANCE_TYPE"
state_set "$PLAN_FILE" PLAN_ZONE "$PLAN_ZONE"
state_set "$PLAN_FILE" PLAN_INSTANCE_ID "$PLAN_INSTANCE_ID"
state_set "$PLAN_FILE" PLAN_EXIST_STATUS "$PLAN_EXIST_STATUS"
state_set "$PLAN_FILE" PLAN_PUBLIC_IP "$PLAN_PUBLIC_IP"
state_set "$PLAN_FILE" PLAN_VSWITCH_ID "$PLAN_VSWITCH_ID"
pf_line "决策已写入 $PLAN_FILE（PLAN_VSWITCH_ID=${PLAN_VSWITCH_ID:-<空，将自建>}）"
[[ "$DRY_RUN" == "1" ]] && pf_line "dry-run：只做判断，不创建资源"

if [[ -n "${FRAGMENT_DIR:-}" ]]; then
  pf_write_fragment "$FRAGMENT_DIR/01_01.json" "01_setup_network"
fi
pf_summary "实例状态判断"
