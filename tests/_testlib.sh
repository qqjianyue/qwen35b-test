#!/usr/bin/env bash
# ============================================================
# 单元测试公共库（被 tests/test_*.sh source）
# ============================================================

TEST_PASS=0
TEST_FAIL=0
TEST_SKIP=0

t_ok()   { TEST_PASS=$((TEST_PASS+1)); printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
t_fail() { TEST_FAIL=$((TEST_FAIL+1)); printf '  \033[1;31m✘\033[0m %s\n' "$*"; }
t_info() { printf '  \033[1;36m·\033[0m %s\n' "$*"; }
t_skip() { TEST_SKIP=$((TEST_SKIP+1)); printf '  \033[1;33m○\033[0m SKIP %s\n' "$*"; }
t_head() { printf '\n\033[1;36m── %s\033[0m\n' "$*"; }

t_summary() {
  echo
  printf '\033[1;36m── %s 小结 ──\033[0m\n' "${TEST_NAME:-测试}"
  printf '  通过 %d，失败 %d，跳过 %d\n' "$TEST_PASS" "$TEST_FAIL" "$TEST_SKIP"
  if [[ "$TEST_FAIL" -gt 0 ]]; then
    printf '\033[1;31mFAIL\033[0m\n'
    return 1
  fi
  printf '\033[1;32mPASS\033[0m\n'
  return 0
}

# 找一个真正能用的 python（Windows 上 python3 常是微软商店占位程序）
t_pick_python() {
  for c in python3 python py; do
    if command -v "$c" >/dev/null 2>&1 && "$c" -c "import sys" >/dev/null 2>&1; then
      printf '%s' "$c"
      return 0
    fi
  done
  return 1
}

# ------------------------------------------------------------------ curl 的 Schannel 坑
# Windows 版 curl（Git for Windows 自带的 8.x）底层是 Schannel，不是 OpenSSL。
# 对自签 CA 它会因为查不到吊销状态而报：
#   schannel: CertGetCertificateChain trust error CERT_TRUST_REVOCATION_STATUS_UNKNOWN
# 解法（curl >= 7.87）：--ssl-revoke-best-effort
# 退化方案（curl >= 7.84）：--ssl-no-revoke
# Linux 上 curl 用 OpenSSL，本来就不查吊销，这两个参数也没有 —— 所以要探测。
CURL_TLS_OPTS=()
t_curl_init() {
  CURL_TLS_OPTS=()
  if curl --ssl-revoke-best-effort --version >/dev/null 2>&1; then
    CURL_TLS_OPTS+=(--ssl-revoke-best-effort)
  elif curl --ssl-no-revoke --version >/dev/null 2>&1; then
    CURL_TLS_OPTS+=(--ssl-no-revoke)
  fi
  if [[ ${#CURL_TLS_OPTS[@]} -gt 0 ]]; then
    t_info "curl TLS 附加参数：${CURL_TLS_OPTS[*]}（Windows Schannel 需要）"
  else
    t_info "curl 是 OpenSSL 版，不需要额外 TLS 参数"
  fi
}

t_curl() { curl "${CURL_TLS_OPTS[@]}" "$@"; }

# ------------------------------------------------------------------ openssl 包装
# Windows(Git Bash) 下 MSYS 会把 "-subj /C=CN/O=..." 这种以 / 开头的参数
# 当成 POSIX 路径改写掉（变成 D:/Program Files/Git/C=...），openssl 直接报错：
#   subject name is expected to be in the format /type0=value0/...
#
# ossl     普通 openssl，可以传绝对路径
# ossl_rel 只对这条命令关掉 MSYS 转换 —— 仅用于「相对路径 + -subj」的组合
#          （关掉转换后绝对路径反而打不开了，所以别混用）
ossl() { openssl "$@"; }
ossl_rel() { MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 openssl "$@"; }

# 本机 curl 是不是 Windows Schannel 版（决定主机名校验的行为）
t_curl_is_schannel() {
  curl --version 2>/dev/null | head -1 | grep -qi 'schannel'
}

# 起一个本地桩服务，把端口写到 $2 指定文件
# 用法：t_start_stub <http|https> <portfile> [额外参数...]
t_start_stub() {
  local mode="$1" portfile="$2"; shift 2
  local py; py="$(t_pick_python)" || return 1
  # 先删掉上一轮残留的端口文件，否则会读到旧端口（服务根本没起）
  rm -f "$portfile"
  "$py" "$TESTS_DIR/_stub_server.py" --mode "$mode" --portfile "$portfile" "$@" \
    >"$portfile.log" 2>&1 &
  STUB_PID=$!
  local i
  for i in $(seq 1 60); do
    [[ -s "$portfile" ]] && { cat "$portfile"; return 0; }
    kill -0 "$STUB_PID" 2>/dev/null || break
    sleep 0.2
  done
  return 1
}

t_stop_stub() {
  [[ -n "${STUB_PID:-}" ]] && kill "$STUB_PID" 2>/dev/null
  [[ -n "${STUB_PID:-}" ]] && wait "$STUB_PID" 2>/dev/null
  STUB_PID=""
  return 0
}

# 断言：文件里包含固定字符串
# 注意：file 可能来自进程替换 <(...)（是个 pipe 不是普通文件），
# 所以不能用 [[ -f ]] 判断，直接 grep。
t_assert_contains() {
  local file="$1" needle="$2" label="$3"
  if grep -qF -- "$needle" "$file" 2>/dev/null; then
    t_ok "$label"
  else
    t_fail "$label —— 期望包含：$needle"
    [[ -r "$file" ]] && sed 's/^/      | /' "$file" 2>/dev/null | head -40
    return 0
  fi
}

t_assert_not_contains() {
  local file="$1" needle="$2" label="$3"
  if grep -qF -- "$needle" "$file" 2>/dev/null; then
    t_fail "$label —— 不该包含：$needle"
    [[ -r "$file" ]] && sed 's/^/      | /' "$file" 2>/dev/null | head -40
  else
    t_ok "$label"
  fi
}

t_assert_eq() {
  local got="$1" want="$2" label="$3"
  if [[ "$got" == "$want" ]]; then
    t_ok "$label（= $want）"
  else
    t_fail "$label —— 期望 $want，实际 $got"
  fi
}

# 清理临时目录
t_cleanup() {
  [[ -n "${TEST_TMP:-}" && -d "$TEST_TMP" ]] && rm -rf "$TEST_TMP"
  return 0
}
