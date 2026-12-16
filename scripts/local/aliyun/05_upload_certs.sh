#!/usr/bin/env bash
# ============================================================
# 把本地生成的证书上传到服务器，并核对 SAN 与实际公网 IP 是否一致
#
# 前置：
#   1. 实例已创建（secrets/aliyun.env 里有 ALIYUN_PUBLIC_IP）
#   2. 证书已在本地生成（04_make_certs.sh --ip <公网IP>）
#
# 远端落地目录：/data/certs
#   server.crt / server.key   vLLM 的 --ssl-certfile / --ssl-keyfile
#   ca.crt                    服务器端健康检查自签时用
#   client.crt / client.key   可选，mTLS 用
#
# 用法：
#   bash scripts/local/aliyun/05_upload_certs.sh
#   bash scripts/local/aliyun/05_upload_certs.sh --check   # 只核对不上传
# ============================================================
set -euo pipefail

# ------------------------------------------------------------------ MSYS 路径转换
# Windows 上用 Git Bash 跑时，MSYS 会把 scp 的 "root@1.2.3.4:/data/certs/x" 参数
# 里的 "/data/..." 当成本地路径改写成 "D:/Program Files/Git/data/..."，
# 结果传过去的是个不存在的目录。
# 只对 ssh/scp 这两条命令关掉转换（ssh/scp 都是 MSYS 程序，能直接吃 /d/... 这种路径）。
ssh_cmd() { MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 ssh "$@"; }
scp_cmd() { MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 scp "$@"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ENV_FILE="${ALIYUN_ENV_FILE:-$ROOT/secrets/aliyun.env}"
CERT_DIR="${QWEN4_CERT_DIR:-$ROOT/secrets/certs}"
REMOTE_CERT_DIR="${REMOTE_CERT_DIR:-/data/certs}"

CHECK_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m[upload]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[upload] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[[ -f "$ENV_FILE" ]] || die "找不到 $ENV_FILE"
# shellcheck source=../../_lib/common.sh
source "$ROOT/scripts/_lib/common.sh"
load_env_file "$ENV_FILE"

IP="${ALIYUN_PUBLIC_IP:-}"
[[ -n "$IP" ]] || die "$ENV_FILE 里没有 ALIYUN_PUBLIC_IP —— 先跑 01_create_instance.sh"

KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"
KEY_PATH="${KEY_PATH/#\~/$HOME}"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
[[ -f "$KEY_PATH" ]] && SSH_OPTS+=(-i "$KEY_PATH")
SSH_TARGET="root@$IP"

[[ -f "$CERT_DIR/server.crt" ]] || die "本地没有证书：$CERT_DIR/server.crt
  先跑：bash scripts/local/aliyun/04_make_certs.sh --ip $IP"

log "目标：$SSH_TARGET:$REMOTE_CERT_DIR"

# ------------------------------------------------------------------ 本地先核对
log "本地核对证书 SAN 是否含 $IP"
if command -v openssl >/dev/null 2>&1; then
  if openssl x509 -in "$CERT_DIR/server.crt" -noout -ext subjectAltName 2>/dev/null | grep -q "IP Address:$IP"; then
    ok "SAN 含公网 IP $IP"
  else
    die "证书 SAN 里没有 $IP —— 重新签发：
  bash scripts/local/aliyun/04_make_certs.sh --ip $IP --force"
  fi
  if ! openssl x509 -checkend 604800 -noout -in "$CERT_DIR/server.crt" >/dev/null 2>&1; then
    die "证书快过期了，重签：04_make_certs.sh --ip $IP --force"
  fi
else
  warn "本机没有 openssl，跳过本地核对"
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  log "--check：只核对，不上传"
  exit 0
fi

# ------------------------------------------------------------------ 上传
log "建远端目录"
ssh_cmd "${SSH_OPTS[@]}" "$SSH_TARGET" "mkdir -p '$REMOTE_CERT_DIR' && chmod 700 '$REMOTE_CERT_DIR'" \
  || die "建目录失败"

log "上传证书"
FILES=(server.crt server.key ca.crt)
[[ -f "$CERT_DIR/client.crt" ]] && FILES+=(client.crt client.key)
for f in "${FILES[@]}"; do
  scp_cmd "${SSH_OPTS[@]}" "$CERT_DIR/$f" "$SSH_TARGET:$REMOTE_CERT_DIR/$f" \
    || die "上传 $f 失败"
  ok "$f"
done

log "收紧权限并远端校验"
ssh_cmd "${SSH_OPTS[@]}" "$SSH_TARGET" "
  set -e
  chmod 600 '$REMOTE_CERT_DIR'/*.key 2>/dev/null || true
  chmod 644 '$REMOTE_CERT_DIR'/*.crt 2>/dev/null || true
  ls -l '$REMOTE_CERT_DIR'
  if command -v openssl >/dev/null 2>&1; then
    openssl verify -CAfile '$REMOTE_CERT_DIR/ca.crt' '$REMOTE_CERT_DIR/server.crt'
  fi
" || die "远端校验失败"

ok "证书已就位：$REMOTE_CERT_DIR"
echo
echo "  远端启动 vLLM 时会自动带上："
echo "    --ssl-certfile $REMOTE_CERT_DIR/server.crt --ssl-keyfile $REMOTE_CERT_DIR/server.key"
echo
echo "  本地客户端用 ca.crt 验签："
echo "    python scripts/local/smoke_api.py --base-url https://$IP:8000/v1 \\"
echo "        --ca-cert secrets/certs/ca.crt --api-key \"\$VLLM_API_KEY\""
