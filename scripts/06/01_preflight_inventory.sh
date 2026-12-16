#!/usr/bin/env bash
# ============================================================
# 06 层子步骤 01：销毁前盘点（只读）
#
# 把「这次会删什么、会留什么、删完大概省多少钱」一次说清楚，并记录系统盘 ID。
# 为什么先记盘 ID：实例删掉以后 DescribeDisks --InstanceId 就查不到了，
# 后续 --release-disk 需要这个 ID 才能精确删除（而不是误删别人的盘）。
#
# 只读：全部 Describe*。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

RELEASE_DISK="${RELEASE_DISK:-0}"
RELEASE_EIP="${RELEASE_EIP:-0}"
CLEANUP="${CLEANUP:-0}"
SNAPSHOT="${SNAPSHOT:-0}"

pf_sec "1. 销毁前盘点"

if [[ "$CLOUD_READY" != "1" ]]; then
  pf_fail "云侧不可用（aliyun CLI / 凭据 / profile）—— 不能安全销毁"
  inst_finish 06_01 "01_preflight_inventory" "销毁前盘点"
  exit 1
fi

STATUS=""
if [[ -z "$INST_IID" ]]; then
  pf_warn "没有实例记录（01 层 plan / secrets / gpu.env 都为空）"
  pf_line "仍可继续：04~06 会按记录里的盘/EIP 做幂等兜底，不会凭空删东西"
else
  STATUS="$(inst_status)"
  if [[ -z "$STATUS" ]]; then
    pf_warn "实例 $INST_IID 已不存在（可能上次已销毁）—— 后续步骤只做遗留兜底"
  else
    inst_overview | sed 's/^/  /'
    inst_list_disks | sed 's/^/  /'
  fi
fi

# ---- 系统盘 ID 落盘给后续步骤 ----
DISK_ID="$(inst_system_disk_id)"
if [[ -n "$DISK_ID" ]]; then
  printf '%s\n' "$DISK_ID" > "${FRAGMENT_DIR:-${TMPDIR:-/tmp}}/06_disk_id.txt"
  pf_ok "系统盘 ID 已记录：$DISK_ID"
else
  pf_line "没有查到随实例挂载的系统盘（可能已释放或实例不存在）"
fi

# ---- 快照 / EIP 现状 ----
SNAP_N="$(az ecs DescribeSnapshots --RegionId "$INST_REGION" --PageSize 100 2>/dev/null \
  | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit
print(len(d.get('Snapshots',{}).get('Snapshot',[])))
" 2>/dev/null || echo '?')"
pf_line "快照：${SNAP_N:-?} 个（06 层默认不删、也不再新打；要回滚盘用 --snapshot）"

if [[ -n "$INST_EIP_ALLOC" ]]; then
  pf_line "EIP ：${INST_EIP_ADDR:-?}（$INST_EIP_ALLOC）"
else
  pf_line "EIP ：记录里没有（可能用的是 NAT 公网 IP）"
fi

pf_sec "1b. 本次计划"
KEEP="VPC/交换机、OSS 里的模型文件"
[[ "$SNAP_N" != "0" ]] && KEEP="已有快照（${SNAP_N:-?} 个）、$KEEP"
[[ "$RELEASE_DISK" != "1" && -n "$DISK_ID" ]] && KEEP="系统盘、$KEEP"
[[ "$RELEASE_EIP"  != "1" && -n "$INST_EIP_ADDR" ]] && KEEP="EIP、$KEEP"
[[ "$CLEANUP"      != "1" ]] && KEEP="安全组/密钥对、$KEEP"

printf '  将删除：实例 %s\n' "${INST_IID:-<无>}"
printf '  将保留：%s\n' "$KEEP"
[[ "$RELEASE_DISK" == "1" ]] && pf_warn "--release-disk：系统盘会一起删除（权重/venv 都会没，确保 OSS 里有模型）"
if [[ "$RELEASE_EIP" == "1" ]]; then
  if [[ -n "$INST_EIP_ADDR" ]]; then
    printf '  将删除：EIP %s（下次要重新申请，IP 会变）\n' "$INST_EIP_ADDR"
  else
    pf_line "--release-eip：记录里没有 EIP，无事可做（06/06 会按 AllocationId 兜底）"
  fi
fi
[[ "$CLEANUP" == "1" ]] && printf '  将删除：本项目建的安全组 / 密钥对（账号原有资源不动）\n'
[[ "$SNAPSHOT" == "1" ]] && pf_line "将新增：销毁前打一份系统盘快照（等它 accomplish 后才删盘）"
[[ "$SNAPSHOT" != "1" ]] && pf_line "快照：本次不打新的（默认关闭；要回滚盘就加 --snapshot）"
if [[ "$RELEASE_DISK" != "1" && -n "$DISK_ID" ]]; then
  pf_line "提醒：保留的系统盘仍按量计费（100GiB ESSD PL1 约 ¥0.35/h），要用 --release-disk 才彻底停费"
fi

inst_finish 06_01 "01_preflight_inventory" "销毁前盘点"
