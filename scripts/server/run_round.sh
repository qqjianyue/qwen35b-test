#!/usr/bin/env bash
# ============================================================
# Qwen4-35B-A3B 测评 · 单轮完整跑通（指纹 → 起服务 → 自检 → 压测 → 测评 → 收尾）
#
# 用法：
#   bash scripts/server/run_round.sh fp8 fair     # 第一轮：FP8 权重，公平对比档
#   bash scripts/server/run_round.sh awq fair     # 第二轮：AWQ INT4 权重，公平对比档
#   bash scripts/server/run_round.sh fp8 capacity # 容量上限档（FP8：16K/8/0.95）
#   bash scripts/server/run_round.sh awq capacity # 容量上限档（AWQ：32K/32/0.90）
#
# 关键约束：fair 模式下两轮的 max-model-len / max-num-seqs / gpu-memory-utilization
# 必须完全一致，否则速度差里混了配置差，量化损失就不可分离了。
#
# 产出目录：$REPORT_DIR/round_<臂>_<模式>/
# ============================================================
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
MODEL_DIR="${MODEL_DIR:-$DATA_DIR/models}"
VENV_DIR="${VENV_DIR:-$DATA_DIR/venv}"
REPORT_DIR="${REPORT_DIR:-$DATA_DIR/reports}"
LOG_DIR="${LOG_DIR:-$DATA_DIR/logs}"
PORT="${PORT:-8000}"
API_KEY="${VLLM_API_KEY:-}"

ROUND="${1:-awq}"       # fp8 | awq
MODE="${2:-fair}"       # fair | capacity
PY="$VENV_DIR/bin/python"

log()  { printf '\033[1;36m[round]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[round] WARN:\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[round] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

case "$ROUND" in
  fp8) TAG="fp8" ;;
  awq) TAG="awq4" ;;
  *) die "未知轮次：$ROUND（可选：fp8 | awq）" ;;
esac

# ---- 两种模式的参数（fair 档两轮完全一致）----
case "$MODE" in
  fair)
    MAX_LEN=16384; MAX_SEQS=8;  UTIL=0.92
    log "模式：公平对比档（两轮完全一致：16K / 8 并发 / util 0.92）"
    ;;
  capacity)
    if [[ "$TAG" == "fp8" ]]; then MAX_LEN=16384; MAX_SEQS=8;  UTIL=0.95
    else                             MAX_LEN=32768; MAX_SEQS=32; UTIL=0.90; fi
    log "模式：容量上限档（$MAX_LEN / $MAX_SEQS 并发 / util $UTIL）"
    warn "容量档下两轮参数不同，速度数字不可直接比较"
    ;;
  *) die "未知模式：$MODE（可选：fair | capacity）" ;;
esac

OUT="$REPORT_DIR/round_${TAG}_${MODE}"
mkdir -p "$OUT" "$LOG_DIR"
TS="$(date +%Y%m%d_%H%M%S)"

log "轮次=$ROUND  臂名=$TAG  模式=$MODE  产出=$OUT"
echo

# ---------------------------------------------------------------- 0. 环境指纹
log "[0/5] 环境指纹（功耗上限 / PCIe / NUMA / 显存）"
set +e
bash "$(dirname "$0")/01_verify_env.sh" > "$OUT/env_${TS}.txt" 2>&1
ENV_RC=$?
set -e
if [[ "$ENV_RC" -ne 0 ]]; then
  warn "01_verify_env.sh 退出码 $ENV_RC，部分信息可能缺失"
fi
grep -iE 'L20|NVIDIA|PCIe|power|limit|NUMA|total' "$OUT/env_${TS}.txt" | head -20 || true
echo "  → $OUT/env_${TS}.txt"

# ---------------------------------------------------------------- 1. 权重检查
case "$ROUND" in
  fp8) MODEL="$MODEL_DIR/Qwen4-35B-A3B-FP8" ;;
  awq) MODEL="$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4-W4A16-ASYM-ngram-FP8" ;;
esac
[[ -d "$MODEL" ]] || die "模型目录不存在：$MODEL
  先执行：bash scripts/server/02_download_model.sh $ROUND"
SIZE_GIB="$(du -sh "$MODEL" 2>/dev/null | cut -f1 || echo '?')"
log "权重就绪：$MODEL（磁盘占用 $SIZE_GIB）"

# ---------------------------------------------------------------- 2. 起服务
log "[2/5] 启动 vLLM（$ROUND）"
# 03_serve.sh 里 fp8 分支会用 FP8_* 覆盖通用值，这里两套一起导出，
# 保证 fair 模式下两轮拿到的参数完全一致。
export MAX_MODEL_LEN="$MAX_LEN" MAX_NUM_SEQS="$MAX_SEQS" GPU_UTIL="$UTIL"
export FP8_MODEL_LEN="$MAX_LEN" FP8_SEQS="$MAX_SEQS" FP8_UTIL="$UTIL"
export VLLM_API_KEY="$API_KEY"
bash "$(dirname "$0")/03_serve.sh" "$ROUND" || die "服务启动失败"

# 记录本轮真实生效的启动参数（复现用）
{
  echo "round=$ROUND tag=$TAG mode=$MODE"
  echo "max_model_len=$MAX_LEN max_num_seqs=$MAX_SEQS gpu_memory_utilization=$UTIL"
  echo "kv_cache_dtype=fp8 speculative=mtp-1"
  echo "model_dir=$MODEL"
  echo "started_at=$(date -Is)"
} > "$OUT/launch_params_${TS}.txt"

# 记录 KV 池大小与显存占用（报告要用）
grep -iE "KV cache size|GPU KV|available KV|memory profiling|Maximum concurrency" \
  "$LOG_DIR/vllm_${ROUND}.log" 2>/dev/null | tail -8 > "$OUT/kv_pool_${TS}.txt" || true
if [[ -s "$OUT/kv_pool_${TS}.txt" ]]; then
  sed 's/^/  /' "$OUT/kv_pool_${TS}.txt"
else
  warn "没能从日志里抓到 KV 池信息，手动看 $LOG_DIR/vllm_${ROUND}.log"
fi

# ---------------------------------------------------------------- 3. 自检
log "[3/5] 健康检查（流式 / 思考 / 工具调用）"
set +e
"$PY" "$(dirname "$0")/04_health_check.py" \
  --base-url "http://127.0.0.1:${PORT}/v1" \
  --api-key "$API_KEY" \
  --model qwen4-35b-a3b 2>&1 | tee "$OUT/health_${TS}.txt" | tail -8
HEALTH_RC=${PIPESTATUS[0]}
set -e
if [[ "$HEALTH_RC" -ne 0 ]]; then
  warn "健康检查有失败项（退出码 $HEALTH_RC），继续跑完压测，但请在报告里注明"
  warn "常见原因：--reasoning-parser / --tool-call-parser 名字不对，看 $LOG_DIR/vllm_${ROUND}.log"
fi

# ---------------------------------------------------------------- 4. 压测
log "[4/5] 速度压测（并发 1,4,16）"
"$PY" "$(dirname "$0")/../bench/bench_serving.py" \
  --base-url "http://127.0.0.1:${PORT}/v1" \
  --api-key "$API_KEY" \
  --model qwen4-35b-a3b \
  --tag "$TAG" \
  --concurrency 1,4,16 \
  --input-tokens 2048 --output-tokens 512 \
  --num-prompts 20 \
  --out "$OUT/bench_${TS}.json"

# ---------------------------------------------------------------- 5. 测评
log "[5/5] 质量测评（与服务同机，只跑自建这一臂；官方臂在本地跑）"
# run_eval.py 会优先读配置文件，这里没有就回退到环境变量
export SELF_BASE_URL="http://127.0.0.1:${PORT}/v1"
export SELF_API_KEY="$API_KEY"
export SELF_MODEL="qwen4-35b-a3b"
set +e
"$PY" "$(dirname "$0")/../eval/run_eval.py" \
  --config /dev/null \
  --only self \
  --tag "$TAG" \
  --outdir "$OUT" 2>&1 | tee "$OUT/eval_log_${TS}.txt" | tail -20
EVAL_RC=${PIPESTATUS[0]}
set -e
if [[ "$EVAL_RC" -ne 0 ]]; then
  warn "测评脚本退出码 $EVAL_RC，详见 $OUT/eval_log_${TS}.txt"
fi

# ---------------------------------------------------------------- 收尾
log "完成。产出目录：$OUT"
echo
log "查看服务日志：tail -f $LOG_DIR/vllm_${ROUND}.log"
log "停服务：pkill -f 'vllm serve'   （或 systemctl stop qwen4-vllm）"
log "把结果拉回本地："
log "  rsync -avz root@<公网IP>:$OUT ./results/round_${TAG}_${MODE}/"
log "别忘了删数据盘 / 释放实例（抢占式也计费）"
