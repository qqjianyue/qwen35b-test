#!/usr/bin/env bash
# ============================================================
# 归档测试 · 旧 02_setup_remote.sh 的编排逻辑（全 mock，不连真服务器）
#
# 【已归档，不参与常规验证】被测脚本已移入 scripts/_legacy/，本测试随之归档：
#   - tests/run_all.sh 只扫描顶层 test_*.sh，不会运行本文件
#   - 需要追溯旧入口行为时可手动运行：bash tests/_legacy/test_setup_remote.sh
#   - 旧脚本已不再维护，本测试不要求通过
#
# 用假的 ssh/scp 顶替真的，逐阶段检查：
#   1. 阶段顺序：登录 → 同步 → 前提校验 → bootstrap → verify_env → 证书 → 服务
#   2. 远端命令里用的是同一个 REMOTE_DIR，且脚本路径正确
#   3. 证书阶段真的调了 04_make_certs.sh + 05_upload_certs.sh
#   4. --with-model 会走到「本地基本验证」这一步（桩服务没起 → 应该在这一步失败，
#      而不是更早的阶段失败）
#   5. 参数解析：--help 正常退出、未知参数退出码 2
#
# 测试期间会临时替换 secrets/aliyun.env 和 secrets/certs/，退出时自动还原。
# 全离线，不花钱。
# ============================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/../.." && pwd)"
TEST_NAME="远端编排（legacy 归档）"
# shellcheck source=../_testlib.sh
source "$TESTS_DIR/../_testlib.sh"

trap 'restore_state; t_cleanup' EXIT
TEST_TMP="$(mktemp -d 2>/dev/null || mktemp -d -t qwen4setup)"

SETUP="$ROOT/scripts/_legacy/local/aliyun/02_setup_remote.sh"
REAL_ENV="$ROOT/secrets/aliyun.env"
REAL_CERTS="$ROOT/secrets/certs"

restore_state() {
  return 0
}

# ------------------------------------------------------------------ 备份真实状态
# 注意：测试不再替换 secrets/aliyun.env，也不碰 secrets/certs
#       （用 ALIYUN_ENV_FILE / QWEN4_CERT_DIR 指向临时目录）
REAL_ENV_HASH=""
[[ -f "$REAL_ENV" ]] && REAL_ENV_HASH="$(cksum < "$REAL_ENV" | cut -d' ' -f1,2)"

# ------------------------------------------------------------------ 假 ssh / scp
MOCK_BIN="$TEST_TMP/bin"
mkdir -p "$MOCK_BIN"
MOCK_LOG="$TEST_TMP/ssh.log"
export MOCK_LOG
cat > "$MOCK_BIN/ssh" <<'MOCK'
#!/usr/bin/env bash
# 假 ssh：记录命令，回显 __ok__，把 stdin 吃掉
printf '%s\n' "ssh $*" >> "$MOCK_LOG"
cat > /dev/null 2>&1 || true
last="${!#}"
case "$last" in
  *'echo __ok__'*) echo "__ok__" ;;
esac
exit 0
MOCK
cat > "$MOCK_BIN/scp" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "scp $*" >> "$MOCK_LOG"
exit 0
MOCK
chmod +x "$MOCK_BIN/ssh" "$MOCK_BIN/scp"
export PATH="$MOCK_BIN:$PATH"

# ------------------------------------------------------------------ 假 aliyun.env
# 用 ALIYUN_ENV_FILE 指向临时文件 —— 不碰真实 secrets/aliyun.env
FAKE_ENV="$TEST_TMP/aliyun.env"
cat > "$FAKE_ENV" <<EOF
ALIYUN_REGION=cn-hangzhou
ALIYUN_ZONE=cn-hangzhou-b
ALIYUN_INSTANCE_TYPE=ecs.gn8is.4xlarge
ALIYUN_PUBLIC_IP=203.0.113.10
ALIYUN_SSH_KEY_PATH=$TEST_TMP/nonexistent_key
ALIYUN_ACCESS_KEY_ID=
ALIYUN_ACCESS_KEY_SECRET=
EOF
export ALIYUN_ENV_FILE="$FAKE_ENV"
# 证书目录也用临时的（QWEN4_CERT_DIR），完全不碰真实的 secrets/certs
export QWEN4_CERT_DIR="$TEST_TMP/certs"
t_info "用临时 env 文件：$FAKE_ENV"
t_info "用临时证书目录：$QWEN4_CERT_DIR"

# ------------------------------------------------------------------ 1. 参数解析
t_head "参数解析"
if bash "$SETUP" --help >"$TEST_TMP/help.log" 2>&1; then
  t_ok "--help 退出码 0"
else
  t_fail "--help 退出码非 0"
fi
t_assert_contains "$TEST_TMP/help.log" "--with-model" "--help 里列出了 --with-model"

bash "$SETUP" --no-such-flag >"$TEST_TMP/badflag.log" 2>&1
if [[ $? -eq 2 ]]; then
  t_ok "未知参数退出码 2"
else
  t_fail "未知参数退出码不是 2（应为 2）"
fi

# ------------------------------------------------------------------ 2. 阶段顺序
t_head "阶段顺序（--check-only 到第 3 步就停）"
: > "$MOCK_LOG"
bash "$SETUP" --check-only >"$TEST_TMP/check.log" 2>&1
CHECK_RC=$?
if [[ "$CHECK_RC" -eq 0 ]]; then
  t_ok "--check-only 正常退出"
else
  t_fail "--check-only 退出码 $CHECK_RC"; tail -20 "$TEST_TMP/check.log"
fi
t_assert_contains "$MOCK_LOG" "00_preflight.sh"   "调用了前提校验 00_preflight.sh"
t_assert_not_contains "$MOCK_LOG" "00_bootstrap.sh" "--check-only 不该装环境"
t_assert_not_contains "$MOCK_LOG" "04_make_certs"   "--check-only 不该签证书"

# ------------------------------------------------------------------ 3. 全流程（到第 6 步）
t_head "全流程到证书阶段"
: > "$MOCK_LOG"
bash "$SETUP" >"$TEST_TMP/full.log" 2>&1
FULL_RC=$?
if [[ "$FULL_RC" -eq 0 ]]; then
  t_ok "1~6 阶段正常走完"
else
  t_fail "退出码 $FULL_RC"; tail -30 "$TEST_TMP/full.log"
fi
t_assert_contains "$MOCK_LOG" "00_preflight.sh" "跑了前提校验"
t_assert_contains "$MOCK_LOG" "00_bootstrap.sh" "跑了环境安装"
t_assert_contains "$MOCK_LOG" "01_verify_env.sh" "跑了环境体检"
t_assert_contains "$MOCK_LOG" "/data/certs"      "证书上传到了 /data/certs"
t_assert_contains "$MOCK_LOG" "scp "             "用了 scp 传证书"

# 证书确实生成了（在临时目录里）
if [[ -f "$QWEN4_CERT_DIR/server.crt" && -f "$QWEN4_CERT_DIR/ca.crt" ]]; then
  t_ok "本地生成了 server.crt / ca.crt"
else
  t_fail "本地没生成证书"
fi
if openssl x509 -in "$QWEN4_CERT_DIR/server.crt" -noout -ext subjectAltName 2>/dev/null \
     | grep -q "IP Address:203.0.113.10"; then
  t_ok "证书 SAN 含实例公网 IP 203.0.113.10"
else
  t_fail "证书 SAN 里没有实例公网 IP"
fi

# ------------------------------------------------------------------ 4. --with-model
t_head "--with-model 走到本地验证"
: > "$MOCK_LOG"
bash "$SETUP" --with-model --serve-config awq >"$TEST_TMP/withmodel.log" 2>&1
WM_RC=$?
t_assert_contains "$MOCK_LOG" "02_download_model.sh awq" "按 --serve-config 下载对应权重"
t_assert_contains "$MOCK_LOG" "03_serve.sh awq"        "起的是 awq 配置的服务"
t_assert_contains "$MOCK_LOG" "TLS_ENABLED=1"      "远端带上了 TLS_ENABLED=1"
t_assert_contains "$MOCK_LOG" "TLS_DIR='/data/certs'" "远端指定了证书目录"
# 没有真的服务在跑，本地 smoke 应该失败 —— 关键是失败在这一步，而不是更早
t_assert_contains "$TEST_TMP/withmodel.log" "本地基本验证失败" "流程走到了「本地基本验证」这一步"
if [[ "$WM_RC" -ne 0 ]]; then
  t_ok "没有真服务时 --with-model 以非 0 退出（符合预期）"
else
  t_fail "--with-model 竟然成功了 —— mock 环境不该通过本地验证"
fi

# ------------------------------------------------------------------ 5. 恢复检查
t_head "真实配置未被污染"
restore_state
if [[ -n "$REAL_ENV_HASH" ]]; then
  now="$(cksum < "$REAL_ENV" | cut -d' ' -f1,2)"
  if [[ "$now" == "$REAL_ENV_HASH" ]]; then
    t_ok "secrets/aliyun.env 全程未被改动"
  else
    t_fail "secrets/aliyun.env 被测试污染了"
  fi
else
  t_info "原本没有 secrets/aliyun.env，跳过比对"
fi

t_summary
