#!/usr/bin/env bash
# ============================================================
# 00 层子步骤 04：已存在 GPU 实例时的远端就绪检查（可选，只读）
#
# 设计原则：00 层主要发生在「买机器之前」。如果此时已经有实例，
# 就顺手通过 SSH 跑一次 scripts/server/00_preflight.sh；没有实例则直接跳过，
# 不把「找不到实例」当成失败。真正的远端体检仍由 02_setup_remote.sh 负责。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"

pf_sec "8. 远端就绪（可选）"

if [[ "${SKIP_REMOTE:-0}" == "1" ]]; then
  pf_line "已设置 SKIP_REMOTE=1，跳过"
elif [[ -n "${FRAGMENT_DIR:-}" && -f "$ROOT/results/preflight-selected.env" ]] \
     && [[ ! -f "$ROOT/secrets/gpu.env" && ! -f "$ROOT/secrets/aliyun.env" ]]; then
  pf_line "尚未确认已有实例，跳过（01_create_instance.sh 之后由 02_setup_remote.sh 执行）"
else
  ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
  GPU_ENV="${GPU_ENV:-$ROOT/secrets/gpu.env}"
  IP="${GPU_PUBLIC_ADDR:-${ALIYUN_PUBLIC_IP:-}}"
  if [[ -z "$IP" ]]; then
    [[ -f "$GPU_ENV" ]] && IP="$(grep '^GPU_PUBLIC_ADDR=' "$GPU_ENV" | tail -1 | cut -d= -f2-)"
  fi
  if [[ -z "$IP" ]]; then
    [[ -f "$ENV_FILE" ]] && IP="$(grep '^ALIYUN_PUBLIC_IP=' "$ENV_FILE" | tail -1 | cut -d= -f2-)"
  fi

  if [[ -z "$IP" ]]; then
    pf_line "没有实例公网 IP，跳过（这是 00 层的正常路径）"
  else
    KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"
    KEY_PATH="${KEY_PATH/#\~/$HOME}"
    if [[ ! -f "$KEY_PATH" ]]; then
      pf_warn "实例 IP=$IP，但本机没有私钥 $KEY_PATH，跳过远端检查"
    else
      pf_line "SSH 检查 $IP（只读）"
      if ssh -i "$KEY_PATH" -o BatchMode=yes -o ConnectTimeout=10 \
             -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
             -o LogLevel=ERROR "root@$IP" 'bash -s' \
             < "$ROOT/scripts/server/00_preflight.sh" 2>/dev/null; then
        pf_ok "远端只读预检完成"
      else
        pf_warn "SSH 预检未通过（安全组 / 密钥 / 实例状态？）—— 02_setup_remote.sh 会重试"
      fi
    fi
  fi
fi

if [[ -n "${FRAGMENT_DIR:-}" ]]; then
  pf_write_fragment "$FRAGMENT_DIR/00_04.json" "04_remote_readiness"
fi

pf_summary "远端就绪"
