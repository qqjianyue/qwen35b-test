#!/usr/bin/env bash
# ============================================================
# 06 层子步骤 02：先停远端服务，再删机器
#
# 为什么先停：删实例时 vLLM 还在写日志/占显存，虽然不影响删除，但
# 先发 TERM 让它把日志 flush 掉，便于事后排查最后一段输出。
# 宽容：SSH 不通、实例已停都只警告，不阻塞销毁（销毁本身会把机器带走）。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

pf_sec "2. 停止远端服务"

STATUS="$(inst_status)"
if [[ -z "$STATUS" ]]; then
  pf_line "实例已不存在，跳过"
  inst_finish 06_02 "02_stop_service" "停止远端服务"
  exit 0
fi
if [[ "$STATUS" != "Running" ]]; then
  pf_line "实例状态 $STATUS（没有在跑的服务），跳过"
  inst_finish 06_02 "02_stop_service" "停止远端服务"
  exit 0
fi

STOP_SCRIPT="${FRAGMENT_DIR:-${TMPDIR:-/tmp}}/stop_service.sh"
cat > "$STOP_SCRIPT" <<'EOS'
set -u
if systemctl stop qwen4-vllm 2>/dev/null; then
  echo '  systemd：已停止 qwen4-vllm'
else
  echo '  systemd：没有 qwen4-vllm 单元（不是自启安装的）'
fi
pids="$(pgrep -f 'vllm serve' | tr '\n' ' ')"
if [ -n "$pids" ]; then
  echo "  进程：$pids → TERM"
  kill -TERM $pids 2>/dev/null
  sleep 5
  still="$(pgrep -f 'vllm serve' | tr '\n' ' ')"
  if [ -n "$still" ]; then
    echo "  仍在运行：$still → KILL"
    kill -KILL $still 2>/dev/null
  fi
else
  echo '  进程：没有 vllm serve 在跑'
fi
exit 0
EOS

if [[ "$DRY_RUN" == "1" ]]; then
  inst_run_script "$STOP_SCRIPT"
  pf_line "演练：未实际停止服务"
else
  if OUT="$(inst_run_script "$STOP_SCRIPT" 2>&1)"; then
    printf '%s\n' "$OUT" | sed 's/^/  /'
    pf_ok "远端服务已停止（不影响后续删除）"
  else
    pf_warn "SSH 不通或停止命令失败 —— 不阻塞销毁，继续"
  fi
fi

inst_finish 06_02 "02_stop_service" "停止远端服务"
