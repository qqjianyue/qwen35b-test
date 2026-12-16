#!/usr/bin/env bash
# ============================================================
# 05_maintain_instance.sh —— 第六层：维护实例（停/启/备份/清理/盘点）
#
# 子步骤：
#   05/01_status.sh                 只读体检：实例、公网、服务、磁盘
#   05/02_stop_instance.sh          停止实例（可选 --release-eip）
#   05/03_start_instance.sh         启动实例 + 等 Running + 复查 IP/SSH/服务
#   05/04_snapshot_system_disk.sh   系统盘快照（改动前的保险）
#   05/05_clean_remote_disk.sh      远端缓存/旧日志清理
#   05/06_cost_audit.sh             计费资源盘点（含 --all-regions）
#
# 默认只做 01（只读体检），不改变任何云资源。
# 变更类动作（--stop/--start/--snapshot/--clean-disk）需要在开头确认一次：
#   交互终端输入 yes，或加 --yes 无人值守。
#
# 并发保护：检测到 02 层流程仍在跑时默认拒绝变更（--force 放行），
# 避免把另一条流程正在用的实例停掉。
#
# 退出码：0 = 通过/已取消；1 = 有步骤失败；2 = 参数错误。
# ============================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"

DRY_RUN=0; ASSUME_YES=0; FORCE_BUSY=0
DO_STOP=0; DO_START=0; DO_RESTART=0; DO_SNAPSHOT=0; DO_CLEAN=0; DO_AUDIT=0
ALL_REGIONS=0; RELEASE_EIP=0; CLEAN_HF_CACHE=0
INSTANCE_ID_OPT=""; REGION_OPT=""; IP_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)        DRY_RUN=1; shift ;;
    --yes|-y)         ASSUME_YES=1; shift ;;
    --force)          FORCE_BUSY=1; shift ;;
    --stop)           DO_STOP=1; shift ;;
    --start)          DO_START=1; shift ;;
    --restart)        DO_RESTART=1; shift ;;
    --snapshot)       DO_SNAPSHOT=1; shift ;;
    --clean-disk)     DO_CLEAN=1; shift ;;
    --clean-hf-cache) DO_CLEAN=1; CLEAN_HF_CACHE=1; shift ;;
    --audit)          DO_AUDIT=1; shift ;;
    --all-regions)    ALL_REGIONS=1; shift ;;
    --release-eip)    RELEASE_EIP=1; shift ;;
    --instance-id)    INSTANCE_ID_OPT="$2"; shift 2 ;;
    --region)         REGION_OPT="$2"; shift 2 ;;
    --ip)             IP_OVERRIDE="$2"; shift 2 ;;
    -h|--help)        awk 'NR>1 && /^set -uo pipefail/{exit} NR>1{print}' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

export DRY_RUN ASSUME_YES FORCE_BUSY ALL_REGIONS RELEASE_EIP CLEAN_HF_CACHE
export INSTANCE_ID_OPT REGION_OPT IP_OVERRIDE

if [[ "$DO_RESTART" == "1" ]]; then DO_STOP=1; DO_START=1; fi

MUTATING=0
[[ "$DO_STOP$DO_START$DO_SNAPSHOT$DO_CLEAN" == *1* ]] && MUTATING=1

mkdir -p "$ROOT/results"
FRAGMENT_DIR="$(mktemp -d "$ROOT/results/.maintain.XXXXXX")"
if [[ "${KEEP_FRAGMENTS:-0}" == "1" ]]; then
  printf '  调试：保留片段目录 %s\n' "$FRAGMENT_DIR"
else
  trap 'rm -rf "$FRAGMENT_DIR" 2>/dev/null || true' EXIT
fi
export FRAGMENT_DIR

inst_init

printf '\033[1;36m========== 05 层：实例维护 ==========\033[0m\n'
printf '  目标    ：%s（%s）\n' "${INST_IID:-<无实例记录>}" "$INST_REGION"
printf '  目标来源：%s\n' "$TARGET_IP_SOURCE"
if [[ "$DRY_RUN" == "1" ]]; then
  printf '  \033[1;33m*** 演练模式：只打印「将执行什么」，不停不启不打快照不清理 ***\033[0m\n'
fi

if [[ "$MUTATING" == "1" ]]; then
  ACTIONS=""
  [[ "$DO_STOP" == "1" ]]     && ACTIONS="$ACTIONS 停止"
  [[ "$DO_START" == "1" ]]    && ACTIONS="$ACTIONS 启动"
  [[ "$DO_SNAPSHOT" == "1" ]] && ACTIONS="$ACTIONS 打快照"
  [[ "$DO_CLEAN" == "1" ]]    && ACTIONS="$ACTIONS 清理远端缓存"
  [[ "$RELEASE_EIP" == "1" ]] && ACTIONS="$ACTIONS 释放EIP"
  printf '  计划动作：%s\n' "$(printf '%s' "$ACTIONS" | sed 's/^ //')"
  inst_require_not_busy || exit 1
  if [[ "$DRY_RUN" != "1" ]]; then
    inst_confirm "按上面计划执行" || {
      printf '  已取消，未做任何变更（只看现状请不带变更参数运行）\n'
      exit 0
    }
    ASSUME_YES=1; export ASSUME_YES
  fi
fi

FAILED_STEPS=0
run_step() {
  local script="$1" label="$2" rc=0
  printf '\n\033[1;36m######## %s ########\033[0m\n' "$label"
  bash "$SCRIPT_DIR/05/$script" 2>&1 | tee -a "$FRAGMENT_DIR/run.log"
  rc=${PIPESTATUS[0]}
  if [[ "$rc" -ne 0 ]]; then
    FAILED_STEPS=$((FAILED_STEPS + 1))
    printf '  \033[1;31m步骤失败（rc=%d）：%s\033[0m\n' "$rc" "$label"
  fi
}

run_step 01_status.sh "05/01 维护体检（只读）"
[[ "$DO_STOP" == "1" ]]     && run_step 02_stop_instance.sh       "05/02 停止实例"
[[ "$DO_START" == "1" ]]    && run_step 03_start_instance.sh      "05/03 启动实例"
[[ "$DO_SNAPSHOT" == "1" ]] && run_step 04_snapshot_system_disk.sh "05/04 系统盘快照"
[[ "$DO_CLEAN" == "1" ]]    && run_step 05_clean_remote_disk.sh   "05/05 远端磁盘清理"
[[ "$DO_AUDIT" == "1" ]]    && run_step 06_cost_audit.sh          "05/06 计费资源盘点"

ACTIONS_DONE="status"
[[ "$DO_STOP" == "1" ]]     && ACTIONS_DONE="$ACTIONS_DONE,stop"
[[ "$DO_START" == "1" ]]    && ACTIONS_DONE="$ACTIONS_DONE,start"
[[ "$DO_SNAPSHOT" == "1" ]] && ACTIONS_DONE="$ACTIONS_DONE,snapshot"
[[ "$DO_CLEAN" == "1" ]]    && ACTIONS_DONE="$ACTIONS_DONE,clean-disk"
[[ "$DO_AUDIT" == "1" ]]    && ACTIONS_DONE="$ACTIONS_DONE,audit"

OUT_JSON="$ROOT/results/05-maintain-latest.json"
SUMMARY="$(layer_report "$FRAGMENT_DIR" "05_0[1-6].json" "$OUT_JSON" "05_maintain_instance" \
            "region=$INST_REGION" "instance_id=$INST_IID" "actions=$ACTIONS_DONE" \
            "release_eip=$RELEASE_EIP" "force_busy=$FORCE_BUSY")"

printf '\n\033[1;36m========== 05 层汇总 ==========\033[0m\n'
printf '  模式  ：%s\n' "$([[ "$DRY_RUN" == "1" ]] && echo 'dry-run 演练' || echo '真跑')"
printf '  动作  ：%s\n' "$ACTIONS_DONE"
printf '  总体  ：%s\n' "$SUMMARY"
printf '  报告  ：%s\n' "$OUT_JSON"
printf '  下一步：%s\n' "$([[ "$DO_AUDIT" == "1" ]] && echo 'bash scripts/06_destroy_instance.sh --dry-run（不需要环境时彻底清理）' || echo 'bash scripts/05_maintain_instance.sh --audit（盘点计费资源）')"

if [[ "$SUMMARY" == "fail" || "$FAILED_STEPS" -gt 0 ]]; then
  exit 1
fi
exit 0
