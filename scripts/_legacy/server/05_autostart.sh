#!/usr/bin/env bash
# ============================================================
# Qwen4-35B-A3B 测评 · 生成 systemd 开机自启（抢占式回收后自动恢复）
# 用法：bash scripts/server/05_autostart.sh [awq|awq-bf16ple|fp8|nomtp]
# ============================================================
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
MODEL_DIR="${MODEL_DIR:-$DATA_DIR/models}"
VENV_DIR="${VENV_DIR:-$DATA_DIR/venv}"
LOG_DIR="${LOG_DIR:-$DATA_DIR/logs}"
CONFIG="${1:-awq}"
PORT="${PORT:-8000}"
API_KEY="${VLLM_API_KEY:-}"

log() { printf '\033[1;36m[autostart]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[autostart] WARN:\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[autostart] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

case "$CONFIG" in
  awq)          MODEL="$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4-W4A16-ASYM-ngram-FP8"
                DEF_LEN=32768; DEF_SEQS=32; DEF_UTIL=0.90 ;;
  awq-bf16ple)  MODEL="$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4-W4A16-ASYM-bf16ple"
                DEF_LEN=32768; DEF_SEQS=32; DEF_UTIL=0.90 ;;
  fp8)          MODEL="$MODEL_DIR/Qwen4-35B-A3B-FP8"
                # 官方 FP8 权重常驻 36.96 GiB，48GB 卡上 KV 很紧 → 默认值必须收窄
                DEF_LEN=16384; DEF_SEQS=8;  DEF_UTIL=0.95 ;;
  nomtp)        MODEL="$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4-W4A16-ASYM-ngram-FP8"
                DEF_LEN=32768; DEF_SEQS=32; DEF_UTIL=0.90 ;;
  *) die "未知配置：$CONFIG" ;;
esac
[[ -d "$MODEL" ]] || die "模型目录不存在：$MODEL"

# 鉴权：systemd 的 Environment= 不做变量展开，ExecStart 里引用不到宿主机的
# VLLM_API_KEY，所以直接把 key 写进 unit（文件仅 root 可读）
if [[ -n "$API_KEY" ]]; then
  AUTH_LINE="  --api-key \"$API_KEY\" \\"
  log "鉴权：已把 --api-key 写入 unit"
else
  AUTH_LINE=""
  warn "未设置 VLLM_API_KEY —— 服务将无鉴权启动，8000 端口对公网可见，务必用安全组限制来源"
fi

UNIT=/etc/systemd/system/qwen4-vllm.service
mkdir -p "$LOG_DIR"

log "生成 $UNIT（配置=$CONFIG）"
cat > "$UNIT" <<EOF
[Unit]
Description=Qwen4-35B-A3B vLLM service (${CONFIG})
After=network-online.target local-fs.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$DATA_DIR
Environment="PATH=$VENV_DIR/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStartPre=/bin/bash -c 'until mountpoint -q $DATA_DIR; do echo "waiting for $DATA_DIR ..."; sleep 5; done'
ExecStart=$VENV_DIR/bin/vllm serve $MODEL \\
  --served-model-name qwen4-35b-a3b \\
  --trust-remote-code \\
  --host 0.0.0.0 \\
  --port $PORT \\
  --max-model-len \${MAX_MODEL_LEN:-$DEF_LEN} \\
  --gpu-memory-utilization \${GPU_UTIL:-$DEF_UTIL} \\
  --kv-cache-dtype fp8 \\
  --max-num-seqs \${MAX_NUM_SEQS:-$DEF_SEQS} \\
  --max-num-batched-tokens 8192 \\
  --max-cudagraph-capture-size 256 \\
  --reasoning-parser \${REASONING_PARSER:-qwen4} \\
  --tool-call-parser \${TOOL_PARSER:-qwen4} \\
  --enable-auto-tool-choice \\
  --speculative-config '{"method":"mtp","num_speculative_tokens":1}' \\
$AUTH_LINE
Restart=on-failure
RestartSec=20
StandardOutput=append:$LOG_DIR/vllm_autostart.log
StandardError=append:$LOG_DIR/vllm_autostart.log
TimeoutStartSec=1800
TimeoutStopSec=60

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable qwen4-vllm
log "已启用开机自启"
log ""
log "常用命令："
log "  systemctl status qwen4-vllm"
log "  systemctl restart qwen4-vllm"
log "  journalctl -u qwen4-vllm -f"
log "  curl -s http://127.0.0.1:$PORT/v1/models | head -c 400"
log ""
warn "注意：抢占式实例释放后系统盘会消失，systemd 配置也会丢失，需要重跑本脚本。"
warn "更省事的做法是在控制台给实例做自定义镜像。"
