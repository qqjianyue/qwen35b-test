#!/usr/bin/env bash
# ============================================================
# 05 层子步骤 01：维护体检（只读）
#
# 一次看清四件事：
#   1. 实例状态与计费方式（Running/Stopped、按量/抢占）
#   2. 公网入口（EIP / NAT 公网 IP，带宽与计费类型）
#   3. 服务健康（仅 Running 时）：/health、vllm 进程、GPU、/data 磁盘、负载
#   4. 下一步该做什么（stop / start / snapshot / destroy）
#
# 只读：只调 Describe* 与 SSH 只读命令，不改任何资源。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

SERVICE_PORT="${ALIYUN_API_PORT:-8000}"
STATUS=""

pf_sec "1. 实例与计费方式"
if [[ "$CLOUD_READY" != "1" ]]; then
  pf_fail "云侧不可用（aliyun CLI / 凭据 / profile 其中之一）—— 只能看本地记录"
  pf_line "本地记录：plan=${INST_PLAN_FILE}  env=${INST_ENV_FILE}"
elif [[ -z "$INST_IID" ]]; then
  pf_warn "没有实例记录（01 层 plan 与 secrets 都为空）"
  pf_line "先建实例：bash scripts/01_create_instance.sh"
else
  STATUS="$(inst_status)"
  if [[ -z "$STATUS" ]]; then
    pf_warn "实例 $INST_IID 查不到（可能已销毁）—— 建议跑 06 层核对遗留资源"
    pf_line "核对：bash scripts/06_destroy_instance.sh --dry-run"
  else
    inst_overview | sed 's/^/     /' | sed 's/^     /  /'
    case "$STATUS" in
      Running) pf_ok "实例运行中：$INST_REGION / $INST_IID（按秒计费）" ;;
      Stopped) pf_warn "实例已停止：计算费停，云盘与 EIP 仍在计费" ;;
      *)       pf_warn "实例处于过渡状态：$STATUS（等它稳定再看）" ;;
    esac
  fi
fi

pf_sec "2. 公网入口"
if [[ "$CLOUD_READY" == "1" && -n "$INST_IID" && -n "$STATUS" ]]; then
  CUR_IP="$(inst_public_ip)"
  if [[ -n "$CUR_IP" ]]; then
    pf_ok "当前公网 IP：$CUR_IP"
  else
    pf_warn "实例没有公网 IP（停止状态或未绑 EIP）—— SSH / API 均不可达"
  fi
  if [[ -n "$INST_EIP_ALLOC" || -n "$INST_EIP_ADDR" ]]; then
    az vpc DescribeEipAddresses --RegionId "$INST_REGION" --PageSize 50 2>/dev/null \
      | "$PY" -c '
import json, sys
alloc, addr = sys.argv[1], sys.argv[2]
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
for e in d.get("EipAddresses", {}).get("EipAddress", []):
    if (alloc and e.get("AllocationId") == alloc) or (addr and e.get("IpAddress") == addr):
        print("      EIP   : %s（%s）%s  %sMbps  %s  绑定=%s" % (
            e.get("IpAddress"), e.get("AllocationId"), e.get("Status"),
            e.get("Bandwidth"), e.get("InternetChargeType"), e.get("InstanceId") or "未绑定"))
        break
else:
    print("      EIP   : 记录里的 %s 已不在账号内（可能已释放）" % (alloc or addr))
' "$INST_EIP_ALLOC" "$INST_EIP_ADDR" 2>/dev/null \
      || pf_warn "读不到 EIP 详情（可能无 vpc:DescribeEipAddresses 权限）"
  else
    pf_line "EIP   : 无（用的是实例自带 NAT 公网 IP，或记录里没有 EIP）"
  fi
else
  pf_line "跳过（没有可查的实例）"
fi

pf_sec "3. 服务健康（远端只读）"
if [[ "$STATUS" == "Running" ]]; then
  REMOTE_CHECK="printf -- '--- health ---\\n'; (curl -sf --max-time 5 http://127.0.0.1:${SERVICE_PORT}/health && echo ' http:OK') || (curl -skf --max-time 5 https://127.0.0.1:${SERVICE_PORT}/health && echo ' https:OK') || echo ' 无响应'; printf -- '--- process ---\\n'; pgrep -af '[v]llm serve' | head -3 || echo ' 没有 vllm 进程'; printf -- '--- gpu ---\\n'; nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv,noheader 2>/dev/null || echo ' 没有 nvidia-smi'; printf -- '--- disk ---\\n'; df -h /data 2>/dev/null | tail -1; printf -- '--- load ---\\n'; uptime; free -g 2>/dev/null | head -2"
  ROUT="$(rssh_capture "$REMOTE_CHECK")" || ROUT=""
  # 脱敏：vllm 命令行里带 --api-key，不能原样进报告/日志
  ROUT="$(printf '%s' "$ROUT" | sed -E 's/(--api-key[ =])[A-Za-z0-9_\-]+/\1***/g')"
  if [[ "$DRY_RUN" == "1" ]]; then
    pf_line "演练：跳过远端体检（不会 SSH）"
  elif [[ -z "$ROUT" ]]; then
    pf_warn "SSH 不通 —— 安全组 22 来源 IP 是否还是当前出口 IP？实例刚启动？"
    pf_line "改安全组：bash scripts/local/aliyun/20_gpu_access.sh $INST_IID up"
  else
    printf '%s\n' "$ROUT" | sed 's/^/  /'
    HEALTH_BLOCK="$(printf '%s\n' "$ROUT" | sed -n '/--- health ---/,/--- process ---/p' | head -3)"
    if printf '%s' "$HEALTH_BLOCK" | grep -q 'http:OK\|https:OK'; then
      pf_ok "服务 /health 正常（端口 $SERVICE_PORT）"
    else
      pf_warn "服务没有响应 —— 看远端 /data/logs/vllm_*.log"
      pf_line "重启服务：ssh 上去跑 bash scripts/server/03_serve.sh awq（或 02 层 --with-model）"
    fi
    DISK_USED="$(printf '%s' "$ROUT" | awk '/% \// {gsub("%","",$5); print $5}' | head -1)"
    if [[ -n "$DISK_USED" ]] && [[ "$DISK_USED" -ge 85 ]] 2>/dev/null; then
      pf_warn "/data 使用率 ${DISK_USED}% —— 可用 --clean-disk 清缓存/旧日志"
    fi
  fi
else
  pf_line "实例不是 Running（${STATUS:-未知}），跳过服务体检"
fi

pf_sec "4. 下一步"
if [[ -z "$STATUS" || "$STATUS" == "Stopped" ]]; then
  pf_line "启动实例        ：bash scripts/05_maintain_instance.sh --start --yes"
else
  pf_line "停止实例（省钱）：bash scripts/05_maintain_instance.sh --stop --yes"
  pf_line "打系统盘快照    ：bash scripts/05_maintain_instance.sh --snapshot --yes"
  pf_line "清理远端缓存    ：bash scripts/05_maintain_instance.sh --clean-disk --yes"
fi
pf_line "盘点计费资源    ：bash scripts/05_maintain_instance.sh --audit"
pf_line "彻底清理环境    ：bash scripts/06_destroy_instance.sh --dry-run"

inst_finish 05_01 "01_status" "维护体检"
