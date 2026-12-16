#!/usr/bin/env bash
# ============================================================
# 单元测试 · HTTPS 证书链 + 本地 TLS 握手
#
# 覆盖：
#   1. 04_make_certs.sh 能生成 CA + 服务器证书，链验证通过
#   2. SAN 里含 127.0.0.1 / localhost（服务器本机健康检查要用）
#   3. 幂等：同样的 IP 再跑一次不重签（指纹不变）
#   4. 换了 IP 会重签
#   5. 本地起 HTTPS 桩服务：
#        带 --cacert 能连上
#        不带 CA 必须连不上（负向测试 —— 证明真在验签）
#        主机名不匹配必须连不上
#   6. smoke_api.py 对着桩服务能全部通过；不给 CA 时必须报错退出
#
# 全离线，不花钱。
# ============================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/.." && pwd)"
TEST_NAME="证书链与 TLS"
# shellcheck source=./_testlib.sh
source "$TESTS_DIR/_testlib.sh"

trap 't_stop_stub; t_cleanup' EXIT
TEST_TMP="$(mktemp -d 2>/dev/null || mktemp -d -t qwen4cert)"

CERT_DIR="$TEST_TMP/certs"
MAKE_CERTS="$ROOT/scripts/local/aliyun/04_make_certs.sh"
PY_BIN="$(t_pick_python)"

if ! command -v openssl >/dev/null 2>&1; then
  t_skip "没有 openssl，跳过整个证书测试"
  t_summary; exit $?
fi
if [[ -z "$(t_pick_python)" ]]; then
  t_skip "没有可用的 python，跳过整个证书测试"
  t_summary; exit $?
fi

# ------------------------------------------------------------------ 1. 生成
t_head "生成证书链"
if bash "$MAKE_CERTS" --out "$CERT_DIR" --ip 127.0.0.1 >"$TEST_TMP/make.log" 2>&1; then
  t_ok "04_make_certs.sh 执行成功"
else
  t_fail "04_make_certs.sh 执行失败"; cat "$TEST_TMP/make.log"; t_summary; exit 1
fi

for f in ca.crt ca.key server.crt server.key; do
  if [[ -s "$CERT_DIR/$f" ]]; then t_ok "生成 $f"; else t_fail "缺少 $f"; fi
done

# ------------------------------------------------------------------ 2. 链验证
t_head "证书链验证"
if ossl verify -CAfile "$CERT_DIR/ca.crt" "$CERT_DIR/server.crt" >/dev/null 2>&1; then
  t_ok "server.crt 由 ca.crt 签发，ossl verify 通过"
else
  t_fail "ossl verify 失败"
fi

if ossl x509 -in "$CERT_DIR/ca.crt" -noout -text | grep -q "CA:TRUE"; then
  t_ok "CA 证书 basicConstraints = CA:TRUE"
else
  t_fail "CA 证书缺 CA:TRUE"
fi

SAN="$(ossl x509 -in "$CERT_DIR/server.crt" -noout -ext subjectAltName 2>/dev/null)"
t_assert_contains <(printf '%s' "$SAN") "IP Address:127.0.0.1" "SAN 含 IP 127.0.0.1"
t_assert_contains <(printf '%s' "$SAN") "DNS:localhost"       "SAN 含 DNS localhost"

# ★ 双写检查：每个 IP 都必须有同名的 DNS 条目
#   Windows Schannel 只比对 DNS SAN（完全不看 IP SAN），少一个 DNS 就会连不上
SAN_RAW="$(cat "$CERT_DIR/san.txt" 2>/dev/null)"
t_assert_contains <(printf '%s' "$SAN_RAW") "IP:127.0.0.1"   "san.txt 含 IP:127.0.0.1"
t_assert_contains <(printf '%s' "$SAN_RAW") "DNS:127.0.0.1" "san.txt 含 DNS:127.0.0.1（Schannel 双写）"
t_assert_contains <(printf '%s' "$SAN_RAW") "DNS:localhost" "san.txt 含 DNS:localhost"

# ------------------------------------------------------------------ 3. 幂等
t_head "幂等性与换 IP 重签"
FP1="$(ossl x509 -in "$CERT_DIR/server.crt" -noout -fingerprint -sha256 2>/dev/null)"
bash "$MAKE_CERTS" --out "$CERT_DIR" --ip 127.0.0.1 >"$TEST_TMP/make2.log" 2>&1
FP2="$(ossl x509 -in "$CERT_DIR/server.crt" -noout -fingerprint -sha256 2>/dev/null)"
t_assert_eq "$FP2" "$FP1" "同样的 IP 重跑不重签（指纹不变）"

bash "$MAKE_CERTS" --out "$CERT_DIR" --ip 127.0.0.1 --ip 10.9.9.9 >"$TEST_TMP/make3.log" 2>&1
FP3="$(ossl x509 -in "$CERT_DIR/server.crt" -noout -fingerprint -sha256 2>/dev/null)"
if [[ "$FP3" != "$FP1" ]]; then
  t_ok "加了新 IP 后自动重签"
else
  t_fail "加了新 IP 却没重签 —— SAN 里不会有 10.9.9.9，客户端连不上"
fi
SAN3="$(ossl x509 -in "$CERT_DIR/server.crt" -noout -ext subjectAltName 2>/dev/null)"
t_assert_contains <(printf '%s' "$SAN3") "IP Address:10.9.9.9" "重签后 SAN 含新 IP"

# 换回只含 127.0.0.1（后面的 TLS 测试要用干净的一张）
bash "$MAKE_CERTS" --out "$CERT_DIR" --ip 127.0.0.1 --force >"$TEST_TMP/make4.log" 2>&1
SAN4="$(ossl x509 -in "$CERT_DIR/server.crt" -noout -ext subjectAltName 2>/dev/null)"
t_assert_not_contains <(printf '%s' "$SAN4") "10.9.9.9" "force 重签后旧 IP 已移除"

# ------------------------------------------------------------------ 4. 起桩服务
t_head "本地 HTTPS 握手"
t_curl_init
PORTFILE="$TEST_TMP/port"
PORT="$(t_start_stub https "$PORTFILE" --cert "$CERT_DIR/server.crt" --key "$CERT_DIR/server.key")"
if [[ -z "$PORT" ]]; then
  t_fail "桩服务没起来"; cat "$PORTFILE.log" 2>/dev/null; t_summary; exit 1
fi
t_ok "HTTPS 桩服务监听 127.0.0.1:$PORT"

# 5a. 带 CA → 成功
if t_curl -sf --cacert "$CERT_DIR/ca.crt" "https://127.0.0.1:$PORT/health" >/dev/null 2>&1; then
  t_ok "带 --cacert 能连上（自签 CA 验签通过）"
else
  t_fail "带 --cacert 连不上"
fi

# 5b. 不带 CA → 必须失败
if t_curl -sf "https://127.0.0.1:$PORT/health" >/dev/null 2>&1; then
  t_fail "不带 CA 也能连上 —— 证书根本没在起作用"
else
  t_ok "不带 CA 连不上（负向测试通过）"
fi

# 5c. 主机名不匹配 → 必须失败
if t_curl -sf --cacert "$CERT_DIR/ca.crt" --resolve "wrong.host:$PORT:127.0.0.1" \
       "https://wrong.host:$PORT/health" >/dev/null 2>&1; then
  t_fail "主机名不匹配也能连上 —— SAN 校验没生效"
else
  t_ok "主机名不匹配连不上（SAN 校验生效）"
fi

# 5d. localhost 应能连（SAN 含 DNS:localhost）
if t_curl -sf --cacert "$CERT_DIR/ca.crt" "https://localhost:$PORT/health" >/dev/null 2>&1; then
  t_ok "https://localhost 也能连（SAN 含 DNS:localhost）"
else
  t_fail "https://localhost 连不上"
fi

# ------------------------------------------------------------------ 5e. Schannel 回归
# 锁死「IP + 同值 DNS 双写」这个设计：
#   造一张「只有 IP SAN、CN 又对不上」的证书 ——
#     OpenSSL 客户端（Python / Linux curl）→ 能连
#     Schannel 客户端（Windows curl / .NET） → 连不上
# 这就是为什么正式证书必须给每个 IP 补一个同名的 DNS 条目。
t_head "Schannel 只认 DNS SAN（回归测试）"
if t_curl_is_schannel; then
  BROKEN="$TEST_TMP/iponly"
  mkdir -p "$BROKEN"
  (
    cd "$BROKEN" || exit 1
    ossl_rel req -x509 -newkey rsa:2048 -nodes -sha256 -days 30 -keyout ca.key -out ca.crt \
      -subj "/C=CN/O=t/CN=Probe CA" -addext "basicConstraints=critical,CA:TRUE,pathlen:0" >/dev/null 2>&1
    ossl_rel req -new -newkey rsa:2048 -nodes -sha256 -keyout s.key -out s.csr \
      -subj "/C=CN/O=t/CN=cert.test" >/dev/null 2>&1
    printf 'subjectAltName=IP:127.0.0.1\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > s.ext
    ossl_rel x509 -req -in s.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
      -out s.crt -days 30 -sha256 -extfile s.ext >/dev/null 2>&1
  )
  BPORTFILE="$BROKEN/port"
  BPORT="$(t_start_stub https "$BPORTFILE" --cert "$BROKEN/s.crt" --key "$BROKEN/s.key")"
  if [[ -z "$BPORT" ]]; then
    t_fail "IP-only 证书的桩服务没起来"; cat "$BPORTFILE.log" 2>/dev/null
  else
    if t_curl -sf --cacert "$BROKEN/ca.crt" "https://127.0.0.1:$BPORT/health" >/dev/null 2>&1; then
      t_fail "只有 IP SAN 的证书 Schannel 竟然能连上 —— 双写规则变了？"
    else
      t_ok "只有 IP SAN 的证书：Schannel 连不上（证实必须双写）"
    fi
    if "$PY_BIN" - "$BPORT" "$BROKEN/ca.crt" <<'PYEOF' >/dev/null 2>&1
import socket, ssl, sys
port = int(sys.argv[1]); ca = sys.argv[2]
ctx = ssl.create_default_context(cafile=ca)
with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
    with ctx.wrap_socket(s, server_hostname="127.0.0.1"):
        pass
PYEOF
    then
      t_ok "同一张证书：OpenSSL 客户端能连（所以两种栈都得覆盖）"
    else
      t_fail "OpenSSL 客户端连不上 —— 证书本身有问题"
    fi
    t_stop_stub
  fi
else
  t_skip "本机 curl 不是 Schannel 版（Linux/OpenSSL），跳过该专项"
fi

# ------------------------------------------------------------------ 6. smoke_api
t_head "smoke_api.py 客户端"
SMOKE="$ROOT/scripts/local/smoke_api.py"

if "$PY_BIN" "$SMOKE" --base-url "https://127.0.0.1:$PORT/v1" \
      --ca-cert "$CERT_DIR/ca.crt" --model qwen4-35b-a3b \
      >"$TEST_TMP/smoke.log" 2>&1; then
  t_ok "smoke_api.py 全项通过"
else
  t_fail "smoke_api.py 有失败项"; cat "$TEST_TMP/smoke.log"
fi
t_assert_contains "$TEST_TMP/smoke.log" "GET /v1/models" "smoke 检了 /v1/models"
t_assert_contains "$TEST_TMP/smoke.log" "非流式对话"     "smoke 检了非流式"
t_assert_contains "$TEST_TMP/smoke.log" "流式输出"       "smoke 检了流式"

# 不给 CA → 必须失败退出（不能静默降级成不验签）
if "$PY_BIN" "$SMOKE" --base-url "https://127.0.0.1:$PORT/v1" \
      >"$TEST_TMP/smoke_nocert.log" 2>&1; then
  t_fail "不给 --ca-cert 竟然成功了 —— 自签证书会被静默接受"
else
  t_ok "不给 --ca-cert 直接失败退出"
fi

# 负向检查开关：应该能明确报出「证书校验失败」
if "$PY_BIN" "$SMOKE" --base-url "https://127.0.0.1:$PORT/v1" \
      --ca-cert "$CERT_DIR/ca.crt" --model qwen4-35b-a3b --check-negative \
      >"$TEST_TMP/smoke_neg.log" 2>&1; then
  t_ok "smoke_api.py --check-negative 通过"
else
  t_fail "--check-negative 失败"; cat "$TEST_TMP/smoke_neg.log"
fi
t_assert_contains "$TEST_TMP/smoke_neg.log" "负向检查" "负向检查项出现在报告里"

t_summary
