#!/usr/bin/env bash
# ============================================================
# Qwen4-35B-A3B 测评 · 消费级路线（llama.cpp + GGUF）
#
# 用途：这是"模拟真实消费级显卡"最贴近的跑法（5090 / 4090 + GGUF Q4_K_M）。
#       与 vLLM 路线的关键差异：
#         - PLE 20B 查表留在磁盘（--lazy-mode auto），不占显存、不占主机内存
#         - KV 缓存 8bit：--cache-type-k q8_0 --cache-type-v q8_0
#         - 投机解码用模型自带 MTP 头：--spec-type draft-mtp
#         - NVFP4 KV 不可用（llama.cpp 目前最高 q8_0）
#
# 用法：
#   bash scripts/server/04_serve_gguf.sh q4km [端口]     # Q4_K_M
#   bash scripts/server/04_serve_gguf.sh iq4xs            # IQ4_XS（19.5GB 常驻）
#   bash scripts/server/04_serve_gguf.sh q4km 8000 --fg
#
# 前提：llama.cpp 需要支持 Qwen4 的版本（PR #33626，2026-12-03 合并）
#       用 release 之后的构建，或自行编译
# ============================================================
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
MODEL_DIR="${MODEL_DIR:-$DATA_DIR/models}"
LOG_DIR="${LOG_DIR:-$DATA_DIR/logs}"
QUANT="${1:-q4km}"
PORT="${2:-8000}"
shift 2 2>/dev/null || shift $# 2>/dev/null || true
FOREGROUND=0
for a in "$@"; do
  if [[ "$a" == "--fg" ]]; then FOREGROUND=1; fi
done

CTX="${CTX:-32768}"
NGPU="${NGPU:-99}"
API_KEY="${VLLM_API_KEY:-}"

log()  { printf '\033[1;36m[gguf]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[gguf] WARN:\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[gguf] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

command -v llama-server >/dev/null 2>&1 || die "找不到 llama-server，请先编译/安装支持 Qwen4 的 llama.cpp"

# ------------------------------------------------------------------ 模型文件定位
GGUF_DIR="$MODEL_DIR/GGUF"
case "$QUANT" in
  q4km)  MAIN_PAT="Qwen4-35B-A3B-MTP-Q4_K_M*.gguf"  ;;
  q4km-nomtp) MAIN_PAT="Qwen4-35B-A3B-Q4_K_M*.gguf" ;;
  iq4xs) MAIN_PAT="Qwen4-35B-A3B-IQ4_XS*.gguf"      ;;
  q5km)  MAIN_PAT="Qwen4-35B-A3B-MTP-Q5_K_M*.gguf"  ;;
  q6k)   MAIN_PAT="Qwen4-35B-A3B-MTP-Q6_K*.gguf"    ;;
  *) die "未知量化档：$QUANT（可选：q4km | q4km-nomtp | iq4xs | q5km | q6k）" ;;
esac

MAIN=$(ls -1 $GGUF_DIR/$MAIN_PAT 2>/dev/null | head -1)
[[ -n "$MAIN" ]] || die "找不到 GGUF 文件：$GGUF_DIR/$MAIN_PAT
  先执行：bash scripts/server/02_download_model.sh gguf"

MMPROJ=$(ls -1 $GGUF_DIR/mmproj-*.gguf 2>/dev/null | head -1 || true)

echo "主模型   : $MAIN"
echo "视觉投影 : ${MMPROJ:-（无，纯文本模式）}"
echo "上下文   : $CTX"
echo "KV 精度  : q8_0（8bit）"
echo

# ------------------------------------------------------------------ 启动
CMD=( llama-server -m "$MAIN"
      -c "$CTX"
      -ngl "$NGPU"
      --jinja                    # 启用 chat template / 工具调用
      --flash-attn on
      --cache-type-k q8_0
      --cache-type-v q8_0
      --lazy-mode auto           # PLE 查表留在磁盘按需读（务必保持默认）
)

if [[ -n "$MMPROJ" ]]; then
  CMD+=( --mmproj "$MMPROJ" )
fi

# MTP 投机解码（用模型自带的 MTP 头）
if [[ "$QUANT" == *mtp* ]]; then
  CMD+=( --spec-type draft-mtp --spec-draft-n-max 2 )
  log "已启用 MTP 投机解码（--spec-type draft-mtp）"
fi

CMD+=( --host 0.0.0.0 --port "$PORT" )
if [[ -n "$API_KEY" ]]; then CMD+=( --api-key "$API_KEY" ); fi

mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/llama_${QUANT}.log"

if [[ "$FOREGROUND" -eq 1 ]]; then
  log "前台启动，日志同时写入 $LOG"
  exec "${CMD[@]}" 2>&1 | tee -a "$LOG"
else
  log "后台启动，日志：$LOG"
  nohup "${CMD[@]}" >> "$LOG" 2>&1 &
  PID=$!
  echo "$PID" > "$LOG_DIR/llama_${QUANT}.pid"
  log "PID=$PID，等待就绪…"
  for i in $(seq 1 120); do
    if curl -sf "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
      log "服务已就绪（耗时约 $((i*5)) 秒）"
      log "自检：python3 scripts/server/04_health_check.py --base-url http://127.0.0.1:${PORT}/v1"
      exit 0
    fi
    if ! kill -0 "$PID" 2>/dev/null; then
      echo "---- 日志尾部 ----"; tail -40 "$LOG"; die "llama-server 已退出"
    fi
    sleep 5
  done
  echo "---- 日志尾部 ----"; tail -40 "$LOG"
  die "10 分钟仍未就绪"
fi
