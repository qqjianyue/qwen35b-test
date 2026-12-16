#!/usr/bin/env bash
# ============================================================
# 01 层子步骤 02：准备 SSH 密钥与 22 端口来源 IP
# 已有实例时跳过；新建时把决策写入 results/01-plan.env。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"
source "$ROOT/scripts/_lib/state.sh"

ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
PLAN_FILE="${PLAN_FILE:-$ROOT/results/01-plan.env}"
DRY_RUN="${DRY_RUN:-0}"
load_env_file "$ENV_FILE"

pf_sec "4. SSH 密钥与安全组来源 IP"

NEED_CREATE="$(state_get "$PLAN_FILE" PLAN_NEED_CREATE)"
if [[ "$NEED_CREATE" != "1" ]]; then
  pf_line "实例已存在，跳过密钥/安全组来源准备"
  if [[ -n "${FRAGMENT_DIR:-}" ]]; then pf_write_fragment "$FRAGMENT_DIR/01_02.json" "02_security_keypair"; fi
  pf_summary "密钥与安全组"
  exit 0
fi

SSH_KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"
SSH_KEY_PATH="${SSH_KEY_PATH/#\~/$HOME}"
PUB=""

if [[ -f "$SSH_KEY_PATH.pub" ]]; then
  PUB="$(cat "$SSH_KEY_PATH.pub" 2>/dev/null || true)"
  pf_ok "复用本机公钥：$SSH_KEY_PATH.pub"
elif [[ -n "${ALIYUN_PUBLIC_KEY:-}" ]]; then
  PUB="$ALIYUN_PUBLIC_KEY"
  pf_ok "使用 ALIYUN_PUBLIC_KEY"
elif [[ "$DRY_RUN" == "1" ]]; then
  pf_warn "dry-run：$SSH_KEY_PATH 不存在，真跑时会 ssh-keygen 生成"
else
  command -v ssh-keygen >/dev/null 2>&1 || { pf_fail "本机没有 ssh-keygen，且未配置 ALIYUN_PUBLIC_KEY"; }
  mkdir -p "$(dirname "$SSH_KEY_PATH")"
  if ssh-keygen -t ed25519 -f "$SSH_KEY_PATH" -N "" -C "aliyun-qwen4" >/dev/null 2>&1; then
    pf_ok "已生成密钥对：$SSH_KEY_PATH（私钥只在本机）"
    PUB="$(cat "$SSH_KEY_PATH.pub" 2>/dev/null || true)"
  else
    pf_fail "ssh-keygen 失败：$SSH_KEY_PATH"
  fi
fi
[[ "$PUB" == ssh-* ]] || pf_warn "公钥暂不可用（dry-run 正常）；真跑前必须能读到 ssh- 开头的公钥"

SSH_CIDR="${ALIYUN_SSH_SOURCE_CIDR:-}"
if [[ -z "$SSH_CIDR" || "$SSH_CIDR" == *"你的公网IP"* ]]; then
  DETECTED=""
  for u in "https://ifconfig.me" "https://ipv4.icanhazip.com" "https://ipinfo.io/ip"; do
    DETECTED="$(curl -4 -s --max-time 10 "$u" 2>/dev/null | tr -d '\r\n ' || true)"
    [[ -n "$DETECTED" && "$DETECTED" != *":"* ]] && break
  done
  if [[ -n "$DETECTED" && "$DETECTED" != *":"* ]]; then
    SSH_CIDR="$DETECTED/32"
    pf_ok "探测到本机公网 IPv4：$DETECTED → $SSH_CIDR"
  else
    pf_fail "探测不到公网 IPv4，请在 secrets/aliyun.env 填 ALIYUN_SSH_SOURCE_CIDR=1.2.3.4/32"
  fi
else
  pf_ok "SSH 来源 CIDR：$SSH_CIDR"
fi
if [[ "$SSH_CIDR" == "0.0.0.0/0" ]]; then
  pf_fail "拒绝 0.0.0.0/0 —— 等于把 SSH 开到全网"
fi

KEY_PAIR="${ALIYUN_KEY_PAIR_NAME:-qwen4-$(date +%Y%m%d)}"
pf_ok "密钥对名：$KEY_PAIR"

state_set "$PLAN_FILE" PLAN_SSH_KEY_PATH "$SSH_KEY_PATH"
state_set "$PLAN_FILE" PLAN_PUBLIC_KEY "$PUB"
state_set "$PLAN_FILE" PLAN_SSH_CIDR "$SSH_CIDR"
state_set "$PLAN_FILE" PLAN_KEY_PAIR "$KEY_PAIR"

if [[ -n "${FRAGMENT_DIR:-}" ]]; then
  pf_write_fragment "$FRAGMENT_DIR/01_02.json" "02_security_keypair"
fi
pf_summary "密钥与安全组"
