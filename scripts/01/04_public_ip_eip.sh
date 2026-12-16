#!/usr/bin/env bash
# ============================================================
# 01 层子步骤 04：公网入口策略
#
# 已有实例（PLAN_NEED_CREATE != 1）：保持不动。只读当前公网入口并记录，
#   绝不申请/绑定/释放 EIP，也不改安全组的公网来源。
# 新实例（PLAN_NEED_CREATE == 1）：
#   默认 —— 实例创建时不分配 NAT 公网 IP，这里申请按流量 200Mbps EIP 并绑定
#   （委托旧 20_gpu_access.sh up，幂等：已有 EIP 会复用）。
#   --use-nat-ip —— 显式回退到 NAT 公网 IP，不申请 EIP。
#
# 防呆：新实例若 EIP 申请失败会明确报错，提示用 20_gpu_access.sh <iid> up 补绑，
# 避免「实例建好了却连不上、又不知道为什么」。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"
source "$ROOT/scripts/_lib/state.sh"

ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
GPU_ENV="${GPU_ENV:-$ROOT/secrets/gpu.env}"
PLAN_FILE="${PLAN_FILE:-$ROOT/results/01-plan.env}"
DRY_RUN="${DRY_RUN:-0}"
USE_NAT_IP="${USE_NAT_IP:-0}"

pf_sec "6. 公网入口 / EIP"

if [[ "${SKIP_EIP:-0}" == "1" ]]; then
  pf_line "已设置 --skip-eip，跳过公网入口检查"
  if [[ -n "${FRAGMENT_DIR:-}" ]]; then pf_write_fragment "$FRAGMENT_DIR/01_04.json" "04_public_ip_eip"; fi
  pf_summary "公网入口"
  exit 0
fi

load_env_file "$ENV_FILE"
REGION="$(state_get "$PLAN_FILE" PLAN_REGION)"
REGION="${REGION:-${ALIYUN_REGION:-cn-hangzhou}}"
IID="$(state_get "$PLAN_FILE" PLAN_INSTANCE_ID)"
NEED_CREATE="$(state_get "$PLAN_FILE" PLAN_NEED_CREATE)"

if [[ -z "$IID" ]]; then
  pf_warn "没有实例 ID，跳过公网入口检查"
  if [[ -n "${FRAGMENT_DIR:-}" ]]; then pf_write_fragment "$FRAGMENT_DIR/01_04.json" "04_public_ip_eip"; fi
  pf_summary "公网入口"
  exit 0
fi

# ---- 只读查询实例当前公网 IP，不修改任何资源 ----
query_public_ip() {
  local info
  [[ -n "${ALIYUN_BIN:-}" ]] || { ALIYUN_BIN="$(resolve_cli 2>/dev/null || true)"; export ALIYUN_BIN; }
  [[ -n "$ALIYUN_BIN" ]] || { printf ''; return 0; }
  info="$(ali_compat ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$IID\"]" 2>&1)" || info=""
  printf '%s' "$info" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print(''); raise SystemExit
xs=d.get('Instances',{}).get('Instance',[])
if not xs:
    print(''); raise SystemExit
ip=xs[0].get('PublicIpAddress') or {}
if isinstance(ip,dict): ip=ip.get('IpAddress')
if isinstance(ip,list): ip=ip[0] if ip else ''
print(ip or '')
" 2>/dev/null || printf ''
}

CUR_IP="$(query_public_ip)"

# ---- 已有实例：保持不动，只读记录 ----
if [[ "$NEED_CREATE" != "1" ]]; then
  pf_line "已有实例（$IID）：公网入口保持不动，不申请/绑定/释放任何 EIP"
  if [[ -n "$CUR_IP" ]]; then
    pf_ok "当前公网入口：$CUR_IP"
    state_set "$ENV_FILE" ALIYUN_PUBLIC_IP "$CUR_IP"
    state_set "$PLAN_FILE" PLAN_PUBLIC_IP "$CUR_IP"
    state_set "$GPU_ENV" GPU_PUBLIC_ADDR "$CUR_IP"
    state_set "$GPU_ENV" GPU_INSTANCE_ID "$IID"
  else
    EIP_ADDR="$(state_get "$GPU_ENV" GPU_EIP_ADDR)"
    if [[ -n "$EIP_ADDR" ]]; then
      pf_ok "当前公网入口（EIP，来自 gpu.env）：$EIP_ADDR"
      state_set "$ENV_FILE" ALIYUN_PUBLIC_IP "$EIP_ADDR"
      state_set "$PLAN_FILE" PLAN_PUBLIC_IP "$EIP_ADDR"
      state_set "$GPU_ENV" GPU_PUBLIC_ADDR "$EIP_ADDR"
    else
      pf_warn "实例无公网 IP，gpu.env 里也没有 EIP —— 按约定保持不动，不自动补绑"
      pf_line "如需手工补绑：bash scripts/local/aliyun/20_gpu_access.sh $IID up"
    fi
  fi
  if [[ -n "${FRAGMENT_DIR:-}" ]]; then pf_write_fragment "$FRAGMENT_DIR/01_04.json" "04_public_ip_eip"; fi
  pf_summary "公网入口"
  exit 0
fi

# ---- 新实例：EIP（默认）或 NAT（显式回退）----
if [[ "$DRY_RUN" == "1" ]]; then
  if [[ "$USE_NAT_IP" == "1" ]]; then
    pf_line "dry-run：新实例使用 NAT 公网 IP（--use-nat-ip），不申请 EIP"
  else
    pf_line "dry-run：新实例将申请按流量 200Mbps EIP 并绑定（委托 20_gpu_access.sh up）"
    pf_line "dry-run：实例创建时不分配 NAT 公网 IP，所以此时查不到 IP 是正常的"
  fi
  if [[ -n "${FRAGMENT_DIR:-}" ]]; then pf_write_fragment "$FRAGMENT_DIR/01_04.json" "04_public_ip_eip"; fi
  pf_summary "公网入口"
  exit 0
fi

if [[ "$USE_NAT_IP" == "1" ]]; then
  pf_line "--use-nat-ip：不申请 EIP，等待 NAT 公网 IP 分配"
  if [[ -n "$CUR_IP" ]]; then
    pf_ok "NAT 公网 IP：$CUR_IP"
    state_set "$ENV_FILE" ALIYUN_PUBLIC_IP "$CUR_IP"
    state_set "$PLAN_FILE" PLAN_PUBLIC_IP "$CUR_IP"
    state_set "$GPU_ENV" GPU_PUBLIC_ADDR "$CUR_IP"
  else
    pf_warn "暂时查不到 NAT 公网 IP —— 检查创建时的 InternetMaxBandwidthOut 是否为 0"
  fi
else
  pf_line "新实例默认 EIP：申请/复用按流量 200Mbps EIP 并绑定"
  # 20_gpu_access.sh 幂等：gpu.env 里有可复用 EIP 时直接复用；否则新申请 200Mbps 并绑定；
  # 同时会放行 22（当前出口 IP）并绑定本项目密钥对，一次完成 SSH 入口准备。
  RC=0
  bash "$ROOT/scripts/local/aliyun/20_gpu_access.sh" "$IID" up || RC=$?
  if [[ "$RC" -ne 0 ]]; then
    pf_fail "EIP 申请/绑定失败（rc=$RC）—— 实例已创建但可能没有公网入口"
    pf_line "补绑命令：bash scripts/local/aliyun/20_gpu_access.sh $IID up"
  else
    NEW_IP="$(state_get "$GPU_ENV" GPU_EIP_ADDR)"
    [[ -n "$NEW_IP" ]] || NEW_IP="$(state_get "$GPU_ENV" GPU_PUBLIC_ADDR)"
    if [[ -n "$NEW_IP" ]]; then
      pf_ok "EIP 已绑定：$NEW_IP"
      state_set "$ENV_FILE" ALIYUN_PUBLIC_IP "$NEW_IP"
      # 同步 01 层 plan：02 层以 PLAN_PUBLIC_IP 解析目标，残留旧 IP 会让它 SSH 错机器
      state_set "$PLAN_FILE" PLAN_PUBLIC_IP "$NEW_IP"
      state_set "$GPU_ENV" GPU_PUBLIC_ADDR "$NEW_IP"
      state_set "$GPU_ENV" GPU_INSTANCE_ID "$IID"
      state_set "$GPU_ENV" GPU_INSTANCE_TYPE "$(state_get "$PLAN_FILE" PLAN_INSTANCE_TYPE)"
      state_set "$GPU_ENV" GPU_ZONE "$(state_get "$PLAN_FILE" PLAN_ZONE)"
    else
      pf_warn "EIP 流程结束，但 gpu.env 里没有 GPU_EIP_ADDR / GPU_PUBLIC_ADDR"
      pf_line "检查：bash scripts/local/aliyun/20_gpu_access.sh status"
    fi
  fi
fi

pf_line "提醒：EIP 的释放/保留会在 05 停止 / 06 销毁层询问；这里只记录归属。"
if [[ -n "${FRAGMENT_DIR:-}" ]]; then
  pf_write_fragment "$FRAGMENT_DIR/01_04.json" "04_public_ip_eip"
fi
pf_summary "公网入口"
