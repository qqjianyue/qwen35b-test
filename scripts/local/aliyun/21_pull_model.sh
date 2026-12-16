#!/usr/bin/env bash
# ============================================================
# 本机驱动：把 OSS 里的模型拉到 GPU 实例（凭据只在脚本里流转，不打印）
#
# 用法：
#   bash scripts/local/aliyun/21_pull_model.sh [bucket] [prefix] [dest]
#
# 做的事：
#   1) 从 secrets/access-token.env 读 AK（不打印）
#   2) 用一个 600 权限的临时文件 scp 到实例 /root/.pull.env
#   3) scp scripts/server/07_pull_from_oss.sh 与清单
#   4) 在实例上 source 那个文件后跑拉取，结束后 shred
# ============================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=../../_lib/common.sh
source "$ROOT/scripts/_lib/common.sh"

STATE="$ROOT/secrets/gpu.env"
KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"; KEY_PATH="${KEY_PATH/#\~/$HOME}"
log()  { printf '\033[1;36m[pull-driver]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[pull-driver] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

load_aliyun_credentials >/dev/null 2>&1 || die "没读到 AccessKey"
[[ -n "${ALIYUN_ACCESS_KEY_ID:-}" && -n "${ALIYUN_ACCESS_KEY_SECRET:-}" ]] || die "AccessKey 为空"
IP="$(grep -E '^GPU_PUBLIC_ADDR=' "$STATE" 2>/dev/null | tail -1 | cut -d= -f2-)"
[[ -n "$IP" ]] || die "secrets/gpu.env 里没有 GPU_PUBLIC_ADDR（先跑 20_gpu_access.sh）"

BUCKET="${1:-qwen4-stage-ppj1mjuh}"
PREFIX="${2:-models/Qwen4-35B-A3B-AWQ-INT4}"
DEST="${3:-/data/models/Qwen4-35B-A3B-AWQ-INT4}"

SSH=(ssh -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "root@$IP")
SCP=(scp -q -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

log "1/4 上传拉取脚本与清单"
"${SSH[@]}" 'mkdir -p /root/qwen4/scripts/server' || die "SSH 不通"
"${SCP[@]}" "$ROOT/scripts/server/07_pull_from_oss.sh" "root@$IP:/root/qwen4/scripts/server/07_pull_from_oss.sh" || die "scp 脚本失败"
MAN="$ROOT/secrets/stage-manifest.json"
if [[ -f "$MAN" ]]; then
  "${SCP[@]}" "$MAN" "root@$IP:/root/qwen4/stage-manifest.json" && ok "清单已上传"
else
  warn "本地没有清单，跳过 sha256 校验"
fi
ok "脚本已就位"

log "2/4 下发凭据（600，脚本结束 shred）"
TMPENV="$(mktemp)"
chmod 600 "$TMPENV"
{
  printf 'ALIYUN_ACCESS_KEY_ID=%s\n' "$ALIYUN_ACCESS_KEY_ID"
  printf 'ALIYUN_ACCESS_KEY_SECRET=%s\n' "$ALIYUN_ACCESS_KEY_SECRET"
} > "$TMPENV"
"${SCP[@]}" "$TMPENV" "root@$IP:/root/.pull.env" || { rm -f "$TMPENV"; die "scp 凭据失败"; }
rm -f "$TMPENV"
"${SSH[@]}" 'chmod 600 /root/.pull.env' && ok "凭据已下发"

log "3/4 实例上拉取（内网 endpoint，42.6GB）"
"${SSH[@]}" "set -a; . /root/.pull.env; set +a; bash /root/qwen4/scripts/server/07_pull_from_oss.sh '$BUCKET' '$PREFIX' '$DEST'; rc=\$?; shred -u /root/.pull.env 2>/dev/null; exit \$rc"
RC=$?
[[ $RC -eq 0 ]] && ok "拉取与校验完成" || warn "拉取脚本返回 $RC"

log "4/4 收尾"
"${SSH[@]}" 'test -f /root/.pull.env && echo "! 凭据文件还在" || echo "  凭据文件已删除"; du -sh '"$DEST"' 2>/dev/null; df -h / | tail -1'
exit $RC