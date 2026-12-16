#!/usr/bin/env bash
# ============================================================
# 03_manual_test.sh —— 第四层：本地 harness 人工体验的准备与入口
#
# 原始设计里这一层是 placeholder（人工体验是手工动作）。现在项目已有
# app/api_proxy.py、23_sync_api_snapshot.sh、compare_endpoints.py 三个组件，
# 本层把它们串成「准备工作 + 入口指引」，仍然不代替人工体验本身。
#
# 子步骤：
#   03/01_start_proxy.sh          代理生命周期（默认只读 status）
#   03/02_sync_api_snapshot.sh     API 快照同步（默认只读 status）
#   03/03_compare_endpoints.sh     harness 配置指引 + 可选并排对比
#
# 默认全部只读；显式 --proxy-cmd/--snapshot-cmd/--compare 才做副作用。
# --dry-run 完整演练：只打印「将执行什么」，不起停代理、不写快照、不发请求。
#
# 退出码：0 = 通过；1 = 有步骤失败；2 = 参数错误。
# ============================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"

DRY_RUN=0
PROXY_CMD="status"
SNAPSHOT_CMD="status"
ENABLE_COMPARE=0
PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-8001}"
PROXY_ADMIN_TOKEN="${PROXY_ADMIN_TOKEN:-}"

# compare_endpoints.py 的参数白名单（避免任意参数注入）
COMPARE_ARGS=""
C_PROMPT=""; C_SUITE=""; C_SELF_LABEL=""; C_INTERACTIVE=0; C_NO_THINKING=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)         DRY_RUN=1; shift ;;
    --proxy-cmd)       PROXY_CMD="$2"; shift 2 ;;
    --snapshot-cmd)    SNAPSHOT_CMD="$2"; shift 2 ;;
    --compare)         ENABLE_COMPARE=1; shift ;;
    --prompt)          C_PROMPT="$2"; shift 2 ;;
    --suite)           C_SUITE="$2"; shift 2 ;;
    --self-label)      C_SELF_LABEL="$2"; shift 2 ;;
    --interactive)     C_INTERACTIVE=1; shift ;;
    --no-thinking)     C_NO_THINKING=1; shift ;;
    --admin-token)     PROXY_ADMIN_TOKEN="$2"; shift 2 ;;
    --proxy-host)      PROXY_HOST="$2"; shift 2 ;;
    --proxy-port)      PROXY_PORT="$2"; shift 2 ;;
    -h|--help)         awk 'NR>1 && /^set -uo pipefail/{exit} NR>1{print}' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

case "$PROXY_CMD" in status|start|check|reload) ;; *) echo "✘ --proxy-cmd 只能是 status/start/check/reload" >&2; exit 2 ;; esac
case "$SNAPSHOT_CMD" in status|sync|fetch|offline|sweep) ;; *) echo "✘ --snapshot-cmd 只能是 status/sync/fetch/offline/sweep" >&2; exit 2 ;; esac
export DRY_RUN PROXY_CMD SNAPSHOT_CMD ENABLE_COMPARE
export PROXY_HOST PROXY_PORT PROXY_ADMIN_TOKEN

mkdir -p "$ROOT/results"
FRAGMENT_DIR="$(mktemp -d "$ROOT/results/.manual.XXXXXX")"
if [[ "${KEEP_FRAGMENTS:-0}" == "1" ]]; then
  printf '  调试：保留片段目录 %s\n' "$FRAGMENT_DIR"
else
  trap 'rm -rf "$FRAGMENT_DIR"' EXIT
fi
export FRAGMENT_DIR

# compare_endpoints.py 的参数写成「每行一个」的文件，子步骤用 mapfile 读成数组。
# 这样中文、空格、引号都不会被二次拆分，也不需要 eval。
COMPARE_ARGS_FILE="$FRAGMENT_DIR/compare.args"
: > "$COMPARE_ARGS_FILE"
add_carg() { printf '%s\n' "$1" >> "$COMPARE_ARGS_FILE"; }
[[ -n "$C_PROMPT" ]]     && { add_carg --prompt; add_carg "$C_PROMPT"; }
[[ -n "$C_SUITE" ]]      && { add_carg --suite; add_carg "$C_SUITE"; }
[[ -n "$C_SELF_LABEL" ]] && { add_carg --self-label; add_carg "$C_SELF_LABEL"; }
[[ "$C_INTERACTIVE" == "1" ]] && add_carg --interactive
[[ "$C_NO_THINKING" == "1" ]] && add_carg --no-thinking
export COMPARE_ARGS_FILE
# 给演练打印用的可读摘要
COMPARE_ARGS_SUMMARY="$(paste -sd' ' "$COMPARE_ARGS_FILE" 2>/dev/null || true)"
export COMPARE_ARGS_SUMMARY

printf '\033[1;36m========== 03 层：人工体验准备 ==========\033[0m\n'
printf '  代理入口：http://%s:%s/v1\n' "$PROXY_HOST" "$PROXY_PORT"
printf '  代理命令：%s　快照命令：%s　对比：%s\n' \
  "$PROXY_CMD" "$SNAPSHOT_CMD" "$([[ "$ENABLE_COMPARE" == "1" ]] && echo 启用 || echo 关闭)"
if [[ "$DRY_RUN" == "1" ]]; then
  printf '  \033[1;33m*** 演练模式：不起停代理、不写快照、不发模型请求 ***\033[0m\n'
fi

FAILED_STEPS=0
run_step() {
  local script="$1" label="$2" rc=0
  printf '\n\033[1;36m######## %s ########\033[0m\n' "$label"
  bash "$SCRIPT_DIR/03/$script" 2>&1 | tee -a "$FRAGMENT_DIR/run.log"
  rc=${PIPESTATUS[0]}
  if [[ "$rc" -ne 0 ]]; then
    FAILED_STEPS=$((FAILED_STEPS + 1))
    printf '  \033[1;31m步骤失败（rc=%d）：%s\033[0m\n' "$rc" "$label"
  fi
}

run_step 01_start_proxy.sh         "03/01 代理生命周期"
run_step 02_sync_api_snapshot.sh   "03/02 API 快照同步"
run_step 03_compare_endpoints.sh  "03/03 人工体验入口指引"

# ---- 汇总报告 ----
GENERATED_AT="$(date -Is)"
OUT_JSON="$ROOT/results/03-manual-latest.json"
"$PY" - "$FRAGMENT_DIR" "$OUT_JSON" "$GENERATED_AT" "$DRY_RUN" "$PROXY_CMD" "$SNAPSHOT_CMD" > /dev/null <<'PY'
import glob, json, os, sys
frag_dir, out, generated_at, dry_run, proxy_cmd, snap_cmd = sys.argv[1:]
steps = []
for path in sorted(glob.glob(os.path.join(frag_dir, "03_0[1-3].json"))):
    try:
        with open(path, encoding="utf-8") as fh:
            steps.append(json.load(fh))
    except Exception:
        pass
statuses = [str(s.get("status", "fail")) for s in steps]
overall = "fail" if "fail" in statuses else ("warn" if "warn" in statuses else "pass")
payload = {
    "generated_at": generated_at,
    "layer": "03_manual_test",
    "dry_run": dry_run == "1",
    "proxy_cmd": proxy_cmd,
    "snapshot_cmd": snap_cmd,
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

printf '\n\033[1;36m========== 03 层汇总 ==========\033[0m\n'
printf '  模式  ：%s\n' "$([[ "$DRY_RUN" == "1" ]] && echo 'dry-run 演练' || echo '真跑（默认只读）')"
printf '  总体  ：%s\n' "$SUMMARY"
printf '  报告  ：%s\n' "$OUT_JSON"
printf '  下一步：bash scripts/04_benchmark.sh（待实现）\n'

if [[ "$SUMMARY" == "fail" || "$FAILED_STEPS" -gt 0 ]]; then
  exit 1
fi
exit 0
