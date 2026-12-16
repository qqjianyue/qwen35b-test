#!/usr/bin/env bash
# ============================================================
# 本机驱动：让 GPU 实例上的 vLLM 直接从 OSS 流式读权重（本机不留 43G 权重）
#
# 用法：
#   bash scripts/local/aliyun/22_serve_from_oss.sh            # 从 OSS 起服务（默认 awq）
#   bash scripts/local/aliyun/22_serve_from_oss.sh local      # 退回本地盘模型起服务
#   bash scripts/local/aliyun/22_serve_from_oss.sh stop       # 停掉当前的 vLLM
#
# 凭据：从 secrets/access-token.env 读，装进 600 的临时文件 scp 过去，用完 shred。
#       全程不打印。
# ============================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=_common.sh
source "$HERE/_common.sh"

STATE="$ROOT/secrets/gpu.env"
KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"; KEY_PATH="${KEY_PATH/#\~/$HOME}"
BUCKET="${OSS_BUCKET:-qwen4-stage-ppj1mjuh}"
PREFIX="${OSS_PREFIX:-models/Qwen4-35B-A3B-AWQ-INT4}"
MODE="${1:-oss}"
log()  { printf '\033[1;36m[oss-serve]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[oss-serve] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

IP="$(grep -E '^GPU_PUBLIC_ADDR=' "$STATE" 2>/dev/null | tail -1 | cut -d= -f2-)"
[[ -n "$IP" ]] || die "secrets/gpu.env 里没有 GPU_PUBLIC_ADDR（先跑 20_gpu_access.sh）"

SSH=(ssh -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
     -o LogLevel=ERROR -o ServerAliveInterval=30 "root@$IP")
SCP=(scp -q -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

case "$MODE" in
  stop)
    "${SSH[@]}" 'pkill -f "[v]llm serve" && echo stopped || echo "没有在跑的 vllm"'
    exit 0
    ;;
  local)
    "${SSH[@]}" 'cd /root/qwen4 && nohup env TOOL_PARSER=qwen3_coder bash scripts/server/03_serve.sh awq > /root/serve.log 2>&1 & sleep 2; echo "已在后台启动（本地盘模型），日志 /root/serve.log"'
    exit 0
    ;;
  oss) ;;
  *) die "未知模式：$MODE（oss | local | stop）" ;;
esac

load_aliyun_credentials >/dev/null 2>&1 || die "没读到 AccessKey"
[[ -n "${ALIYUN_ACCESS_KEY_ID:-}" && -n "${ALIYUN_ACCESS_KEY_SECRET:-}" ]] || die "AccessKey 为空"

log "1/4 上传脚本"
"${SSH[@]}" 'mkdir -p /root/qwen4/scripts/server' || die "SSH 不通（$IP）"
"${SCP[@]}" "$ROOT/scripts/server/03_serve.sh"        "root@$IP:/root/qwen4/scripts/server/03_serve.sh" || die "scp 03 失败"
"${SCP[@]}" "$ROOT/scripts/server/08_serve_from_oss.sh" "root@$IP:/root/qwen4/scripts/server/08_serve_from_oss.sh" || die "scp 08 失败"
ok "03_serve.sh / 08_serve_from_oss.sh 已就位"

log "2/4 下发凭据（600，跑完 shred）"
TMPENV="$(mktemp)"; chmod 600 "$TMPENV"
{
  printf 'AWS_ACCESS_KEY_ID=%s\n'     "$ALIYUN_ACCESS_KEY_ID"
  printf 'AWS_SECRET_ACCESS_KEY=%s\n' "$ALIYUN_ACCESS_KEY_SECRET"
  printf 'OSS_BUCKET=%s\n'            "$BUCKET"
  printf 'OSS_PREFIX=%s\n'            "$PREFIX"
  printf 'RUNAI_STREAMER_CONCURRENCY=%s\n' "${RUNAI_STREAMER_CONCURRENCY:-16}"
} > "$TMPENV"
"${SCP[@]}" "$TMPENV" "root@$IP:/root/.oss_s3.env" || { rm -f "$TMPENV"; die "scp 凭据失败"; }
rm -f "$TMPENV"
"${SSH[@]}" 'chmod 600 /root/.oss_s3.env' && ok "凭据已下发"

log "3/4 停掉现有 vLLM"
# 注意：pkill -f 的模式别写成 "vllm serve" —— 这条 ssh 命令行本身就含这串字，
# 会把自己一起杀掉（表现为 ssh 直接断、后面步骤静默跳过）。用 [v] 规避自匹配。
"${SSH[@]}" 'pkill -f "[v]llm serve" 2>/dev/null; sleep 3; pgrep -f "[v]llm serve" >/dev/null && echo "还有残留进程" || echo "已清空"'

log "4/4 从 OSS 起服务（权重流式读，不落盘；首次约 3~6 分钟）"
"${SSH[@]}" 'set -a; . /root/.oss_s3.env; set +a; cd /root/qwen4 && \
  nohup env TOOL_PARSER=qwen3_coder bash scripts/server/08_serve_from_oss.sh awq >> /root/serve_oss.log 2>&1 & \
  echo "已在后台启动，日志 /root/serve_oss.log 与 /data/logs/vllm_awq.log"'

echo
log "随后可自查："
echo "  ssh -i $KEY_PATH root@$IP 'curl -s http://127.0.0.1:8000/v1/models'"
echo "  bash scripts/local/aliyun/22_serve_from_oss.sh stop   # 清理"