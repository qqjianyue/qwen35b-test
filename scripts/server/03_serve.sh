#!/usr/bin/env bash
# ============================================================
# Qwen4-35B-A3B 测评 · 启动 vLLM 服务
# 用法：
#   bash scripts/server/03_serve.sh awq        # 主配置
#   bash scripts/server/03_serve.sh awq --fg  # 前台运行（看日志）
#   bash scripts/server/03_serve.sh fp8        # 质量基准
#   bash scripts/server/03_serve.sh awq-bf16ple
#   bash scripts/server/03_serve.sh nomtp      # 配置 D：关掉投机解码
#
# HTTPS（自签证书：本地生成 → 上传服务器 → vLLM 直接起 TLS）：
#   TLS_ENABLED=1 TLS_DIR=/data/certs bash scripts/server/03_serve.sh fp8
#   等价于额外带：
#     --ssl-certfile /data/certs/server.crt --ssl-keyfile /data/certs/server.key
#   健康检查走 https://127.0.0.1:8000/health 并用 ca.crt 验签
#   （证书 SAN 里必须含 127.0.0.1 —— 04_make_certs.sh 已默认加上）
#
# 调试：
#   bash scripts/server/03_serve.sh fp8 --print-cmd   # 只打印组装好的命令，不启动
# ============================================================
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
MODEL_DIR="${MODEL_DIR:-$DATA_DIR/models}"
VENV_DIR="${VENV_DIR:-$DATA_DIR/venv}"
LOG_DIR="${LOG_DIR:-$DATA_DIR/logs}"
PORT="${PORT:-8000}"
API_KEY="${VLLM_API_KEY:-}"
# 上下文上限（token）。默认 256K = 262144。
# 模型 max_position_embeddings=1048576，256K 在允许范围内；本模型 40 层里只有 10 层
# full attention 存 KV（其余是 linear attention），fp8 下每 token ≈21.9 KiB，
# 一条跑满 256K 约占 5.5 GiB，按 0.93 利用率（KV 池 ≈12.9 GiB）可并发约 2 条。
# ⚠️ 引擎构建期参数，改完必须重启服务才生效，无运行时接口。
MAX_MODEL_LEN="${MAX_MODEL_LEN:-262144}"
# 显存利用率。0.93 → 预算 44.39×0.93 ≈ 41.28 GiB，扣掉权重+激活峰值+图后
# KV 池约 12.9 GiB（0.90 时是 11.59 GiB），256K 单条 5.5 GiB 仍是并发 2 条，
# 但 32K 短请求的并发从 17 条升到约 19 条。留 3.1 GiB 给驱动与抖动。
GPU_UTIL="${GPU_UTIL:-0.93}"
# 并发序列上限 = 8：编程智能体场景（1 主会话 + 3~5 并行子代理/工具调用）。
# 不再往上是 KV 先撞墙（0.93 下池子 12.9 GiB，256K 单条 5.5 GiB 只放 2 条、128K 放 4 条），
# 设更大只会让调度器多塞长序列、触发 Preemption 重算，延迟反而变差。
# 纯短请求吞吐压测时可临时覆盖：MAX_NUM_SEQS=19
MAX_NUM_SEQS="${MAX_NUM_SEQS:-8}"
# CUDA graph 最大捕获 batch（单位是 token，不是序列）。
# ⚠️ 开了 MTP-1 时每序列每步喂 2 个 token，所以上限 = MAX_NUM_SEQS × 2 = 16；
#    低于这个值，满并发那档会掉出图、回退 eager，正好打在最热路径上。
#    图本身只占 0.2 GiB 量级，调小省的是启动捕获时间，不是显存。
CUDA_GRAPH_SIZE="${CUDA_GRAPH_SIZE:-$((MAX_NUM_SEQS * 2))}"
ENABLE_MTP="${ENABLE_MTP:-1}"
# 等待服务就绪的最长时间（秒）。56GB 权重首次加载 + CUDA graph 捕获可能很慢，
# 默认 30 分钟；用 READY_TIMEOUT_S 覆盖。
READY_TIMEOUT_S="${READY_TIMEOUT_S:-1800}"
READY_INTERVAL_S="${READY_INTERVAL_S:-5}"

# 对象存储直读（权重不落本机盘）：
#   MODEL_URI=s3://<bucket>/<prefix>  bash scripts/server/03_serve.sh awq
# 走 vLLM 的 runai_streamer 从 S3/OSS 流式读权重；config/tokenizer 由 vLLM 的 s3 工具下载到
# 本地缓存（几十 KB）。需要先装依赖：uv pip install "runai-model-streamer[s3]"
# 环境变量见 scripts/_legacy/server/08_serve_from_oss.sh（OSS 直读备选方案，已归档）。
MODEL_URI="${MODEL_URI:-}"
LOAD_CONCURRENCY="${LOAD_CONCURRENCY:-16}"

# HTTPS 开关：TLS_ENABLED=1 时给 vLLM 加 --ssl-certfile/--ssl-keyfile
TLS_ENABLED="${TLS_ENABLED:-0}"
TLS_DIR="${TLS_DIR:-/data/certs}"

log()  { printf '\033[1;36m[serve]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[serve] WARN:\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[serve] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

CONFIG="${1:-awq}"; shift || true
FOREGROUND=0
PRINT_CMD=0
for a in "$@"; do
  if   [[ "$a" == "--fg" ]];       then FOREGROUND=1
  elif [[ "$a" == "--print-cmd" ]]; then PRINT_CMD=1
  fi
done

VLLM_BIN="$VENV_DIR/bin/vllm"
# vLLM 的 JIT（AWQ/marlin、Triton kernel）会 subprocess 调 `ninja`，
# 非登录 shell 里 PATH 不含 venv/bin 时会报 FileNotFoundError: 'ninja'。
export PATH="$VENV_DIR/bin:$PATH"
# 镜像里 /usr/local/cuda 指向 12.8，而 pip 装的 torch 是 cu130；
# flashinfer 之类做 JIT 时会"nvcc 12.8 + CUDA 13 头文件"撞车，报
#   "CUDA compiler and CUDA toolkit headers are incompatible"
# → 把 CUDA_HOME 对齐到 torch 用的版本（可用 CUDA_HOME 覆盖）。
if [[ -z "${CUDA_HOME:-}" ]] && [[ -d /usr/local/cuda-13.0 ]] \
   && "$VENV_DIR/bin/python" -c 'import torch,sys; sys.exit(0 if torch.version.cuda=="13.0" else 1)' 2>/dev/null; then
  export CUDA_HOME=/usr/local/cuda-13.0
  export PATH="$CUDA_HOME/bin:$PATH"
fi
[[ -x "$VLLM_BIN" ]] || die "vllm 不存在，先跑 00_bootstrap.sh"

# ------------------------------------------------------------------ 配置表
case "$CONFIG" in
  awq)
    MODEL="$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4"
    MODEL_LEN="$MAX_MODEL_LEN"; SEQS="$MAX_NUM_SEQS"; UTIL="$GPU_UTIL"
    ;;
  mxfp4)
    # OCP MXFP4（W4A16，32 元素块 E8M0 尺度，逐块 MSE 搜索，SQNR 18.897dB）
    # GPU 常驻约 23.64 GiB，PLE 表为官方 FP8 逐位一致版本（主机内存约 19GiB）
    # ⚠️ 依赖 vLLM 的 marlin_mxfp4 kernel，Ada(L20) 上若报 kernel 错，退回 awq 配置
    MODEL="$MODEL_DIR/Qwen4-35B-A3B-MXFP4"
    MODEL_LEN="$MAX_MODEL_LEN"; SEQS="$MAX_NUM_SEQS"; UTIL="$GPU_UTIL"
    ;;
  awq-bf16ple)
    MODEL="$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4-bf16ple"
    MODEL_LEN="$MAX_MODEL_LEN"; SEQS="$MAX_NUM_SEQS"; UTIL="$GPU_UTIL"
    ;;
  awq-asym)
    MODEL="$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4-ASYM"
    MODEL_LEN="$MAX_MODEL_LEN"; SEQS="$MAX_NUM_SEQS"; UTIL="$GPU_UTIL"
    ;;
  fp8)
    MODEL="$MODEL_DIR/Qwen4-35B-A3B-FP8"
    # 官方 FP8 权重 GPU 常驻约 36.96 GiB，48GB 卡上 KV 空间很紧 → 收窄上下文与并发
    # ⚠️ 这三个 FP8_* 会覆盖上面的 MAX_* / GPU_UTIL。
    #    run_round.sh 会把两套一起导出，保证 fair 模式下两轮参数完全一致；
    #    单独手跑 03_serve.sh fp8 时则用这里的默认值（16K / 8 / 0.95）。
    MODEL_LEN="${FP8_MODEL_LEN:-16384}"; SEQS="${FP8_SEQS:-8}"; UTIL="${FP8_UTIL:-0.95}"
    warn "臂 1（官方 FP8 权重）：48GB 卡上显存紧张，max-model-len=$MODEL_LEN, max-num-seqs=$SEQS"
    ;;
  nomtp)
    MODEL="$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4"
    MODEL_LEN="$MAX_MODEL_LEN"; SEQS="$MAX_NUM_SEQS"; UTIL="$GPU_UTIL"
    ENABLE_MTP=0
    ;;
  *)
    die "未知配置：$CONFIG（可选：awq | awq-asym | mxfp4 | awq-bf16ple | fp8 | nomtp）"
    ;;
esac

[[ -n "$MODEL_URI" ]] || [[ -d "$MODEL" ]] || die "模型目录不存在：$MODEL（先跑 02_download_model.sh）"
if [[ -n "$MODEL_URI" ]]; then
  MODEL="$MODEL_URI"
  if [[ "$MODEL_URI" == s3://* || "$MODEL_URI" == gs://* || "$MODEL_URI" == az://* ]]; then
    OBJECT_STORE=1
    log "对象存储直读模式：$MODEL（runai_streamer，并发 $LOAD_CONCURRENCY，本机不落权重）"
  else
    log "模型路径覆盖：$MODEL（本地路径，可能是 ossfs 挂载点）"
  fi
fi

# ------------------------------------------------------------------ chat template
# Qwen4-35B-A3B 的原生 tokenizer 不带 Jinja chat template（聊天协议是 tokenizer 里的
# 纯 Python 实现）。而 vLLM 的 chat 接口拿不到模板就直接抛 ChatTemplateResolutionError，
# 连 tokenizer.apply_chat_template 都不会去调 → 必须显式给一个模板。
#
# 优先级：
#   1) 模型自带 tokenizer_config.json 里带 chat_template → 不用管
#   2) 模型自带 tokenizer-compat/chat_template.jinja → **官方**兼容模板，首选
#   3) 仓库里的载体模板 chat_template_qwen4.jinja（兜底）
CHAT_TEMPLATE="${CHAT_TEMPLATE:-}"
if [[ -z "$CHAT_TEMPLATE" ]]; then
  HAS_TPL=0
  if [[ -f "$MODEL/tokenizer_config.json" ]]; then
    if grep -q '"chat_template"' "$MODEL/tokenizer_config.json" 2>/dev/null; then
      HAS_TPL=1
    fi
  fi
  if [[ "$HAS_TPL" -eq 0 ]]; then
    OFFICIAL="$MODEL/tokenizer-compat/chat_template.jinja"
    CARRIER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/chat_template_qwen4.jinja"
    if [[ -f "$OFFICIAL" ]]; then
      CHAT_TEMPLATE="$OFFICIAL"
      warn "原生 tokenizer 无 Jinja 模板 → 用模型自带的官方兼容模板 $OFFICIAL"
    elif [[ -f "$CARRIER" ]]; then
      CHAT_TEMPLATE="$CARRIER"
      warn "模型没带 chat_template → 用载体模板 $CARRIER"
    fi
  fi
fi

# ------------------------------------------------------------------ TLS
SCHEME="http"
CERT_FILE=""
KEY_FILE=""
if [[ "$TLS_ENABLED" == "1" ]]; then
  CERT_FILE="$TLS_DIR/server.crt"
  KEY_FILE="$TLS_DIR/server.key"
  [[ -f "$CERT_FILE" ]] || die "TLS 证书不存在：$CERT_FILE
  先跑：bash scripts/local/aliyun/04_make_certs.sh --ip <公网IP>
        bash scripts/local/aliyun/05_upload_certs.sh"
  [[ -f "$KEY_FILE" ]]  || die "TLS 私钥不存在：$KEY_FILE（05_upload_certs.sh 会一并上传）"
  [[ -r "$KEY_FILE" ]]  || die "TLS 私钥不可读：$KEY_FILE（当前用户没权限，跑 vLLM 的用户要能读）"
  SCHEME="https"
fi

# ------------------------------------------------------------------ parser 名称探测
# 不同 vLLM 版本支持的 parser 名不一样：0.31.0 里**没有** qwen4，
# reasoning 只有 qwen3，tool parser 只有 qwen3_coder / qwen3_xml / hermes 等。
# 传一个注册表里不存在的名字，vLLM 启动时会直接报错 —— 所以必须按**真实注册表**探测，
# 不是去 grep --help 的帮助文本（帮助文本里出现的词不等于可用）。
probe_parsers() {
  # 首选真实注册表（唯一可靠来源）
  if [[ -x "$VENV_DIR/bin/python" ]]; then
    local out
    out="$("$VENV_DIR/bin/python" - <<'PY' 2>/dev/null || true
try:
    from vllm.reasoning import ReasoningParserManager, register_lazy_reasoning_parsers
    try:
        register_lazy_reasoning_parsers()
    except Exception:
        pass
    print("REASONING=" + ",".join(sorted(ReasoningParserManager.list_registered())))
except Exception:
    print("REASONING=")
try:
    from vllm.tool_parsers import ToolParserManager
    print("TOOL=" + ",".join(sorted(ToolParserManager.list_registered())))
except Exception:
    print("TOOL=")
PY
)"
    if [[ -n "$out" ]]; then printf '%s\n' "$out"; return 0; fi
  fi
  # 退化路径：vllm serve --help 里出现的名字（不如注册表准，但比瞎猜强）
  local help names
  help="$($VLLM_BIN serve --help 2>/dev/null || true)"
  names="$(grep -oE '\b(qwen4|qwen3|qwen3_xml|qwen3_coder|hermes)\b' <<<"$help" \
           | sort -u | tr '\n' ',' | sed 's/,$//')"
  echo "REASONING=$names"
  echo "TOOL=$names"
}
pick_parser() {  # $1=偏好顺序(空格分隔) $2=可用名(逗号分隔) → 命中则打印，否则空
  local want
  for want in $1; do
    if [[ ",$2," == *",$want,"* ]]; then echo "$want"; return 0; fi
  done
  echo ""
}
PROBE="$(probe_parsers)"
REASONING_AVAIL="$(sed -n 's/^REASONING=//p' <<<"$PROBE")"
TOOL_AVAIL="$(sed -n 's/^TOOL=//p' <<<"$PROBE")"
REASONING_PARSER="${REASONING_PARSER:-$(pick_parser "qwen4 qwen3" "$REASONING_AVAIL")}"
# 工具解析器默认**不挂**。原因（2026-12-12 实测 vLLM 0.31.0）：
#   vLLM 的 qwen3 parser 引擎，标签和 Qwen4 完全一致 ——
#     THINK_START="<think>" / THINK_END="</think>"
#     TOOL_CALL_START="<tool_call>" / FUNC_PREFIX="<function="
#   但**参数体格式不同**：Qwen3 是 <parameter=k>v</parameter>，Qwen4 是 JSON。
#   基本验证用不到工具调用，硬挂反而可能把 JSON 参数解析坏。
#   需要工具调用时显式指定：TOOL_PARSER=qwen3_xml
TOOL_PARSER="${TOOL_PARSER:-}"
if [[ -z "$REASONING_PARSER" ]]; then
  warn "本机 vLLM 没有可用的 Qwen reasoning parser（可用：${REASONING_AVAIL:-无}）→ 不传 --reasoning-parser"
fi
if [[ -z "$TOOL_PARSER" ]] && [[ -n "$TOOL_AVAIL" ]]; then
  log "tool parser 可用：${TOOL_AVAIL}（默认不挂；需要请设 TOOL_PARSER=）"
fi
log "reasoning parser 可用：${REASONING_AVAIL:-无}"

# ------------------------------------------------------------------ 组装命令
CMD=(
  "$VLLM_BIN" serve "$MODEL"
  --served-model-name qwen4-35b-a3b
  --trust-remote-code
  --host 0.0.0.0
  --port "$PORT"
  --max-model-len "$MODEL_LEN"
  --gpu-memory-utilization "$UTIL"
  --kv-cache-dtype fp8
  --max-num-seqs "$SEQS"
  --max-num-batched-tokens 8192
  --max-cudagraph-capture-size "$CUDA_GRAPH_SIZE"
)
if [[ "${OBJECT_STORE:-0}" == "1" ]]; then
  CMD+=( --load-format runai_streamer
         --model-loader-extra-config "{\"concurrency\":$LOAD_CONCURRENCY}" )
fi
if [[ -n "$REASONING_PARSER" ]]; then
  CMD+=( --reasoning-parser "$REASONING_PARSER" )
fi
if [[ -n "$TOOL_PARSER" ]]; then
  CMD+=( --tool-call-parser "$TOOL_PARSER" --enable-auto-tool-choice )
fi
if [[ "$ENABLE_MTP" -eq 1 ]]; then
  CMD+=( --speculative-config '{"method":"mtp","num_speculative_tokens":1}' )
else
  log "已关闭 MTP 投机解码（配置 D 对照组）"
fi
if [[ -n "$API_KEY" ]]; then
  CMD+=( --api-key "$API_KEY" )
else
  warn "未设置 VLLM_API_KEY —— 若 8000 端口对公网开放，请务必设置"
fi
if [[ -n "$CHAT_TEMPLATE" ]]; then
  CMD+=( --chat-template "$CHAT_TEMPLATE" )
fi
if [[ "$TLS_ENABLED" == "1" ]]; then
  CMD+=( --ssl-certfile "$CERT_FILE" --ssl-keyfile "$KEY_FILE" )
fi

echo "配置      : $CONFIG"
echo "模型      : $MODEL"
echo "上下文    : $MODEL_LEN"
echo "KV dtype  : fp8"
echo "并发上限  : $SEQS"
echo "显存占用比: $UTIL"
echo "投机解码  : $([[ "$ENABLE_MTP" -eq 1 ]] && echo 'MTP-1' || echo '关闭')"
echo "parser    : reasoning=$REASONING_PARSER tool=$TOOL_PARSER"
echo "协议      : $SCHEME"
[[ "$TLS_ENABLED" == "1" ]] && echo "TLS       : $CERT_FILE / $KEY_FILE"
echo

# ------------------------------------------------------------------ 只打印命令
if [[ "$PRINT_CMD" -eq 1 ]]; then
  printf '%q ' "${CMD[@]}"
  printf '\n'
  exit 0
fi

# ------------------------------------------------------------------ 启动
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/vllm_${CONFIG}.log"

# 健康检查：https 时用 ca.crt 验签（证书 SAN 已含 127.0.0.1）
health_probe() {
  if [[ "$TLS_ENABLED" == "1" ]]; then
    curl -sf --cacert "$TLS_DIR/ca.crt" "https://127.0.0.1:${PORT}/health" >/dev/null 2>&1
  else
    curl -sf "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1
  fi
}

if [[ "$FOREGROUND" -eq 1 ]]; then
  log "前台启动，日志同时写入 $LOG"
  exec "${CMD[@]}" 2>&1 | tee -a "$LOG"
else
  log "后台启动，日志：$LOG"
  nohup "${CMD[@]}" >> "$LOG" 2>&1 &
  PID=$!
  echo "$PID" > "$LOG_DIR/vllm_${CONFIG}.pid"
  log "PID=$PID，等待服务就绪（最多 $(( READY_TIMEOUT_S / 60 )) 分钟，首次加载权重较慢）…"

  # 02 层通过 SSH 调用时，单条长连接等待 3~10 分钟可能被中间网络 RST，
  # 那会让调用方误判成「vLLM 起不来」，而远端进程其实还在正常加载。
  # SERVE_NO_WAIT=1 时只负责把服务拉起来就返回，就绪轮询交给调用方用短连接做。
  # 默认 0，保持旧脚本/run_round.sh 原有行为不变。
  if [[ "${SERVE_NO_WAIT:-0}" == "1" ]]; then
    log "SERVE_NO_WAIT=1：不在本会话等待就绪，由调用方轮询 /health"
    exit 0
  fi

  waited=0
  while [[ "$waited" -lt "$READY_TIMEOUT_S" ]]; do
    if health_probe; then
      log "服务已就绪（耗时约 ${waited} 秒）"
      log "服务地址：${SCHEME}://<公网IP>:${PORT}/v1"
      log "自检：python3 scripts/server/04_health_check.py --base-url ${SCHEME}://127.0.0.1:${PORT}/v1"
      exit 0
    fi
    if ! kill -0 "$PID" 2>/dev/null; then
      echo "---- 日志尾部 ----"; tail -40 "$LOG"; die "vLLM 进程已退出，见上方日志"
    fi
    sleep "$READY_INTERVAL_S"
    waited=$(( waited + READY_INTERVAL_S ))
  done
  echo "---- 日志尾部 ----"; tail -40 "$LOG"
  die "$(( READY_TIMEOUT_S / 60 )) 分钟仍未就绪"
fi
