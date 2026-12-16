#!/usr/bin/env bash
# ============================================================
# 02 层子步骤 07：本地基本验证（走公网 HTTPS + 自签 CA 验签）
# 对应旧 02_setup_remote.sh 的阶段 8；旧 scripts/local/smoke_api.py
# 受 WITH_MODEL / SKIP_SMOKE 控制
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/remote.sh"
remote_init

WITH_MODEL="${WITH_MODEL:-0}"
SKIP_SMOKE="${SKIP_SMOKE:-0}"

pf_sec "8. 本地基本验证（TLS 握手 / models / 非流式 / 流式）"
if [[ "$WITH_MODEL" != "1" ]]; then
  pf_line "未指定 --with-model，跳过本地验证（默认行为）"
  step_finish 07 "07_local_smoke" "本地基本验证"
  exit 0
fi
if [[ "$SKIP_SMOKE" == "1" ]]; then
  pf_line "--skip-smoke：跳过本地验证"
  step_finish 07 "07_local_smoke" "本地基本验证"
  exit 0
fi

API_KEY="${SELF_API_KEY:-}"
BASE_URL="https://${TARGET_IP:-<未创建实例>}:8000/v1"
pf_line "端点：$BASE_URL"
pf_line "CA 证书：$CERT_DIR/ca.crt"

if [[ "$DRY_RUN" == "1" ]]; then
  _dry_note "python scripts/local/smoke_api.py --base-url $BASE_URL --ca-cert $CERT_DIR/ca.crt --api-key <隐藏> --model qwen4-35b-a3b --check-negative"
  pf_line "演练：不发起 HTTPS 请求"
elif [[ -z "$API_KEY" || "$API_KEY" == 替换* ]]; then
  pf_warn "没有可用的 SELF_API_KEY（06 会生成），跳过本地验证"
elif [[ ! -f "$CERT_DIR/ca.crt" ]]; then
  pf_warn "本地 CA 证书不存在：$CERT_DIR/ca.crt —— 先跑 04 证书步骤"
else
  # 本机常挂 HTTP(S)_PROXY（如 127.0.0.1:10610），直连实例 EIP 时会被代理
  # 以 502 Bad Gateway 拒绝；把目标 IP 加进 NO_PROXY 才能走真实链路。
  NO_PROXY="${NO_PROXY:+$NO_PROXY,}$TARGET_IP"
  no_proxy="${no_proxy:+$no_proxy,}$TARGET_IP"
  export NO_PROXY no_proxy
  if "$PY" "$ROOT/scripts/local/smoke_api.py" \
      --base-url "$BASE_URL" \
      --ca-cert "$CERT_DIR/ca.crt" \
      --api-key "$API_KEY" \
      --model qwen4-35b-a3b \
      --check-negative; then
    pf_ok "本地基本验证全部通过"
  else
    pf_fail "本地基本验证失败 —— 上面有具体原因"
  fi
fi

step_finish 07 "07_local_smoke" "本地基本验证"
