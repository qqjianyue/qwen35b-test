#!/usr/bin/env bash
# ============================================================
# 02 层子步骤 06：API key + 起 HTTPS 服务
# 对应旧 02_setup_remote.sh 的阶段 7b；旧 scripts/server/03_serve.sh
# 受 WITH_MODEL 控制（与权重准备同一开关，避免起了服务却没权重）
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/remote.sh"
remote_init

WITH_MODEL="${WITH_MODEL:-0}"
SERVE_CONFIG="${SERVE_CONFIG:-awq}"
SKIP_SERVICE="${SKIP_SERVICE:-0}"

pf_sec "7b. 起 HTTPS 服务（$SERVE_CONFIG）"
if [[ "$WITH_MODEL" != "1" ]]; then
  pf_line "未指定 --with-model，跳过起服务（默认行为）"
  step_finish 06 "06_start_service" "起服务"
  exit 0
fi
if [[ "$SKIP_SERVICE" == "1" ]]; then
  pf_line "--skip-service：跳过起服务"
  step_finish 06 "06_start_service" "起服务"
  exit 0
fi

pf_line "服务：https://${TARGET_IP:-<未创建实例>}:8000/v1"
pf_line "TLS 证书目录：$REMOTE_CERT_DIR　配置：$SERVE_CONFIG"

if [[ "$DRY_RUN" == "1" ]]; then
  _dry_note "读 $ENDPOINTS_FILE 的 SELF_API_KEY；没有则生成并写回（权限 600）"
  _dry_note "printf 'export VLLM_API_KEY=...' | ssh $SSH_TARGET 'umask 077 && cat > /root/.qwen4_api_key'"
  _dry_note "ssh $SSH_TARGET 'cd $REMOTE_DIR && . /root/.qwen4_api_key && TLS_ENABLED=1 TLS_DIR=$REMOTE_CERT_DIR bash scripts/server/03_serve.sh $SERVE_CONFIG'"
  pf_line "演练：不生成 key、不写 endpoints.env、不启动 vLLM"
else
  API_KEY="${SELF_API_KEY:-}"
  if [[ -z "$API_KEY" || "$API_KEY" == 替换* ]]; then
    API_KEY="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    pf_line "生成新的 API key 并写入 $ENDPOINTS_FILE"
    if [[ -f "$ENDPOINTS_FILE" ]]; then
      "$PY" - "$ENDPOINTS_FILE" "$API_KEY" <<'PYEOF' 2>/dev/null || true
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
        "$TARGET_IP" "$API_KEY" > "$ENDPOINTS_FILE"
    fi
    pf_ok "API key 已写入 $ENDPOINTS_FILE"
  else
    pf_ok "复用 $ENDPOINTS_FILE 里已有的 API key"
  fi

  # EIP / 实例重建后公网 IP 会变，BASE_URL 必须跟着同步，
  # 否则 03 层端点对比和 harness 会连到上一台机器的占位地址。
  EXPECTED_BASE="https://${TARGET_IP}:8000/v1"
  CUR_BASE="$(grep -E '^SELF_BASE_URL=' "$ENDPOINTS_FILE" 2>/dev/null | tail -1 | cut -d= -f2- || true)"
  if [[ "$CUR_BASE" != "$EXPECTED_BASE" ]]; then
    "$PY" - "$ENDPOINTS_FILE" "$EXPECTED_BASE" <<'PYEOF' || pf_warn "同步 SELF_BASE_URL 失败（不影响起服务）"
import re, sys
path, url = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8").read()
if re.search(r"^SELF_BASE_URL=.*$", text, re.M):
    text = re.sub(r"^SELF_BASE_URL=.*$", "SELF_BASE_URL=" + url, text, flags=re.M)
else:
    text += "\nSELF_BASE_URL=" + url + "\n"
open(path, "w", encoding="utf-8").write(text)
PYEOF
    pf_ok "已同步 SELF_BASE_URL → $EXPECTED_BASE（旧值 $CUR_BASE）"
  else
    pf_line "SELF_BASE_URL 已是 $EXPECTED_BASE"
  fi

  # key 走 stdin 写入，不经过 ssh 命令行 → 不出现在进程列表
  if printf 'export VLLM_API_KEY=%s\n' "$API_KEY" \
      | rssh "umask 077 && cat > /root/.qwen4_api_key"; then
    pf_ok "服务器端 key 就位：/root/.qwen4_api_key（600）"
  else
    pf_fail "写 API key 失败"
  fi

  HEALTH_CMD="curl -sf --cacert '$REMOTE_CERT_DIR/ca.crt' --max-time 5 https://127.0.0.1:8000/health >/dev/null 2>&1 && echo READY || echo MISSING"
  CUR_STATE="$(rssh_capture "$HEALTH_CMD" | tr -d '\r\n ')"

  if [[ "$CUR_STATE" == "READY" ]]; then
    pf_ok "远端 vLLM 已在运行，跳过重复启动（幂等）"
  else
    # 只把服务拉起来就返回，不在这条 SSH 连接里等 3~10 分钟。
    if rssh "cd '$REMOTE_DIR' && . /root/.qwen4_api_key && TLS_ENABLED=1 TLS_DIR='$REMOTE_CERT_DIR' SERVE_NO_WAIT=1 bash scripts/server/03_serve.sh $SERVE_CONFIG"; then
      pf_ok "vLLM 已后台启动"
    else
      pf_fail "启动命令返回非零 —— 看远端 /data/logs/vllm_$SERVE_CONFIG.log"
    fi

    # 用多次「短 SSH」轮询就绪，避免单条长连接被中间设备 RST 后误判失败。
    WAIT_S="${SERVICE_WAIT_S:-900}"
    INTERVAL=10
    waited=0
    READY=0
    while [[ "$waited" -lt "$WAIT_S" ]]; do
      st="$(rssh_capture "$HEALTH_CMD" | tr -d '\r\n ')"
      if [[ "$st" == "READY" ]]; then READY=1; break; fi
      printf '\r  等待 vLLM 就绪 %d/%ds …' "$waited" "$WAIT_S"
      sleep "$INTERVAL"
      waited=$(( waited + INTERVAL ))
    done
    echo
    if [[ "$READY" == "1" ]]; then
      pf_ok "服务已就绪（HTTPS，约 ${waited}s）"
    else
      pf_fail "等待 ${WAIT_S}s 仍未就绪 —— 看远端 /data/logs/vllm_$SERVE_CONFIG.log"
    fi
  fi
fi

step_finish 06 "06_start_service" "起服务"
