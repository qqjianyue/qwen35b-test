#!/usr/bin/env bash
# ============================================================
# 02_setup_remote.sh —— 第三层：在实例上装环境、备权重、起服务（新分层入口）
#
# 子步骤（按依赖顺序）：
#   02/01_sync_repo.sh                    登录检验 + 同步项目
#   02/02_trigger_dependency_resolve.sh   远端前提校验（只读）+ 装环境依赖
#   02/03_verify_env.sh                   环境体检（硬件指纹）
#   02/04_make_upload_certs.sh            HTTPS 证书生成/上传
#   02/05_prepare_model.sh                权重准备（OSS 内网拉取，幂等）
#   02/06_start_service.sh                 API key + 起 HTTPS 服务
#   02/07_local_smoke.sh                  本地基本验证
#
# 默认只做 01~04（不碰权重/服务，省 GPU 计费）；--with-model 才做 05~07。
# 没有真实机器时用 --dry-run 完整演练：只打印「将执行什么」，不 SSH、不写文件、
# 不装环境、不下载、不起服务。
#
# 退出码：0 = 通过；1 = 有步骤失败；2 = 参数错误。
# ============================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/state.sh"

ENV_FILE="$ROOT/secrets/aliyun.env"
GPU_ENV="$ROOT/secrets/gpu.env"
PLAN_FILE="$ROOT/results/01-plan.env"
ENDPOINTS_FILE="$ROOT/secrets/endpoints.env"
PREFLIGHT_JSON="$ROOT/results/01-create-latest.json"

DRY_RUN=0; WITH_MODEL=0; CHECK_ONLY=0; NO_BOOTSTRAP=0; SKIP_CERTS=0
SKIP_VERIFY=0; SKIP_SERVICE=0; SKIP_SMOKE=0
SERVE_CONFIG="awq"; MODEL_SOURCE="oss"; IP_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)        DRY_RUN=1; shift ;;
    --with-model)     WITH_MODEL=1; shift ;;
    --check-only)     CHECK_ONLY=1; shift ;;
    --no-bootstrap)   NO_BOOTSTRAP=1; shift ;;
    --skip-certs)     SKIP_CERTS=1; shift ;;
    --skip-verify)    SKIP_VERIFY=1; shift ;;
    --skip-service)   SKIP_SERVICE=1; shift ;;
    --skip-smoke)     SKIP_SMOKE=1; shift ;;
    --serve-config)   SERVE_CONFIG="$2"; shift 2 ;;
    --model-source)   MODEL_SOURCE="$2"; shift 2 ;;
    --ip)             IP_OVERRIDE="$2"; shift 2 ;;
    -h|--help)        awk 'NR>1 && /^set -uo pipefail/{exit} NR>1{print}' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

if [[ "$MODEL_SOURCE" != "oss" && "$MODEL_SOURCE" != "download" ]]; then
  echo "✘ --model-source 只能是 oss 或 download（当前：$MODEL_SOURCE）" >&2; exit 2
fi

export ENV_FILE GPU_ENV PLAN_FILE ENDPOINTS_FILE DRY_RUN WITH_MODEL CHECK_ONLY
export NO_BOOTSTRAP SKIP_CERTS SKIP_VERIFY SKIP_SERVICE SKIP_SMOKE
export SERVE_CONFIG MODEL_SOURCE IP_OVERRIDE

mkdir -p "$ROOT/results"
FRAGMENT_DIR="$(mktemp -d "$ROOT/results/.setup.XXXXXX")"
if [[ "${KEEP_FRAGMENTS:-0}" == "1" ]]; then
  printf '  调试：保留片段目录 %s\n' "$FRAGMENT_DIR"
else
  trap 'rm -rf "$FRAGMENT_DIR"' EXIT
fi
export FRAGMENT_DIR

# ---- 输入门禁 ----
printf '\033[1;36m========== 02 层：远端搭建 ==========\033[0m\n'
if [[ ! -f "$PLAN_FILE" ]]; then
  echo "  ! 没有 $PLAN_FILE —— 请先跑：bash scripts/01_create_instance.sh --dry-run"
  echo "    继续演练，但 01 层的规格/IP 决策不可用"
else
  printf '  ✔ 01 层决策已就绪：%s\n' "$PLAN_FILE"
fi
if [[ -f "$PREFLIGHT_JSON" ]]; then
  OVERALL="$("$PY" -c "
import json,sys
try:
    print(json.load(open(sys.argv[1],encoding='utf-8')).get('overall','fail'))
except Exception:
    print('fail')
" "$PREFLIGHT_JSON")"
  printf '  01 层报告：overall=%s\n' "$OVERALL"
  if [[ "$OVERALL" == "fail" && "$DRY_RUN" != "1" ]]; then
    echo "✘ 01 层报告 overall=fail，真跑拒绝继续（--dry-run 仍可演练）" >&2; exit 1
  fi
fi

# 真跑门禁：目标必须由 01 层确认或用户显式 --ip 指定。
# 防止 secrets 里残留的旧 IP 被当成真实实例去 SSH / 上传证书 / 起服务。
if [[ "$DRY_RUN" != "1" ]]; then
  PLAN_NEED_CREATE="$(state_get "$PLAN_FILE" PLAN_NEED_CREATE)"
  PLAN_IID="$(state_get "$PLAN_FILE" PLAN_INSTANCE_ID)"
  PLAN_IP="$(state_get "$PLAN_FILE" PLAN_PUBLIC_IP)"
  CONFIRMED=0
  [[ -n "$IP_OVERRIDE" ]] && CONFIRMED=1
  [[ -n "$PLAN_IP" && ( "$PLAN_NEED_CREATE" != "1" || -n "$PLAN_IID" ) ]] && CONFIRMED=1
  if [[ "$CONFIRMED" != "1" ]]; then
    echo "✘ 真跑被拒绝：01 层没有确认可用实例（PLAN_NEED_CREATE=$PLAN_NEED_CREATE，PLAN_PUBLIC_IP 为空）" >&2
    echo "  先跑 bash scripts/01_create_instance.sh；确有手工实例则用 --ip <公网IP>" >&2
    echo "  只想检查流程请用 --dry-run" >&2
    exit 1
  fi
fi
if [[ "$DRY_RUN" == "1" ]]; then
  printf '  \033[1;33m*** 演练模式：不会 SSH、不写文件、不装环境、不下载、不起服务 ***\033[0m\n'
fi

FAILED_STEPS=0
run_step() {
  local script="$1" label="$2" rc=0
  printf '\n\033[1;36m######## %s ########\033[0m\n' "$label"
  bash "$SCRIPT_DIR/02/$script" 2>&1 | tee -a "$FRAGMENT_DIR/run.log"
  rc=${PIPESTATUS[0]}
  if [[ "$rc" -ne 0 ]]; then
    FAILED_STEPS=$((FAILED_STEPS + 1))
    printf '  \033[1;31m步骤失败（rc=%d）：%s\033[0m\n' "$rc" "$label"
  fi
}

run_step 01_sync_repo.sh                    "02/01 登录检验与项目同步"
run_step 02_trigger_dependency_resolve.sh  "02/02 前提校验与依赖安装"
run_step 03_verify_env.sh                   "02/03 环境体检"
run_step 04_make_upload_certs.sh            "02/04 HTTPS 证书"
run_step 05_prepare_model.sh                "02/05 权重准备（默认跳过）"
run_step 06_start_service.sh                "02/06 起服务（默认跳过）"
run_step 07_local_smoke.sh                  "02/07 本地验证（默认跳过）"

# ---- 汇总报告 ----
GENERATED_AT="$(date -Is)"
OUT_JSON="$ROOT/results/02-setup-latest.json"
"$PY" - "$FRAGMENT_DIR" "$OUT_JSON" "$GENERATED_AT" "$DRY_RUN" "$WITH_MODEL" > /dev/null <<'PY'
import glob, json, os, sys
frag_dir, out, generated_at, dry_run, with_model = sys.argv[1:]
steps = []
for path in sorted(glob.glob(os.path.join(frag_dir, "02_0[1-7].json"))):
    try:
        with open(path, encoding="utf-8") as fh:
            steps.append(json.load(fh))
    except Exception:
        pass
statuses = [str(s.get("status", "fail")) for s in steps]
overall = "fail" if "fail" in statuses else ("warn" if "warn" in statuses else "pass")
payload = {
    "generated_at": generated_at,
    "layer": "02_setup_remote",
    "dry_run": dry_run == "1",
    "with_model": with_model == "1",
    "overall": overall,
    "steps": steps,
}
with open(out, "w", encoding="utf-8", newline="\n") as fh:
    json.dump(payload, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
SUMMARY="$("$PY" -c "
import json,sys; print(json.load(open(sys.argv[1],encoding='utf-8')).get('overall','fail'))
" "$OUT_JSON")"

printf '\n\033[1;36m========== 02 层汇总 ==========\033[0m\n'
printf '  模式    ：%s\n' "$([[ "$DRY_RUN" == "1" ]] && echo 'dry-run 演练' || echo '真跑')"
printf '  权重/服务：%s\n' "$([[ "$WITH_MODEL" == "1" ]] && echo '启用 (--with-model)' || echo '默认跳过')"
printf '  总体    ：%s\n' "$SUMMARY"
printf '  报告    ：%s\n' "$OUT_JSON"
printf '  下一步  ：bash scripts/03_manual_test.sh（代理 / 快照 / 端点盘点）\n'

if [[ "$SUMMARY" == "fail" || "$FAILED_STEPS" -gt 0 ]]; then
  exit 1
fi
exit 0
