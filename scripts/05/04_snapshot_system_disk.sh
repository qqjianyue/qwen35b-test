#!/usr/bin/env bash
# ============================================================
# 05 层子步骤 04：给系统盘打快照（改动前的保险）
#
# 什么时候用：准备升级/换服务配置、或计划销毁实例但想留一份可回滚的盘。
# 计费：快照按容量计费（100GB 盘的一份快照 ≈ 几毛/天），打完确认没用就删。
# 幂等性：快照名带时间戳，本步骤本身不幂等（每跑一次就多一份），
#         所以默认不执行，必须显式 --snapshot。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

pf_sec "4. 系统盘快照"

if [[ "$CLOUD_READY" != "1" ]]; then
  pf_fail "云侧不可用（aliyun CLI / 凭据 / profile）"
  inst_finish 05_04 "04_snapshot_system_disk" "系统盘快照"
  exit 1
fi
if [[ -z "$INST_IID" ]]; then
  pf_fail "没有实例 ID —— 无法确定要备份哪块系统盘"
  inst_finish 05_04 "04_snapshot_system_disk" "系统盘快照"
  exit 1
fi

DISK_ID="$(inst_system_disk_id)"
if [[ -z "$DISK_ID" ]]; then
  pf_warn "查不到系统盘（实例可能已释放；已释放的盘不会随实例走，先 --audit 找遗留盘）"
  inst_finish 05_04 "04_snapshot_system_disk" "系统盘快照"
  exit 1
fi

inst_list_disks | sed 's/^/  /'
pf_line "目标系统盘：$DISK_ID（$INST_REGION）"

if [[ "$DRY_RUN" == "1" ]]; then
  _dry_note "CreateSnapshot DiskId=$DISK_ID SnapshotName=qwen4-$(date +%Y%m%d)-HHMM"
fi

inst_confirm "给 $DISK_ID 打快照（按容量计费）" || {
  pf_line "已取消，未做任何变更"
  inst_finish 05_04 "04_snapshot_system_disk" "系统盘快照"
  exit 0
}

SNAP_ID="$(inst_create_snapshot qwen4)" || SNAP_ID=""
if [[ "$DRY_RUN" == "1" ]]; then
  pf_line "演练：未实际创建快照"
elif [[ -n "$SNAP_ID" && "$SNAP_ID" != "dry-run-snapshot" ]]; then
  pf_line "快照已受理：$SNAP_ID，等它打完（最多 ${SNAPSHOT_TIMEOUT:-1800}s）"
  inst_wait_snapshot "$SNAP_ID" "${SNAPSHOT_TIMEOUT:-1800}" 20
  if [[ $? -eq 0 ]]; then
    pf_ok "快照完成：$SNAP_ID"
    inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_SNAPSHOT "$SNAP_ID"
    inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_ACTION "snapshot"
    inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_AT "$(date -Is)"
    pf_line "回滚/建盘入口：控制台 云盘 → 快照 → 用快照创建云盘"
    pf_warn "快照持续计费；确认不需要后手动删：aliyun ecs DeleteSnapshot --SnapshotId $SNAP_ID"
  else
    pf_fail "快照没打完（progressing 超时或 failed）：$SNAP_ID —— 别把它当回滚保险"
  fi
else
  pf_fail "CreateSnapshot 失败 —— 检查 ecs:CreateSnapshot 权限或磁盘状态"
fi

inst_finish 05_04 "04_snapshot_system_disk" "系统盘快照"
