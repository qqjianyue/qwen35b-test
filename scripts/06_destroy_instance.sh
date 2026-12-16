#!/usr/bin/env bash
# ============================================================
# 06_destroy_instance.sh —— 第六层：彻底清理测试环境
#
# 子步骤（顺序固定，幂等，可重复跑）：
#   06/01_preflight_inventory.sh    盘点将删/将留 + 记录系统盘 ID（只读）
#   06/02_stop_service.sh           停远端 vLLM（宽容，失败不阻塞）
#   06/03_snapshot_system_disk.sh   销毁前系统盘快照（仅 --snapshot）
#   06/04_release_instance.sh       DeleteInstance --Force true
#   06/05_release_disk.sh           释放系统盘（仅 --release-disk）
#   06/06_release_network.sh        释放 EIP（--release-eip）/ 安全组密钥对（--cleanup）
#   06/07_verify_gone.sh            核对删除结果 + 收尾本地状态
#
# 默认（最省事的「删机器留数据」）：
#   删实例 → 保留系统盘、EIP、安全组、密钥对、VPC/交换机、OSS 模型，不打快照
#   快照按容量计费，且模型/权重在 OSS 里，默认不为它花钱；需要回滚盘时加 --snapshot
#
# 想彻底停费：--release-disk（盘按量计费，是大头）+ --release-eip
# 想连免费资源一起清：--cleanup
# 想留一份可回滚的盘：--snapshot（会等到快照 accomplish 才继续）
#
# 安全门禁：
#   - 默认只盘点和演练，真正动手要 --yes（交互终端才会问一次 yes）
#   - 检测到 02 层仍在跑时拒绝执行（--force 放行）
#   - 只删本项目的资源；账号原有的 VPC/交换机/密钥对一律不动
#
# 退出码：0 = 完成/已取消；1 = 有步骤失败；2 = 参数错误。
# ============================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"

DRY_RUN=0; ASSUME_YES=0; FORCE_BUSY=0
RELEASE_DISK=0; RELEASE_EIP=0; CLEANUP=0; SNAPSHOT=0
INSTANCE_ID_OPT=""; REGION_OPT=""; IP_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)       DRY_RUN=1; shift ;;
    --yes|-y)        ASSUME_YES=1; shift ;;
    --force)         FORCE_BUSY=1; shift ;;
    --release-disk)  RELEASE_DISK=1; shift ;;
    --release-eip)   RELEASE_EIP=1; shift ;;
    --cleanup)       CLEANUP=1; shift ;;
    --snapshot)      SNAPSHOT=1; shift ;;
    --no-snapshot)   SNAPSHOT=0; shift ;;   # 兼容旧写法：默认已不打快照
    --instance-id)   INSTANCE_ID_OPT="$2"; shift 2 ;;
    --region)        REGION_OPT="$2"; shift 2 ;;
    --ip)            IP_OVERRIDE="$2"; shift 2 ;;
    -h|--help)       awk 'NR>1 && /^set -uo pipefail/{exit} NR>1{print}' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

export DRY_RUN ASSUME_YES FORCE_BUSY RELEASE_DISK RELEASE_EIP CLEANUP SNAPSHOT
export INSTANCE_ID_OPT REGION_OPT IP_OVERRIDE

mkdir -p "$ROOT/results"
FRAGMENT_DIR="$(mktemp -d "$ROOT/results/.destroy.XXXXXX")"
if [[ "${KEEP_FRAGMENTS:-0}" == "1" ]]; then
  printf '  调试：保留片段目录 %s\n' "$FRAGMENT_DIR"
else
  trap 'rm -rf "$FRAGMENT_DIR" 2>/dev/null || true' EXIT
fi
export FRAGMENT_DIR

inst_init

printf '\033[1;36m========== 06 层：清理测试环境 ==========\033[0m\n'
printf '  目标    ：%s（%s）\n' "${INST_IID:-<无实例记录>}" "$INST_REGION"
printf '  开关    ：系统盘=%s  EIP=%s  安全组密钥对=%s  快照=%s\n' \
  "$([[ "$RELEASE_DISK" == "1" ]] && echo 删除 || echo 保留)" \
  "$([[ "$RELEASE_EIP" == "1" ]] && echo 释放 || echo 保留)" \
  "$([[ "$CLEANUP" == "1" ]] && echo 删除 || echo 保留)" \
  "$([[ "$SNAPSHOT" == "1" ]] && echo 销毁前打一份 || echo 不打)"
if [[ "$DRY_RUN" == "1" ]]; then
  printf '  \033[1;33m*** 演练模式：只盘点与打印，不删任何资源 ***\033[0m\n'
fi

FAILED_STEPS=0
run_step() {
  local script="$1" label="$2" rc=0
  printf '\n\033[1;36m######## %s ########\033[0m\n' "$label"
  bash "$SCRIPT_DIR/06/$script" 2>&1 | tee -a "$FRAGMENT_DIR/run.log"
  rc=${PIPESTATUS[0]}
  if [[ "$rc" -ne 0 ]]; then
    FAILED_STEPS=$((FAILED_STEPS + 1))
    printf '  \033[1;31m步骤失败（rc=%d）：%s\033[0m\n' "$rc" "$label"
  fi
}

# 01 先盘点（只读），让人看清要删什么再决定
run_step 01_preflight_inventory.sh "06/01 销毁前盘点（只读）"

# 真正的门禁：先查并发，再要一次确认
if [[ "$DRY_RUN" != "1" ]]; then
  if ! inst_require_not_busy; then
    exit 1
  fi
  if ! inst_confirm "真删实例 ${INST_IID:-<无>}（不可逆，详见上面的计划）"; then
    printf '\n  已取消：什么都没删。\n'
    printf '  确认要删：bash scripts/06_destroy_instance.sh --yes\n'
    exit 0
  fi
  ASSUME_YES=1; export ASSUME_YES
fi

run_step 02_stop_service.sh           "06/02 停止远端服务"
run_step 03_snapshot_system_disk.sh   "06/03 销毁前快照（仅 --snapshot）"
run_step 04_release_instance.sh       "06/04 释放实例"
[[ "$RELEASE_DISK" == "1" ]] && run_step 05_release_disk.sh "06/05 释放系统盘"
run_step 06_release_network.sh        "06/06 网络与账号侧资源"
run_step 07_verify_gone.sh            "06/07 核对与收尾"

OUT_JSON="$ROOT/results/06-destroy-latest.json"
SUMMARY="$(layer_report "$FRAGMENT_DIR" "06_0[1-7].json" "$OUT_JSON" "06_destroy_instance" \
            "region=$INST_REGION" "instance_id=$INST_IID" \
            "release_disk=$RELEASE_DISK" "release_eip=$RELEASE_EIP" \
            "cleanup=$CLEANUP" "snapshot=$SNAPSHOT")"

printf '\n\033[1;36m========== 06 层汇总 ==========\033[0m\n'
printf '  模式  ：%s\n' "$([[ "$DRY_RUN" == "1" ]] && echo 'dry-run 演练' || echo '真跑')"
printf '  总体  ：%s\n' "$SUMMARY"
printf '  报告  ：%s\n' "$OUT_JSON"
if [[ "$SUMMARY" != "fail" && "$DRY_RUN" != "1" ]]; then
  printf '  重建  ：bash scripts/00_preflight.sh → bash scripts/01_create_instance.sh\n'
  printf '  残留  ：bash scripts/05_maintain_instance.sh --audit --all-regions\n'
fi

if [[ "$SUMMARY" == "fail" || "$FAILED_STEPS" -gt 0 ]]; then
  exit 1
fi
exit 0
