#!/usr/bin/env bash
# ============================================================
# 阿里云实例：第 3 步的编排入口
#   登录检验 → 同步项目 → 前提校验 → 装环境 → 体检 → HTTPS 证书 → (权重+服务+本地验证)
#
# 阶段：
#   1. 登录检验     等 SSH 通、验证密钥免密
#   2. 同步项目     把仓库同步到远端（rsync 缺失时自动降级 tar over ssh）
#   3. 前提校验     远端跑 00_preflight.sh（只读：GPU/驱动/内存/盘/下载源）
#   4. 环境与依赖   远端跑 00_bootstrap.sh（uv / venv / vLLM，全部走阿里云源）
#   5. 环境体检     远端跑 01_verify_env.sh（硬件指纹，产报告）
#   6. HTTPS 证书   本地生成（SAN 含实例公网 IP）→ 上传到 /data/certs → 远端校验
#   7. 权重+服务    [--with-model] 下载权重 → 起 HTTPS 服务 → 本地 smoke_api 验证
#
# 用法：
#   bash scripts/local/aliyun/02_setup_remote.sh                 # 1~6
#   bash scripts/local/aliyun/02_setup_remote.sh --check-only    # 只做 1~3，不装东西
#   bash scripts/local/aliyun/02_setup_remote.sh --no-bootstrap  # 跳过 4~5
#   bash scripts/local/aliyun/02_setup_remote.sh --with-model    # 1~7（最全：下权重+起服务+本地验证）
#   bash scripts/local/aliyun/02_setup_remote.sh --with-model --serve-config awq
#
# 幂等：每一步都能重复跑；已下好的权重、已签好的证书都会复用。
# ============================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# 允许用 ALIYUN_ENV_FILE 指向别的 env 文件（单元测试用，避免动真实配置）
ENV_FILE="${ALIYUN_ENV_FILE:-$ROOT/secrets/aliyun.env}"
ENDPOINTS_FILE="${ALIYUN_ENDPOINTS_FILE:-$ROOT/secrets/endpoints.env}"
CERT_DIR="$ROOT/secrets/certs"
REMOTE_DIR="${ALIYUN_REMOTE_DIR:-/root/qwen4-test}"
REMOTE_CERT_DIR="${REMOTE_CERT_DIR:-/data/certs}"

RUN_BOOTSTRAP=1
RUN_VERIFY=1
RUN_CERTS=1
RUN_MODEL=0
SERVE_CONFIG="awq"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-bootstrap)  RUN_BOOTSTRAP=0; RUN_VERIFY=0; shift ;;
    --check-only)    RUN_BOOTSTRAP=0; RUN_VERIFY=0; RUN_CERTS=0; RUN_MODEL=0; shift ;;
    --skip-certs)    RUN_CERTS=0; shift ;;
    --with-model)    RUN_MODEL=1; shift ;;
    --serve-config)  SERVE_CONFIG="$2"; shift 2 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m[setup]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[setup] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

[[ -f "$ENV_FILE" ]] || die "找不到 $ENV_FILE"
# shellcheck source=./_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
load_env_file "$ENV_FILE"
[[ -f "$ENDPOINTS_FILE" ]] && load_env_file "$ENDPOINTS_FILE"

IP="${ALIYUN_PUBLIC_IP:-}"
[[ -n "$IP" ]] || die "$ENV_FILE 里没有 ALIYUN_PUBLIC_IP —— 先跑 01_create_instance.sh"

PY_BIN="$(pick_python)" || die "本机没有 python（用来跑 smoke_api.py）"

KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"
KEY_PATH="${KEY_PATH/#\~/$HOME}"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
if [[ -f "$KEY_PATH" ]]; then
  SSH_OPTS+=(-i "$KEY_PATH")
  ok "使用私钥 $KEY_PATH"
else
  warn "找不到私钥 $KEY_PATH —— 只能密码登录（脚本没法自动登录）"
fi
SSH_TARGET="root@$IP"
log "目标：$SSH_TARGET　远端目录：$REMOTE_DIR"

rssh() { ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$@"; }

# ------------------------------------------------------------------ 1. 登录检验
step "1. 登录检验"
SSH_OK=0
for i in $(seq 1 30); do
  if rssh 'echo __ok__' >/dev/null 2>&1; then SSH_OK=1; break; fi
  printf '\r  已尝试 %d/30 次…' "$i"
  sleep 10
done
echo
[[ "$SSH_OK" -eq 1 ]] || die "连不上 SSH。
  - 首次启动 cloud-init 还在跑，等两分钟再试
  - 检查安全组 SSH 规则（来源 IP 要和 ALIYUN_SSH_SOURCE_CIDR 一致）
  - 手动试：ssh $SSH_TARGET"
ok "SSH 免密登录正常"

RSOUT="$(rssh 'hostname; id -un; uptime -p' 2>/dev/null || true)"
ok "远端：$(printf '%s' "$RSOUT" | tr '\n' ' ')"

# ------------------------------------------------------------------ 2. 同步项目
step "2. 同步项目到远端"
EXCLUDES=(--exclude='secrets' --exclude='.git' --exclude='results' --exclude='runs'
          --exclude='__pycache__' --exclude='*.pyc' --exclude='.tools')
if command -v rsync >/dev/null 2>&1; then
  RSYNC_EX=()
  for e in "${EXCLUDES[@]}"; do RSYNC_EX+=(--exclude="${e#--exclude=}"); done
  rsync -avz "${RSYNC_EX[@]}" "$ROOT/" "$SSH_TARGET:$REMOTE_DIR/" || die "rsync 失败"
  ok "rsync 完成"
else
  warn "本机没有 rsync（Windows Git Bash 常见），改用 tar over ssh"
  TAR_EX=()
  for e in "${EXCLUDES[@]}"; do TAR_EX+=("--exclude=${e#--exclude=}"); done
  ( cd "$ROOT" && tar -cf - "${TAR_EX[@]}" . ) \
    | rssh "mkdir -p '$REMOTE_DIR' && tar -xf - -C '$REMOTE_DIR'" || die "同步失败"
  ok "tar over ssh 完成"
fi

# ------------------------------------------------------------------ 3. 前提校验
step "3. 远端前提校验（只读，不装任何东西）"
PREFLIGHT_RC=0
rssh "cd '$REMOTE_DIR' && bash scripts/server/00_preflight.sh" || PREFLIGHT_RC=$?
if [[ "$PREFLIGHT_RC" -eq 0 ]]; then
  ok "前提全部通过"
else
  warn "前提校验有失败项（上面标 ✘ 的）—— 不一定致命，但装环境前最好先解决"
  warn "常见原因：镜像没带 GPU 驱动 / 内存不够放 PLE 表 / 系统盘太小 / 下载源不通"
fi

if [[ "$RUN_BOOTSTRAP" -eq 0 ]]; then
  step "完成（--check-only：没装任何东西）"
  cat <<EOF
  远端目录：$REMOTE_DIR
  下一步（确认没问题后）：
    bash scripts/local/aliyun/02_setup_remote.sh
EOF
  exit 0
fi

# ------------------------------------------------------------------ 4. 环境与依赖
step "4. 远端装环境与依赖（uv / venv / vLLM，全部走阿里云源）"
log "这一步会下载几个 GB 的 Python 包，耐心等……"
rssh "cd '$REMOTE_DIR' && bash scripts/server/00_bootstrap.sh" \
  || die "bootstrap 失败 —— 看上面的日志
  常见原因：pip 源不通（脚本已自动指向 mirrors.aliyun.com）/ 磁盘满"
ok "bootstrap 完成"

# ------------------------------------------------------------------ 5. 环境体检
step "5. 远端环境体检（硬件指纹）"
rssh "cd '$REMOTE_DIR' && bash scripts/server/01_verify_env.sh" \
  || warn "verify_env 有非零退出码，但报告已经生成"
ok "体检结果在远端 /data/reports/ 下"

# ------------------------------------------------------------------ 6. HTTPS 证书
if [[ "$RUN_CERTS" -eq 1 ]]; then
  step "6. HTTPS 证书：本地生成 → 上传 → 远端校验"
  log "签发对象：实例公网 IP $IP（SAN 里还会带 127.0.0.1 / localhost）"
  bash "$ROOT/scripts/local/aliyun/04_make_certs.sh" --ip "$IP" \
    || die "本地生成证书失败（需要 openssl）"
  ok "本地证书就绪：$CERT_DIR"

  bash "$ROOT/scripts/local/aliyun/05_upload_certs.sh" \
    || die "上传证书失败 —— 看上面的日志
  常见原因：安全组没放行 22 / 私钥路径不对 / /data 目录不存在"
  ok "证书已上传到 $REMOTE_CERT_DIR"
else
  step "6. 跳过 HTTPS 证书（--skip-certs）"
fi

if [[ "$RUN_MODEL" -eq 0 ]]; then
  step "完成（1~6）"
  cat <<EOF
  下一轮：下载权重 + 起 HTTPS 服务 + 本地验证
    bash scripts/local/aliyun/02_setup_remote.sh --with-model --serve-config $SERVE_CONFIG
EOF
  exit 0
fi

# ------------------------------------------------------------------ 7. 权重 + 服务 + 本地验证
step "7. 下载权重（$SERVE_CONFIG）"
log "这一步会拉几十 GB，耐心等……（ModelScope 优先，不在则退 hf-mirror）"
rssh "cd '$REMOTE_DIR' && bash scripts/server/02_download_model.sh $SERVE_CONFIG" \
  || die "权重下载失败 —— 看上面的日志"
ok "权重就绪"

# ---- API key：从 secrets/endpoints.env 取，没有就生成一个写回去
API_KEY="${SELF_API_KEY:-}"
if [[ -z "$API_KEY" ]] || [[ "$API_KEY" == 替换* ]]; then
  API_KEY="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  log "生成新的 API key 并写入 $ENDPOINTS_FILE"
  if [[ -f "$ENDPOINTS_FILE" ]]; then
    cp "$ENDPOINTS_FILE" "$ENDPOINTS_FILE.bak"
    "$PY_BIN" - "$ENDPOINTS_FILE" "$API_KEY" <<'PYEOF' 2>/dev/null || true
import re, sys
path, key = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8").read()
if re.search(r"^SELF_API_KEY=.*$", text, re.M):
    text = re.sub(r"^SELF_API_KEY=.*$", "SELF_API_KEY=" + key, text, flags=re.M)
else:
    text += "\nSELF_API_KEY=" + key + "\n"
open(path, "w", encoding="utf-8").write(text)
PYEOF
  else
    printf '# 自建端点配置\nSELF_BASE_URL=https://%s:8000/v1\nSELF_API_KEY=%s\nSELF_MODEL=qwen4-35b-a3b\n' \
      "$IP" "$API_KEY" > "$ENDPOINTS_FILE"
  fi
  ok "API key 已写入 $ENDPOINTS_FILE"
fi
export SELF_API_KEY="$API_KEY"

# ---- key 写到服务器上的文件（走 stdin，不经过命令行 → 不会出现在 ps 里）
log "把 API key 写到服务器（权限 600，不走命令行）"
printf 'export VLLM_API_KEY=%s\n' "$API_KEY" \
  | rssh "umask 077 && cat > /root/.qwen4_api_key" \
  || die "写 API key 失败"
ok "服务器端 key 就位：/root/.qwen4_api_key"

step "7b. 起 HTTPS 服务（TLS，证书在 $REMOTE_CERT_DIR）"
rssh "cd '$REMOTE_DIR' && . /root/.qwen4_api_key && \
      TLS_ENABLED=1 TLS_DIR='$REMOTE_CERT_DIR' \
      bash scripts/server/03_serve.sh $SERVE_CONFIG" \
  || die "vLLM 起不来 —— 看上面的日志和远端 /data/logs/vllm_$SERVE_CONFIG.log"
ok "服务已就绪（HTTPS）"

step "8. 本地基本验证（走公网 HTTPS + CA 验签）"
"$PY_BIN" "$ROOT/scripts/local/smoke_api.py" \
  --base-url "https://$IP:8000/v1" \
  --ca-cert "$CERT_DIR/ca.crt" \
  --api-key "$API_KEY" \
  --model qwen4-35b-a3b \
  --check-negative \
  || die "本地基本验证失败 —— 上面有具体原因"

step "完成"
cat <<EOF
  服务地址：https://$IP:8000/v1
  CA 证书 ：$CERT_DIR/ca.crt
  API key ：$API_KEY（也在 $ENDPOINTS_FILE 里）

  验证完记得停机（省 GPU 费用，系统盘和权重都留着，之后能续跑）：
    bash scripts/local/aliyun/06_start_instance.sh --check     # 看状态
    aliyun ... ecs StopInstance --InstanceId <id> --StoppedMode StopCharging

  下次继续（权重只补缺失的部分）：
    bash scripts/local/aliyun/06_start_instance.sh
    bash scripts/local/aliyun/02_setup_remote.sh --with-model --serve-config awq

  实验全部做完、要彻底清干净时再释放：
    bash scripts/local/aliyun/03_destroy_instance.sh --no-snapshot --release-disk --cleanup --yes
EOF
