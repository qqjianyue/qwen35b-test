#!/usr/bin/env bash
# ============================================================
# 01_create_instance.sh —— 第二层：创建/接入阿里云 GPU 实例（新分层入口）
#
# 子步骤：
#   01/01_setup_network.sh          读 00 层结果，判断实例是否已存在
#   01/02_security_keypair.sh       准备 SSH 密钥与 22 端口来源 IP
#   01/03_create_instance.sh        仅在没有实例时创建 ECS（委托旧脚本）
#   01/04_public_ip_eip.sh          公网入口：新实例默认 EIP，已有实例保持不动
#   01/05_model_to_oss.sh           模型 OSS 中转（默认不调用）
#
# 硬规则：实例已经存在时跳过创建，且公网入口保持不动。
# 公网策略：新建实例默认申请按流量 200Mbps EIP 并绑定（不分配 NAT 公网 IP）；
#           显式 --use-nat-ip 才让新实例用 NAT 公网 IP（30Mbps 默认）。
# 退出码：0 = 成功/已存在；1 = 有步骤失败；2 = 参数错误。
# ============================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"

ENV_FILE="$ROOT/secrets/aliyun.env"
SELECTED_ENV="$ROOT/results/preflight-selected.env"
PLAN_FILE="$ROOT/results/01-plan.env"
PREFLIGHT_JSON="$ROOT/results/preflight-latest.json"
DRY_RUN=0; FORCE_CREATE=0; POSTPAID=0; SKIP_EIP=0; USE_NAT_IP=0
ENABLE_MODEL_TO_OSS=0; MODEL_TO_OSS_CMD="run"; INSTANCE_ID_OPT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)            DRY_RUN=1; shift ;;
    --force-create)       FORCE_CREATE=1; shift ;;
    --postpaid)           POSTPAID=1; shift ;;
    --instance-id)        INSTANCE_ID_OPT="$2"; shift 2 ;;
    --skip-eip)           SKIP_EIP=1; shift ;;
    --use-nat-ip)         USE_NAT_IP=1; shift ;;
    --with-model-to-oss)  ENABLE_MODEL_TO_OSS=1; shift ;;
    --oss-cmd)            MODEL_TO_OSS_CMD="$2"; shift 2 ;;
    -h|--help)            awk 'NR>1 && /^set -uo pipefail/{exit} NR>1{print}' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

export ENV_FILE SELECTED_ENV PLAN_FILE DRY_RUN FORCE_CREATE POSTPAID SKIP_EIP USE_NAT_IP
export ENABLE_MODEL_TO_OSS MODEL_TO_OSS_CMD INSTANCE_ID_OPT

mkdir -p "$ROOT/results"
FRAGMENT_DIR="$(mktemp -d "$ROOT/results/.create.XXXXXX")"
if [[ "${KEEP_FRAGMENTS:-0}" == "1" ]]; then
  printf '  调试：保留片段目录 %s\n' "$FRAGMENT_DIR"
else
  trap 'rm -rf "$FRAGMENT_DIR"' EXIT
fi
export FRAGMENT_DIR RUN_DIR="$FRAGMENT_DIR"

if [[ ! -f "$SELECTED_ENV" ]]; then
  echo "✘ 缺少 $SELECTED_ENV —— 请先跑：bash scripts/00_preflight.sh" >&2
  exit 1
fi

if [[ -f "$PREFLIGHT_JSON" ]]; then
  OVERALL="$("$PY" -c "
import json,sys
try:
    print(json.load(open(sys.argv[1],encoding='utf-8')).get('overall','fail'))
except Exception:
    print('fail')
" "$PREFLIGHT_JSON")"
  [[ "$OVERALL" != "fail" ]] || { echo "✘ 00 层报告 overall=fail，拒绝继续" >&2; exit 1; }
  printf '  00 层门禁：overall=%s\n' "$OVERALL"
else
  echo "  ! 没有 $PREFLIGHT_JSON，只按 preflight-selected.env 继续（无法做报告门禁）"
fi

FAILED_STEPS=0
run_step() {
  local script="$1" label="$2" rc=0
  printf '\n\033[1;36m######## %s ########\033[0m\n' "$label"
  bash "$SCRIPT_DIR/01/$script" 2>&1 | tee -a "$FRAGMENT_DIR/run.log"
  rc=${PIPESTATUS[0]}
  if [[ "$rc" -ne 0 ]]; then
    FAILED_STEPS=$((FAILED_STEPS + 1))
    printf '  \033[1;31m步骤失败（rc=%d）：%s\033[0m\n' "$rc" "$label"
  fi
}

run_step 01_setup_network.sh    "01/01 规格、可用区与实例状态"
run_step 02_security_keypair.sh "01/02 SSH 密钥与安全组来源"
run_step 03_create_instance.sh  "01/03 创建 ECS（已存在则跳过）"
run_step 04_public_ip_eip.sh    "01/04 公网入口 / EIP"
run_step 05_model_to_oss.sh     "01/05 模型 OSS 中转（默认跳过）"

GENERATED_AT="$(date -Is)"
"$PY" - "$FRAGMENT_DIR" "$PLAN_FILE" "$GENERATED_AT" "$DRY_RUN" > /dev/null <<'PY'
import glob, json, os, sys
frag_dir, plan_path, generated_at, dry_run = sys.argv[1:]
steps = []
for path in sorted(glob.glob(os.path.join(frag_dir, "01_0[1-5].json"))):
    try:
        with open(path, encoding="utf-8") as fh:
            steps.append(json.load(fh))
    except Exception:
        pass
statuses = [str(s.get("status", "fail")) for s in steps]
overall = "fail" if "fail" in statuses else ("warn" if "warn" in statuses else "pass")
plan = {}
if os.path.isfile(plan_path):
    for line in open(plan_path, encoding="utf-8"):
        if "=" in line:
            k, v = line.rstrip("\n").split("=", 1)
            plan[k] = v
payload = {
    "generated_at": generated_at,
    "layer": "01_create_instance",
    "dry_run": dry_run == "1",
    "overall": overall,
    "plan": plan,
    "steps": steps,
}
out = os.path.join(os.path.dirname(plan_path), "01-create-latest.json")
with open(out, "w", encoding="utf-8", newline="\n") as fh:
    json.dump(payload, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
print(overall)
PY
SUMMARY="$( "$PY" -c "
import json,sys; print(json.load(open(sys.argv[1],encoding='utf-8')).get('overall','fail'))
" "$ROOT/results/01-create-latest.json" )"

printf '\n\033[1;36m========== 01 层汇总 ==========\033[0m\n'
printf '  总体：%s\n' "$SUMMARY"
printf '  实例 ID：%s\n' "$(grep '^PLAN_INSTANCE_ID=' "$PLAN_FILE" 2>/dev/null | tail -1 | cut -d= -f2- || true)"
printf '  公网 IP：%s\n' "$(grep '^PLAN_PUBLIC_IP=' "$PLAN_FILE" 2>/dev/null | tail -1 | cut -d= -f2- || true)"
printf '  报告   ：%s\n' "$ROOT/results/01-create-latest.json"
printf '  下一步 ：bash scripts/02_setup_remote.sh\n'

if [[ "$SUMMARY" == "fail" || "$FAILED_STEPS" -gt 0 ]]; then
  exit 1
fi
exit 0
