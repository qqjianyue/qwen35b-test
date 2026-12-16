#!/usr/bin/env bash
# ============================================================
# 06 层子步骤 05：释放系统盘（仅 --release-disk）
#
# 为什么单独一步：盘不随实例释放（创建时已关掉「随实例释放」），
# 保留盘是为了「下次拿它快速起新机器」。但保留的盘按量计费，
# 想彻底停费就必须显式删。
#
# 精确删除靠 06/01 记录下来的 DiskId —— 不用「按名字猜」，
# 也不会误删账号里其它盘。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

pf_sec "5. 释放系统盘"

if [[ "${RELEASE_DISK:-0}" != "1" ]]; then
  pf_line "未给 --release-disk：系统盘保留（仍按量计费，可挂到新实例复用）"
  inst_finish 06_05 "05_release_disk" "释放系统盘"
  exit 0
fi

DISK_ID="$(cat "${FRAGMENT_DIR:-}/06_disk_id.txt" 2>/dev/null || true)"
[[ -n "$DISK_ID" ]] || DISK_ID="$(inst_system_disk_id)"

if [[ -z "$DISK_ID" ]]; then
  pf_warn "没有记录到系统盘 ID —— 跳过（可能已经释放；用 --audit 看遗留盘）"
  inst_finish 06_05 "05_release_disk" "释放系统盘"
  exit 0
fi
pf_line "目标系统盘：$DISK_ID"

CUR="$(az ecs DescribeDisks --RegionId "$INST_REGION" --DiskIds "[\"$DISK_ID\"]" 2>/dev/null \
  | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit
xs=d.get('Disks',{}).get('Disk',[])
print(xs[0].get('Status','') if xs else 'gone')
" 2>/dev/null || echo 'gone')"

if [[ "$CUR" == "gone" ]]; then
  pf_ok "磁盘已不存在，幂等跳过"
  inst_finish 06_05 "05_release_disk" "释放系统盘"
  exit 0
fi
pf_line "磁盘状态：$CUR"

if [[ "$DRY_RUN" == "1" ]]; then
  _dry_note "DeleteDisk $DISK_ID"
  pf_line "演练：未实际删除"
  inst_finish 06_05 "05_release_disk" "释放系统盘"
  exit 0
fi

if OUT="$(az ecs DeleteDisk --RegionId "$INST_REGION" --DiskId "$DISK_ID" 2>&1)"; then
  pf_ok "DeleteDisk 已受理：$DISK_ID"
  inst_state_set "$INST_ENV_FILE" ALIYUN_SYSTEM_DISK_ID ""
else
  printf '%s\n' "$OUT" | head -6 | sed 's/^/  /'
  pf_fail "DeleteDisk 失败 —— 盘可能还挂在实例上（先确认实例已删）或权限不足"
  inst_finish 06_05 "05_release_disk" "释放系统盘"
  exit 1
fi

for n in $(seq 1 10); do
  S="$(az ecs DescribeDisks --RegionId "$INST_REGION" --DiskIds "[\"$DISK_ID\"]" 2>/dev/null \
    | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit
print(len(d.get('Disks',{}).get('Disk',[])))
" 2>/dev/null || echo 0)"
  [[ "$S" == "0" ]] && break
  printf '\r  等待磁盘消失… %d/10' "$n"
  sleep 5
done
printf '\r%*s\r' 30 ''
pf_ok "系统盘释放完成"

inst_finish 06_05 "05_release_disk" "释放系统盘"
