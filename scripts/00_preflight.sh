#!/usr/bin/env bash
# ============================================================
# 00_preflight.sh —— 第一层：购买/搭建前的只读预检（新分层入口）
#
# 依次执行：
#   00/01_check_credentials.sh         CLI / 凭据 / 账号连通性
#   00/02_select_sku.sh                四种 L20 规格 × 三个可用区比价，选最便宜
#   00/03_check_image_disk_network.sh  镜像 / 100GB PL1 系统盘 / VPC / 密钥
#   00/04_remote_readiness.sh          已有实例时的可选 SSH 只读检查
#
# 只读：不创建ECS、EIP、VPC、安全组；只在 results/ 写本地报告。
# 退出码：0 = 无失败（可能有提醒）；1 = 有失败项；2 = 参数错误。
# ============================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"

ENV_FILE="$ROOT/secrets/aliyun.env"
[[ -f "$ENV_FILE" ]] && load_env_file "$ENV_FILE"

REGION="${REGION:-${ALIYUN_REGION:-cn-hangzhou}}"
ZONES="${ZONES:-${ALIYUN_ZONES:-}}"
TYPES="${TYPES:-${ALIYUN_CANDIDATE_TYPES:-}}"
OUT_JSON="$ROOT/results/preflight-latest.json"
OUT_LOG="$ROOT/results/preflight-latest.log"
SELECTED_ENV="$ROOT/results/preflight-selected.env"
SKIP_REMOTE="${SKIP_REMOTE:-0}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region)       REGION="$2"; shift 2 ;;
    --zones)        ZONES="$2"; shift 2 ;;
    --types)        TYPES="$2"; shift 2 ;;
    --out)          OUT_JSON="$2"; shift 2 ;;
    --selected-env) SELECTED_ENV="$2"; shift 2 ;;
    --skip-remote)  SKIP_REMOTE=1; shift ;;
    --no-write)     OUT_JSON=""; OUT_LOG=""; shift ;;
    -h|--help)      awk 'NR>1 && /^set -uo pipefail/{exit} NR>1{print}' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

if [[ -z "$ZONES" && "$REGION" == cn-hangzhou ]]; then
  ZONES="cn-hangzhou-b,cn-hangzhou-k,cn-hangzhou-j"
fi
DEFAULT_TYPES="ecs.gn8ia.2xlarge,ecs.gn8ia.4xlarge,ecs.gn8is.2xlarge,ecs.gn8is.4xlarge"
CANDIDATE_TYPES="${TYPES:-$DEFAULT_TYPES}"

export REGION ZONES TYPES CANDIDATE_TYPES SKIP_REMOTE SELECTED_ENV ENV_FILE
if [[ -z "${ALIYUN_BIN:-}" ]]; then
  ALIYUN_BIN="$(resolve_cli 2>/dev/null || true)"; export ALIYUN_BIN
fi

mkdir -p "$ROOT/results"
FRAGMENT_DIR="$(mktemp -d "$ROOT/results/.preflight.XXXXXX")"
if [[ "${KEEP_FRAGMENTS:-0}" == "1" ]]; then
  printf '  调试：保留片段目录 %s\n' "$FRAGMENT_DIR"
else
  trap 'rm -rf "$FRAGMENT_DIR"' EXIT
fi
export FRAGMENT_DIR RUN_DIR="$FRAGMENT_DIR"

LOG_FILE="${OUT_LOG:-$FRAGMENT_DIR/run.log}"
if [[ -n "$OUT_LOG" ]]; then
  mkdir -p "$(dirname "$OUT_LOG")"
  : > "$OUT_LOG"
fi

FAILED_STEPS=0
run_step() {
  local script="$1" label="$2" rc=0
  printf '\n\033[1;36m######## %s ########\033[0m\n' "$label"
  bash "$SCRIPT_DIR/00/$script" 2>&1 | tee -a "$LOG_FILE"
  rc=${PIPESTATUS[0]}
  if [[ "$rc" -ne 0 ]]; then
    FAILED_STEPS=$((FAILED_STEPS + 1))
    printf '  \033[1;31m步骤失败（rc=%d）：%s\033[0m\n' "$rc" "$label"
  fi
}

run_step 01_check_credentials.sh       "00/01 凭据与账号"
run_step 02_select_sku.sh               "00/02 规格比价"
run_step 03_check_image_disk_network.sh "00/03 镜像、磁盘与依赖"
run_step 04_remote_readiness.sh         "00/04 远端就绪（可选）"

GENERATED_AT="$(date -Is)"
SUMMARY="$("$PY" - "$OUT_JSON" "$FRAGMENT_DIR" "$REGION" "$ZONES" "$CANDIDATE_TYPES" \
              "$SELECTED_ENV" "$GENERATED_AT" <<'PY'
import glob, json, os, sys

out_path, frag_dir, region, zones, types, selected_env, generated_at = sys.argv[1:]
steps = []
for path in sorted(glob.glob(os.path.join(frag_dir, "00_0[1-4].json"))):
    try:
        with open(path, encoding="utf-8") as fh:
            steps.append(json.load(fh))
    except Exception:
        pass

statuses = [str(step.get("status", "fail")) for step in steps]
if "fail" in statuses:
    overall = "fail"
elif "warn" in statuses:
    overall = "warn"
else:
    overall = "pass"

selected = {}
if os.path.isfile(selected_env):
    with open(selected_env, encoding="utf-8") as fh:
        for line in fh:
            if "=" in line:
                key, value = line.rstrip("\n").split("=", 1)
                selected[key] = value

payload = {
    "generated_at": generated_at,
    "layer": "00_preflight",
    "region": region,
    "zones": zones,
    "candidate_types": types,
    "overall": overall,
    "selected": selected,
    "steps": steps,
}
if out_path:
    os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    with open(out_path, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(payload, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
print(overall)
PY
)"

printf '\n\033[1;36m========== 00 层汇总 ==========\033[0m\n'
printf '  总体：%s\n' "$SUMMARY"
if [[ -s "$SELECTED_ENV" ]]; then
  printf '  推荐规格：\n'
  sed 's/^/    /' "$SELECTED_ENV"
else
  printf '  推荐规格：未选出（检查 00/02 输出）\n'
fi
if [[ -n "$OUT_JSON" ]]; then
  printf '  JSON：%s\n' "$OUT_JSON"
  printf '  日志：%s\n' "$OUT_LOG"
fi
printf '  下一步（全部通过/仅有提醒时）：bash scripts/01_create_instance.sh --dry-run\n'

if [[ "$SUMMARY" == "fail" || "$FAILED_STEPS" -gt 0 ]]; then
  exit 1
fi
exit 0
