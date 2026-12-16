#!/usr/bin/env bash
# ============================================================
# 02 层子步骤 04：HTTPS 证书（本地生成 → 上传 → 核对）
# 对应旧 02_setup_remote.sh 的阶段 6；旧 04_make_certs.sh / 05_upload_certs.sh
#
# 证书 SAN 必须包含实例公网 IP，换 IP 需要重签（旧脚本会读 san.txt 判断）。
# 受 SKIP_CERTS 控制。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/remote.sh"
remote_init

SKIP_CERTS="${SKIP_CERTS:-0}"
CHECK_ONLY="${CHECK_ONLY:-0}"

pf_sec "6. HTTPS 证书：本地生成 → 上传 → 核对"
if [[ "$SKIP_CERTS" == "1" ]]; then
  pf_line "--skip-certs：跳过证书"
  step_finish 04 "04_make_upload_certs" "HTTPS 证书"
  exit 0
fi
if [[ "$CHECK_ONLY" == "1" ]]; then
  pf_line "--check-only：不生成证书、不上传（保持只读）"
  step_finish 04 "04_make_upload_certs" "HTTPS 证书"
  exit 0
fi

pf_line "签发对象：${TARGET_IP:-<未创建实例>}（SAN 另含 127.0.0.1 / localhost）"
pf_line "本地目录：$CERT_DIR　远端目录：$REMOTE_CERT_DIR"

if [[ -z "$TARGET_IP" ]]; then
  pf_warn "没有目标公网 IP，真跑时无法把 IP 写进 SAN"
fi

# 本地生成（幂等：证书有效且 SAN 含当前 IP 时复用）
if [[ "$DRY_RUN" == "1" ]]; then
  _dry_note "bash scripts/local/aliyun/04_make_certs.sh --ip ${TARGET_IP:-<IP>}"
  _dry_note "bash scripts/local/aliyun/05_upload_certs.sh"
  _dry_note "远端核对 SAN 与实际公网 IP 是否一致"
  pf_line "演练：不生成证书、不上传、不写 secrets"
else
  if bash "$ROOT/scripts/local/aliyun/04_make_certs.sh" --ip "$TARGET_IP"; then
    pf_ok "本地证书就绪：$CERT_DIR"
  else
    pf_fail "本地生成证书失败（需要 openssl）"
  fi
  if bash "$ROOT/scripts/local/aliyun/05_upload_certs.sh"; then
    pf_ok "证书已上传到 $REMOTE_CERT_DIR"
  else
    pf_fail "上传证书失败 —— 检查安全组 22 / 私钥路径 / /data 目录"
  fi
fi

step_finish 04 "04_make_upload_certs" "HTTPS 证书"
