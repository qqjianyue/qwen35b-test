#!/usr/bin/env bash
# ============================================================
# 单元测试 · vLLM 启动参数组装（03_serve.sh）
#
# 用假 vllm 桩替换真 vLLM，检查最终 argv：
#   1. TLS_ENABLED=1 时带 --ssl-certfile / --ssl-keyfile，路径正确
#   2. TLS_ENABLED=0 时不带任何 ssl 参数
#   3. fp8 配置的显存相关参数符合预期（16384 / 8 / 0.95）
#   4. 公共参数齐全（served-model-name / trust-remote-code / api-key / parser）
#   5. vLLM 只有 qwen3 parser 时自动退回 qwen3
#   6. TLS 开启但证书缺失 → 明确报错退出
#   7. --print-cmd 只打印命令不启动
#
# 全离线，不花钱。
# ============================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/.." && pwd)"
TEST_NAME="启动参数组装"
# shellcheck source=./_testlib.sh
source "$TESTS_DIR/_testlib.sh"

trap t_cleanup EXIT
TEST_TMP="$(mktemp -d 2>/dev/null || mktemp -d -t qwen4serve)"

SERVE="$ROOT/scripts/server/03_serve.sh"

# ------------------------------------------------------------------ 假 vllm
make_stub_vllm() {   # $1=桩目录  $2=help 里出现的 parser 串
  local dir="$1" parsers="$2"
  mkdir -p "$dir/bin"
  cat > "$dir/bin/vllm" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "serve" && "\$2" == "--help" ]]; then
  echo "  --reasoning-parser {$parsers}"
  echo "  --tool-call-parser {$parsers}"
  exit 0
fi
printf '%s\n' "\$@" > "\$ARGS_FILE"
exit 0
STUB
  chmod +x "$dir/bin/vllm"
}

BASE="$TEST_TMP/base"
make_stub_vllm "$BASE/venv" "qwen3,qwen4"
mkdir -p "$BASE/models/Qwen4-35B-A3B-FP8"
mkdir -p "$BASE/models/Qwen4-35B-A3B-AWQ-INT4"
mkdir -p "$BASE/certs"
printf -- '-----BEGIN CERTIFICATE-----\nstub\n-----END CERTIFICATE-----\n' > "$BASE/certs/server.crt"
printf -- '-----BEGIN PRIVATE KEY-----\nstub\n-----END PRIVATE KEY-----\n' > "$BASE/certs/server.key"

ARGS_FILE="$TEST_TMP/args.txt"
export ARGS_FILE

# ------------------------------------------------------------------ 1. HTTPS
t_head "TLS_ENABLED=1 → 组装出 ssl 参数"
: > "$ARGS_FILE"
DATA_DIR="$BASE" TLS_ENABLED=1 TLS_DIR="$BASE/certs" VLLM_API_KEY="test-key-123" \
  bash "$SERVE" fp8 --fg >"$TEST_TMP/run_tls.log" 2>&1
RC=$?
if [[ "$RC" -eq 0 && -s "$ARGS_FILE" ]]; then
  t_ok "03_serve.sh 正常执行并把 argv 交给了 vllm"
else
  t_fail "03_serve.sh 退出码 $RC"; cat "$TEST_TMP/run_tls.log"
fi
t_assert_contains "$ARGS_FILE" "--ssl-certfile"                "带 --ssl-certfile"
t_assert_contains "$ARGS_FILE" "--ssl-keyfile"                 "带 --ssl-keyfile"
t_assert_contains "$ARGS_FILE" "$BASE/certs/server.crt"         "certfile 路径正确"
t_assert_contains "$ARGS_FILE" "$BASE/certs/server.key"         "keyfile 路径正确"

# ------------------------------------------------------------------ 2. 明文
t_head "TLS_ENABLED=0 → 不带 ssl 参数"
: > "$ARGS_FILE"
DATA_DIR="$BASE" TLS_ENABLED=0 VLLM_API_KEY="test-key-123" \
  bash "$SERVE" fp8 --fg >"$TEST_TMP/run_plain.log" 2>&1
t_assert_not_contains "$ARGS_FILE" "--ssl-certfile" "明文模式不带 --ssl-certfile"
t_assert_not_contains "$ARGS_FILE" "--ssl-keyfile"  "明文模式不带 --ssl-keyfile"

# ------------------------------------------------------------------ 3/4. 公共参数
t_head "公共参数"
: > "$ARGS_FILE"
DATA_DIR="$BASE" TLS_ENABLED=1 TLS_DIR="$BASE/certs" VLLM_API_KEY="test-key-123" \
  bash "$SERVE" fp8 --fg >"$TEST_TMP/run_pub.log" 2>&1
t_assert_contains "$ARGS_FILE" "qwen4-35b-a3b"            "served-model-name = qwen4-35b-a3b"
t_assert_contains "$ARGS_FILE" "--trust-remote-code"      "带 --trust-remote-code"
t_assert_contains "$ARGS_FILE" "--api-key"                "带 --api-key"
t_assert_contains "$ARGS_FILE" "test-key-123"             "api-key 值正确"
t_assert_contains "$ARGS_FILE" "--kv-cache-dtype"         "带 --kv-cache-dtype"
t_assert_contains "$ARGS_FILE" "--speculative-config"     "带 --speculative-config（MTP）"
t_assert_contains "$ARGS_FILE" "--host"                   "带 --host"
t_assert_contains "$ARGS_FILE" "0.0.0.0"                  "host = 0.0.0.0"

# fp8 配置档（48GB 卡显存紧张 → 收窄）
t_assert_contains "$ARGS_FILE" "--max-model-len"          "带 --max-model-len"
t_assert_contains "$ARGS_FILE" "16384"                    "fp8 上下文 = 16384"
t_assert_contains "$ARGS_FILE" "--max-num-seqs"           "带 --max-num-seqs"
t_assert_contains "$ARGS_FILE" "8"                        "fp8 并发 = 8"
t_assert_contains "$ARGS_FILE" "--gpu-memory-utilization" "带 --gpu-memory-utilization"
t_assert_contains "$ARGS_FILE" "0.95"                     "fp8 显存占比 = 0.95"

# 解析器名
t_assert_contains "$ARGS_FILE" "--reasoning-parser"       "带 --reasoning-parser"
# 工具解析器默认不挂（Qwen4 的参数体是 JSON，vLLM 的 qwen3 引擎按 <parameter=> 解析，
# 硬挂反而可能把 JSON 参数解析坏）→ 默认不应出现
t_assert_not_contains "$ARGS_FILE" "--tool-call-parser"       "默认不挂 --tool-call-parser"
t_assert_not_contains "$ARGS_FILE" "--enable-auto-tool-choice" "默认不挂 --enable-auto-tool-choice"

# 显式指定 TOOL_PARSER 时才挂上
: > "$ARGS_FILE"
DATA_DIR="$BASE" TOOL_PARSER=qwen3_xml VLLM_API_KEY="k" \
  bash "$SERVE" fp8 --fg >"$TEST_TMP/run_tool.log" 2>&1
t_assert_contains "$ARGS_FILE" "--tool-call-parser"       "TOOL_PARSER 指定后带 --tool-call-parser"
t_assert_contains "$ARGS_FILE" "qwen3_xml"                 "tool parser 值正确"
t_assert_contains "$ARGS_FILE" "--enable-auto-tool-choice" "TOOL_PARSER 指定后带 --enable-auto-tool-choice"

# ------------------------------------------------------------------ 5. parser 回退
t_head "vLLM 只有 qwen3 parser 时自动回退"
FALLBACK="$TEST_TMP/fallback"
make_stub_vllm "$FALLBACK/venv" "qwen3"
mkdir -p "$FALLBACK/models/Qwen4-35B-A3B-FP8"
: > "$ARGS_FILE"
DATA_DIR="$FALLBACK" VLLM_API_KEY="k" bash "$SERVE" fp8 --fg >"$TEST_TMP/run_fb.log" 2>&1
if grep -q "^qwen3$" "$ARGS_FILE"; then
  t_ok "reasoning-parser 回退成 qwen3"
else
  t_fail "没有回退到 qwen3"; cat "$TEST_TMP/run_fb.log"
fi
if grep -A1 -- "--reasoning-parser" "$ARGS_FILE" | grep -qx "qwen3"; then
  t_ok "--reasoning-parser 的值就是 qwen3"
else
  t_fail "--reasoning-parser 的值不对"; grep -A1 -- "--reasoning-parser" "$ARGS_FILE"
fi

# ------------------------------------------------------------------ 6. 证书缺失
t_head "TLS 开启但证书缺失 → 明确报错"
NOCERT="$TEST_TMP/nocert"
make_stub_vllm "$NOCERT/venv" "qwen3,qwen4"
mkdir -p "$NOCERT/models/Qwen4-35B-A3B-FP8"
mkdir -p "$NOCERT/emptydir"
out="$(DATA_DIR="$NOCERT" TLS_ENABLED=1 TLS_DIR="$NOCERT/emptydir" bash "$SERVE" fp8 --fg 2>&1)"
rc=$?
if [[ "$rc" -ne 0 ]]; then
  t_ok "缺证书时退出码非 0（$rc）"
else
  t_fail "缺证书居然成功了"
fi
t_assert_contains <(printf '%s' "$out") "server.crt" "错误信息里点名了 server.crt"

# ------------------------------------------------------------------ 7. --print-cmd
t_head "--print-cmd 只打印命令，不启动"
: > "$ARGS_FILE"
out="$(DATA_DIR="$BASE" TLS_ENABLED=1 TLS_DIR="$BASE/certs" bash "$SERVE" fp8 --print-cmd 2>&1)"
if [[ ! -s "$ARGS_FILE" ]]; then
  t_ok "--print-cmd 没有真的启动 vllm"
else
  t_fail "--print-cmd 竟然启动了 vllm"
fi
t_assert_contains <(printf '%s' "$out") "--ssl-certfile" "--print-cmd 输出里有 --ssl-certfile"
t_assert_contains <(printf '%s' "$out") "--served-model-name" "--print-cmd 输出里有 --served-model-name"

t_summary
