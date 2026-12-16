#!/usr/bin/env bash
# ============================================================
# 06 层子步骤 03：销毁前的系统盘快照（默认不做，--snapshot 才做）
#
# 为什么默认不打：快照按容量计费（100GiB ≈ 几毛/天），而权重/venv 的真正来源
# 是 OSS 里的模型 + 层脚本，重建比恢复更便宜。要留「删了还能回去」的盘，
# 显式加 --snapshot。
#
# 关键一点：CreateSnapshot 只是受理，必须等 Status=accomplished 才能删盘 ——
# 否则盘一删，快照可能停在 0% 变成废快照，等于「以为有保险其实没有」。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

SNAPSHOT="${SNAPSHOT:-0}"
RELEASE_DISK="${RELEASE_DISK:-0}"
SNAPSHOT_TIMEOUT="${SNAPSHOT_TIMEOUT:-1800}"

pf_sec "3. 销毁前快照"

if [[ "$SNAPSHOT" != "1" ]]; then
  pf_line "默认不打快照（快照按容量计费；要留回滚盘就加 --snapshot）"
  inst_finish 06_03 "03_snapshot_system_disk" "销毁前快照"
  exit 0
fi

DISK_ID="$(inst_system_disk_id)"
[[ -n "$DISK_ID" ]] || DISK_ID="$(cat "${FRAGMENT_DIR:-}/06_disk_id.txt" 2>/dev/null || true)"

if [[ -z "$DISK_ID" ]]; then
  pf_warn "找不到系统盘 —— 无法打快照（实例可能已不存在）"
  inst_finish 06_03 "03_snapshot_system_disk" "销毁前快照"
  exit 0
fi
pf_line "系统盘：$DISK_ID"

SNAP_ID="$(inst_create_snapshot qwen4-final)" || SNAP_ID=""

if [[ "$DRY_RUN" == "1" ]]; then
  pf_line "演练：未实际打快照"
  inst_finish 06_03 "03_snapshot_system_disk" "销毁前快照"
  exit 0
fi

if [[ -z "$SNAP_ID" || "$SNAP_ID" == "dry-run-snapshot" ]]; then
  pf_fail "CreateSnapshot 失败（权限或磁盘状态）—— 没有回滚盘，先别删"
  inst_finish 06_03 "03_snapshot_system_disk" "销毁前快照"
  exit 1
fi

pf_line "快照已受理：$SNAP_ID，等它打完（最多 ${SNAPSHOT_TIMEOUT}s）"
inst_wait_snapshot "$SNAP_ID" "$SNAPSHOT_TIMEOUT" 20
WAIT_RC=$?

if [[ "$WAIT_RC" -eq 0 ]]; then
  pf_ok "快照完成：$SNAP_ID（不随实例释放，可用它建盘）"
  inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_SNAPSHOT "$SNAP_ID"
  pf_line "回滚入口：控制台 云盘 → 快照 → 用快照创建云盘"
  inst_finish 06_03 "03_snapshot_system_disk" "销毁前快照"
  exit 0
fi

if [[ "$WAIT_RC" -eq 2 ]]; then
  pf_fail "等快照超时（${SNAPSHOT_TIMEOUT}s 仍是 progressing）：$SNAP_ID"
else
  pf_fail "快照失败/查不到：$SNAP_ID"
fi

if [[ "$RELEASE_DISK" == "1" ]]; then
  pf_line "你要删盘，但快照没打完 —— 现在删就真的没有回滚盘了"
  pf_line "要么稍后重跑本层等它打完，要么明确放弃回滚（去掉 --snapshot）"
  inst_finish 06_03 "03_snapshot_system_disk" "销毁前快照"
  exit 1
fi

pf_warn "盘会保留，销毁后还能再给盘打快照 —— 继续"
inst_finish 06_03 "03_snapshot_system_disk" "销毁前快照"
exit 0
