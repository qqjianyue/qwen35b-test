#!/usr/bin/env bash
# ============================================================
# 本地生成 HTTPS 证书链（自签 CA）
#
# 为什么不用公共 CA：
#   - 证书只在本机和一台临时 ECS 之间用，公共 CA 要域名、要备案、要联网签发
#   - 自签 CA 可以把 SAN 精确控制到「实例公网 IP」，本地客户端用 ca.crt 就能验签
#
# 产出（默认在 secrets/certs/，已 gitignore）：
#   ca.key / ca.crt          自签根 CA（客户端用它验签）
#   server.key / server.crt  服务器证书（SAN = 实例公网 IP + localhost + 127.0.0.1）
#   client.key / client.crt  客户端证书（可选，给 mTLS 用）
#   san.txt                  记录这次用的 SAN 列表（换 IP 时用来判断要不要重签）
#
# 用法：
#   bash scripts/local/aliyun/04_make_certs.sh --ip 47.111.104.154
#   bash scripts/local/aliyun/04_make_certs.sh --ip 1.2.3.4 --ip 5.6.7.8 --dns my.host
#   bash scripts/local/aliyun/04_make_certs.sh --ip 1.2.3.4 --client --days 30
#   bash scripts/local/aliyun/04_make_certs.sh --ip 1.2.3.4 --force
#
# 幂等：证书还在且没过期、且 SAN 包含新 IP → 直接复用，不重签
# 依赖：openssl（Git for Windows 自带：/mingw64/bin/openssl）
# ============================================================
set -euo pipefail

# ------------------------------------------------------------------ MSYS 路径转换
# Windows 上用 Git Bash 跑时，MSYS 会把「以 / 开头的参数」当成 POSIX 路径改写成
# Windows 路径：-subj "/C=CN/O=..." 会变成 -subj "D:/Program Files/Git/C=CN/O=..."
# → openssl 报 "subject name is expected to be in the format /type0=value0/..."
#
# ossl_rel 只对 openssl 这一条命令关掉转换（不能全局 export —— 那会把传给原生
# Windows 程序（如 python）的 /d/... 路径也一起关掉，程序就找不到文件了）。
# ⚠️ 关掉转换后 openssl 只能认相对路径 —— 本脚本开头已经 cd 到 $OUT_DIR，
#    所以下面所有 openssl 调用都用相对路径。
ossl_rel() { MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 openssl "$@"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
OUT_DIR="${QWEN4_CERT_DIR:-$ROOT/secrets/certs}"
DAYS=825
FORCE=0
WITH_CLIENT=0
IPS=()
DNSS=()

log()  { printf '\033[1;36m[certs]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[certs] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ip)     IPS+=("$2"); shift 2 ;;
    --dns)    DNSS+=("$2"); shift 2 ;;
    --out)    OUT_DIR="$2"; shift 2 ;;
    --days)   DAYS="$2"; shift 2 ;;
    --client) WITH_CLIENT=1; shift ;;
    --force)  FORCE=1; shift ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

command -v openssl >/dev/null 2>&1 || die "没有 openssl。Windows 上装 Git for Windows 就自带（/mingw64/bin/openssl）"

mkdir -p "$OUT_DIR"
cd "$OUT_DIR"

# SAN 列表：公网 IP + localhost + 127.0.0.1（后两个是给服务器本机健康检查用的）
#
# ★ 关键设计：每个 IP 都同时写成 IP: 和 DNS: 两种形式（"双写"）。
#
#   为什么？Windows 的 TLS 栈（Schannel，curl/.NET/浏览器都用它）做主机名校验时
#   **只比对 DNS SAN，完全不看 IP SAN**；而且一旦证书里有 DNS SAN，它连 CN 都不看。
#   实测（Git Bash 自带 curl 8.7.1 / Schannel）：
#     SAN=IP:127.0.0.1              连 127.0.0.1 → 失败（回落看 CN 才成功）
#     SAN=IP:127.0.0.1,DNS:localhost 连 127.0.0.1 → 失败（被 DNS:localhost 顶掉）
#     SAN=IP:127.0.0.1,DNS:127.0.0.1 连 127.0.0.1 → 成功
#   而 Linux / Python(OpenSSL) 只认 IP: 形式。
#   双写之后，两边都能连：
#     SAN=IP:1.2.3.4,DNS:1.2.3.4,IP:127.0.0.1,DNS:127.0.0.1,DNS:localhost
#     → OpenSSL 连 1.2.3.4 ✅  Schannel 连 1.2.3.4 ✅  两边连 localhost ✅
#
# 去重：同一个 IP 可能既被 --ip 传进来又被默认加上 127.0.0.1
SAN_ENTRIES=()
add_san() {
  local e="$1"
  for x in "${SAN_ENTRIES[@]:-}"; do
    [[ "$x" == "$e" ]] && return 0
  done
  SAN_ENTRIES+=("$e")
}
for ip in "${IPS[@]:-}"; do
  [[ -z "$ip" ]] && continue
  add_san "IP:$ip"
  add_san "DNS:$ip"      # Schannel 只认 DNS SAN —— 见上面的说明
done
for d in "${DNSS[@]:-}"; do [[ -n "$d" ]] && add_san "DNS:$d"; done
add_san "IP:127.0.0.1"
add_san "DNS:127.0.0.1"
add_san "DNS:localhost"
SAN_STR="$(IFS=, ; echo "${SAN_ENTRIES[*]}")"

log "输出目录：$OUT_DIR"
log "SAN     ：$SAN_STR"
log "有效期  ：$DAYS 天"

# ------------------------------------------------------------------ 是否需要重签
# CA 和服务器证书分开判断：换 IP 只重签服务器证书，CA 保持不变
# （CA 变了，之前签的客户端证书就全废了）。
need_ca=0
need_server=0
if [[ "$FORCE" -eq 1 ]]; then
  need_ca=1; need_server=1
  log "--force：强制重签（CA + 服务器证书）"
elif [[ ! -f ca.crt || ! -f ca.key ]]; then
  need_ca=1; need_server=1
  log "CA 不存在，需要生成"
elif ! ossl_rel x509 -checkend 604800 -noout -in ca.crt >/dev/null 2>&1; then
  need_ca=1; need_server=1
  log "CA 快过期了（<7 天），重签"
fi
if [[ "$need_ca" -eq 0 ]]; then
  if [[ ! -f server.crt || ! -f server.key ]]; then
    need_server=1
    log "服务器证书缺失，需要签发"
  elif ! ossl_rel x509 -checkend 604800 -noout -in server.crt >/dev/null 2>&1; then
    need_server=1
    log "服务器证书快过期了（<7 天），重签"
  elif [[ -f san.txt ]] && ! grep -qF "$SAN_STR" san.txt; then
    need_server=1
    log "SAN 变了（新增 IP/DNS），重签"
  else
    ok "现有证书还有效且 SAN 匹配，复用"
  fi
fi

if [[ "$need_ca" -eq 1 ]]; then
  log "生成 CA（RSA 4096）..."
  if ! ossl_rel req -x509 -newkey rsa:4096 -nodes -sha256 -days "$DAYS" \
    -keyout ca.key -out ca.crt \
    -subj "/C=CN/O=qwen4-test/CN=Qwen4 Test Root CA" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" >"$OUT_DIR/.openssl.log" 2>&1; then
    tail -5 "$OUT_DIR/.openssl.log" >&2
    die "生成 CA 失败（详见 $OUT_DIR/.openssl.log）"
  fi
  chmod 600 ca.key
  ok "CA：ca.crt / ca.key"
  # 旧 CA 签的客户端证书已经不能用了，删掉重来
  if [[ -f client.crt || -f client.key ]]; then
    rm -f client.crt client.key
    log "CA 重签，旧的客户端证书已作废"
  fi
fi

if [[ "$need_server" -eq 1 ]]; then
  [[ -f ca.crt && -f ca.key ]] || die "CA 不存在，无法签发服务器证书"

  log "生成服务器证书（RSA 2048）..."
  CN="${IPS[0]:-localhost}"
  if ! ossl_rel req -new -newkey rsa:2048 -nodes -sha256 \
    -keyout server.key -out server.csr \
    -subj "/C=CN/O=qwen4-test/CN=$CN" >"$OUT_DIR/.openssl.log" 2>&1; then
    tail -5 "$OUT_DIR/.openssl.log" >&2
    die "生成服务器私钥失败（详见 $OUT_DIR/.openssl.log）"
  fi
  chmod 600 server.key

  cat > .ext.cnf <<EOF
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=$SAN_STR
EOF
  if ! ossl_rel x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
    -out server.crt -days "$DAYS" -sha256 -extfile .ext.cnf >"$OUT_DIR/.openssl.log" 2>&1; then
    tail -5 "$OUT_DIR/.openssl.log" >&2
    die "签发服务器证书失败（详见 $OUT_DIR/.openssl.log）"
  fi
  rm -f server.csr .ext.cnf
  printf '%s' "$SAN_STR" > san.txt
  ok "服务器证书：server.crt / server.key"
fi

# ------------------------------------------------------------------ 客户端证书（可选）
if [[ "$WITH_CLIENT" -eq 1 ]]; then
  if [[ ! -f client.crt ]] || ! ossl_rel x509 -checkend 604800 -noout -in client.crt >/dev/null 2>&1; then
    log "生成客户端证书（mTLS 用）..."
    if ! ossl_rel req -new -newkey rsa:2048 -nodes -sha256 \
      -keyout client.key -out client.csr \
      -subj "/C=CN/O=qwen4-test/CN=qwen4-client" >"$OUT_DIR/.openssl.log" 2>&1; then
      tail -5 "$OUT_DIR/.openssl.log" >&2
      die "生成客户端私钥失败（详见 $OUT_DIR/.openssl.log）"
    fi
    chmod 600 client.key
    cat > .cext.cnf <<EOF
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=clientAuth
EOF
    if ! ossl_rel x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
      -out client.crt -days "$DAYS" -sha256 -extfile .cext.cnf >"$OUT_DIR/.openssl.log" 2>&1; then
      tail -5 "$OUT_DIR/.openssl.log" >&2
      die "签发客户端证书失败（详见 $OUT_DIR/.openssl.log）"
    fi
    rm -f client.csr .cext.cnf
    ok "客户端证书：client.crt / client.key"
  else
    ok "客户端证书已存在且有效，复用"
  fi
fi

# ------------------------------------------------------------------ 自检
log "自检：验证证书链"
ossl_rel verify -CAfile ca.crt server.crt >/dev/null 2>&1 \
  && ok "server.crt 由 ca.crt 签发，链验证通过" \
  || die "证书链验证失败"

# 检查 SAN 里确实有我们要的 IP
for ip in "${IPS[@]:-}"; do
  [[ -z "$ip" ]] && continue
  if ossl_rel x509 -in server.crt -noout -ext subjectAltName 2>/dev/null | grep -q "IP Address:$ip"; then
    ok "SAN 含 IP $ip"
  else
    die "SAN 里没有 $ip —— 客户端连 https://$ip:8000 会证书不匹配
  重跑并带上 --ip $ip"
  fi
done

EXPIRE="$(ossl_rel x509 -in server.crt -noout -enddate 2>/dev/null | sed 's/notAfter=//')"
log "服务器证书到期：$EXPIRE"
log "CA 指纹：$(ossl_rel x509 -in ca.crt -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//')"
rm -f "$OUT_DIR/.openssl.log"

echo
ok "完成。产物在 $OUT_DIR"
echo "     服务器端需要：server.crt server.key"
echo "     本地客户端需要：ca.crt"
echo
echo "     下一步：bash scripts/local/aliyun/05_upload_certs.sh"
