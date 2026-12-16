#!/usr/bin/env bash
# ============================================================
# 06 层子步骤 07：核对「真的删干净了」并收尾本地状态
#
# 核对项：
#   - 实例：DescribeInstances 查不到
#   - 系统盘：--release-disk 时查不到；否则应能查到（保留，可复用）
#   - EIP：--release-eip 时查不到
#   - 顺带列出仍在计费的遗留（未挂载盘 / 快照 / 闲置 EIP）供人工判断
#
# 收尾（只在实例确认消失后、且非演练时执行）：
#   清 secrets/aliyun.env、gpu.env 里的实例/公网记录，
#   把 01 层 plan 置回「需要创建」，避免后续 02/03 拿旧 IP 去连。
#   同时写 results/06-destroy.env 作为销毁记录。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

pf_sec "7. 核对与收尾"

INST_LEFT=1
if [[ "$DRY_RUN" == "1" ]]; then
  INST_LEFT=0
  pf_line "演练：跳过删除结果核对（什么都没删，本来就应该还在）"
  pf_line "真跑会核对：实例消失 / --release-disk 时盘消失 / --release-eip 时 EIP 消失"
elif [[ -n "$INST_IID" ]]; then
  if [[ -z "$(inst_status)" ]]; then
    INST_LEFT=0
    pf_ok "实例已删除：$INST_IID"
  else
    pf_fail "实例仍存在：$INST_IID（状态 $(inst_status)）—— 销毁没有完成"
  fi
else
  INST_LEFT=0
  pf_line "没有实例记录，视为已删除"
fi

DISK_ID="$(cat "${FRAGMENT_DIR:-}/06_disk_id.txt" 2>/dev/null || true)"
if [[ -n "$DISK_ID" && "$DRY_RUN" != "1" ]]; then
  D_JSON="$(az ecs DescribeDisks --RegionId "$INST_REGION" --DiskIds "[\"$DISK_ID\"]" 2>/dev/null || true)"
  D_N="$(printf '%s' "$D_JSON" | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit
print(len(d.get('Disks',{}).get('Disk',[])))
" 2>/dev/null || echo '?')"
  if [[ "${RELEASE_DISK:-0}" == "1" ]]; then
    [[ "$D_N" == "0" ]] && pf_ok "系统盘已释放：$DISK_ID" || pf_fail "系统盘仍在：$DISK_ID（$D_N 条记录）"
  else
    [[ "$D_N" == "1" ]] && pf_warn "系统盘保留中：$DISK_ID（按量计费；要用 --release-disk 才停费）" || true
  fi
fi

if [[ "${RELEASE_EIP:-0}" == "1" && -n "$INST_EIP_ADDR" && "$DRY_RUN" != "1" ]]; then
  E_N="$(az vpc DescribeEipAddresses --RegionId "$INST_REGION" --PageSize 50 2>/dev/null \
    | "$PY" -c '
import json, sys
addr = sys.argv[1]
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit
print(sum(1 for e in d.get("EipAddresses", {}).get("EipAddress", []) if e.get("IpAddress") == addr))
' "$INST_EIP_ADDR" 2>/dev/null || echo '?')"
  [[ "$E_N" == "0" ]] && pf_ok "EIP 已释放：$INST_EIP_ADDR" || pf_warn "EIP 仍在：$INST_EIP_ADDR（闲置也收保有费）"
fi

pf_sec "7b. 仍在计费的遗留（只提示，不自动删）"
az ecs DescribeDisks --RegionId "$INST_REGION" --PageSize 100 2>/dev/null | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit
free=[x for x in d.get('Disks',{}).get('Disk',[]) if not x.get('InstanceId')]
print('  未挂载云盘：%d 块' % len(free))
for x in free:
    print('    %s %sGiB %s' % (x.get('DiskId'), x.get('Size'), x.get('DiskChargeType')))
" 2>/dev/null || pf_line "读不到云盘列表（无权限或查询失败）"
az ecs DescribeSnapshots --RegionId "$INST_REGION" --PageSize 100 2>/dev/null | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit
xs=d.get('Snapshots',{}).get('Snapshot',[])
print('  快照：%d 个（按容量计费，确认不用就删）' % len(xs))
for s in xs[:8]:
    print('    %s %sGiB %s' % (s.get('SnapshotId'), s.get('SourceDiskSize') or 0, (s.get('CreationTime') or '')[:10]))
" 2>/dev/null || pf_line "读不到快照列表"

SNAP_LEFT="$(az ecs DescribeSnapshots --RegionId "$INST_REGION" --PageSize 100 2>/dev/null | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit
print(len(d.get('Snapshots',{}).get('Snapshot',[])))
" 2>/dev/null || true)"
SNAP_KEEP="${SNAP_LEFT:-unknown}"
if [[ "$SNAP_KEEP" =~ ^[0-9]+$ && "$SNAP_KEEP" -gt 0 ]]; then
  if [[ "${SNAPSHOT:-0}" == "1" ]]; then
    pf_line "保留快照 $SNAP_KEEP 份（含本次 --snapshot 打的回滚盘，按容量计费）"
  else
    pf_warn "还有 $SNAP_KEEP 份快照按容量计费；不用就删：aliyun ecs DeleteSnapshot --RegionId $INST_REGION --SnapshotId <快照ID>"
  fi
fi

# ---- 本地状态收尾 ----
if [[ "$DRY_RUN" == "1" ]]; then
  pf_sec "7c. 本地状态（演练不落盘）"
  pf_line "真跑会清空：ALIYUN_INSTANCE_ID / ALIYUN_PUBLIC_IP / GPU_INSTANCE_ID / GPU_PUBLIC_ADDR"
  pf_line "真跑会置：PLAN_NEED_CREATE=1、PLAN_INSTANCE_ID/PLAN_PUBLIC_IP 为空"
elif [[ "$INST_LEFT" != "0" ]]; then
  pf_warn "实例还在，为安全起见不清本地状态（保留记录便于重跑 06）"
else
  pf_sec "7c. 本地状态收尾"
  inst_state_set "$INST_ENV_FILE" ALIYUN_INSTANCE_ID ""
  inst_state_set "$INST_ENV_FILE" ALIYUN_PUBLIC_IP ""
  inst_state_set "$INST_ENV_FILE" ALIYUN_SYSTEM_DISK_ID ""
  inst_state_set "$INST_GPU_ENV" GPU_INSTANCE_ID ""
  inst_state_set "$INST_GPU_ENV" GPU_PUBLIC_ADDR ""
  inst_state_set "$INST_PLAN_FILE" PLAN_NEED_CREATE "1"
  inst_state_set "$INST_PLAN_FILE" PLAN_INSTANCE_ID ""
  inst_state_set "$INST_PLAN_FILE" PLAN_PUBLIC_IP ""
  inst_state_set "$INST_PLAN_FILE" PLAN_EXIST_STATUS ""

  DESTROY_ENV="$ROOT/results/06-destroy.env"
  # 幂等重跑时（实例早就没了）当前变量是空的，别把上一次「销毁了哪台」的记录抹掉：
  # 身份字段保留历次非空值，开关按「曾经发生过」累计，时间记最近一次。
  OLD_IID="$(state_get "$DESTROY_ENV" DESTROYED_INSTANCE_ID)"
  OLD_DISK="$(state_get "$DESTROY_ENV" SYSTEM_DISK_ID)"
  OLD_RD="$(state_get "$DESTROY_ENV" RELEASE_DISK)"
  OLD_RE="$(state_get "$DESTROY_ENV" RELEASE_EIP)"
  OLD_CL="$(state_get "$DESTROY_ENV" CLEANUP)"
  REC_IID="${INST_IID:-$OLD_IID}"
  REC_DISK="${DISK_ID:-$OLD_DISK}"
  [[ "${RELEASE_DISK:-0}" == "1" || "$OLD_RD" == "1" ]] && RD_REC=1 || RD_REC=0
  [[ "${RELEASE_EIP:-0}"  == "1" || "$OLD_RE" == "1" ]] && RE_REC=1 || RE_REC=0
  [[ "${CLEANUP:-0}"      == "1" || "$OLD_CL" == "1" ]] && CL_REC=1 || CL_REC=0

  : > "$DESTROY_ENV"
  chmod 600 "$DESTROY_ENV" 2>/dev/null || true
  {
    printf 'DESTROYED_AT=%s\n'        "$(date -Is)"
    printf 'DESTROYED_INSTANCE_ID=%s\n' "$REC_IID"
    printf 'REGION=%s\n'              "$INST_REGION"
    printf 'SYSTEM_DISK_ID=%s\n'      "$REC_DISK"
    printf 'RELEASE_DISK=%s\n'        "$RD_REC"
    printf 'RELEASE_EIP=%s\n'         "$RE_REC"
    printf 'CLEANUP=%s\n'             "$CL_REC"
    printf 'KEPT_SNAPSHOTS=%s\n'      "${SNAP_KEEP:-unknown}"
  } >> "$DESTROY_ENV"
  [[ -n "$OLD_IID" && -z "$INST_IID" ]] && pf_line "记录沿用上次销毁的实例：$OLD_IID（本次没再删东西）"
  pf_ok "本地状态已收尾（实例/公网记录清空，01 层 plan 置为需要创建）"
  pf_line "销毁记录：$DESTROY_ENV"
  pf_line "secrets 里的 AccessKey、本地私钥（$KEY_PATH）、OSS 模型都保留"
fi

pf_line "重建：bash scripts/00_preflight.sh → bash scripts/01_create_instance.sh"
inst_finish 06_07 "07_verify_gone" "核对与收尾"
