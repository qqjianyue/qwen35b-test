#!/usr/bin/env bash
# ============================================================
# 把 OSS 桶以只读方式挂到本地（ossfs 2.0），再让 vLLM 直接读挂载点
# —— 权重不落本机盘，系统盘可以很小。
#
# 前置： ossfs2 已安装（/usr/local/bin/ossfs2）
#   wget https://gosspublic.alicdn.com/ossfs/ossfs2_2.0.11_linux_x86_64.deb
#   dpkg -i ossfs2_2.0.11_linux_x86_64.deb
#
# 用法：
#   OSS_BUCKET=... OSS_PREFIX=... AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... \
#   bash scripts/server/09_mount_oss.sh [mountpoint]
#
# 卸载： fusermount -u /mnt/oss
# ============================================================
set -euo pipefail
MP="${1:-/mnt/oss}"
BUCKET="${OSS_BUCKET:?需要 OSS_BUCKET}"
PREFIX="${OSS_PREFIX:-}"
PREFIX="${PREFIX#/}"; [[ -n "$PREFIX" && "$PREFIX" != */ ]] && PREFIX="$PREFIX/"
ENDPOINT="${OSS_ENDPOINT:-https://oss-cn-hangzhou-internal.aliyuncs.com}"
CONF="/etc/ossfs2.conf"
BIN="/usr/local/bin/ossfs2"

log() { printf '\033[1;36m[oss-mount]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[oss-mount] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[[ -x "$BIN" ]] || die "没装 ossfs2（见文件头注释）"
[[ -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" ]] || die "缺 AK/SK"

if mountpoint -q "$MP"; then
  log "$MP 已挂载，先卸载"
  fusermount -u "$MP" || umount "$MP" || die "卸载失败"
fi
mkdir -p "$MP"

# 配置文件含 AK，权限 600，卸载后手动删或由调用方清理
umask 077
{
  printf -- '--oss_endpoint=%s\n' "$ENDPOINT"
  printf -- '--oss_bucket=%s\n'   "$BUCKET"
  [[ -n "$PREFIX" ]] && printf -- '--oss_bucket_prefix=%s\n' "$PREFIX"
  printf -- '--oss_access_key_id=%s\n'     "$AWS_ACCESS_KEY_ID"
  printf -- '--oss_access_key_secret=%s\n' "$AWS_SECRET_ACCESS_KEY"
  printf -- '--allow_other=true\n'
  printf -- '--file_mode=0644\n--dir_mode=0755\n'
} > "$CONF"
chmod 600 "$CONF"

log "挂载 $BUCKET/${PREFIX} → $MP（只读）"
"$BIN" mount "$MP" -c "$CONF" --ro || die "挂载失败（看 /var/log/ossfs2.log 或 dmesg）"
sleep 2
mountpoint -q "$MP" || die "挂载点没生效"

log "目录内容（前 10 项）"
ls -la "$MP" | head -10

log "顺序读测速（最大那个 safetensors，读前 2GB 丢弃）"
BIG="$(ls -S "$MP"/*.safetensors 2>/dev/null | head -1 || true)"
if [[ -n "$BIG" ]]; then
  echo "  文件：$(basename "$BIG")  $(du -h "$BIG" | cut -f1)"
  sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
  /usr/bin/time -f "  读 2GB 用时 %e 秒 → 约 %C" dd if="$BIG" of=/dev/null bs=8M count=256 2>&1 | tail -3
else
  log "挂载点里没看到 safetensors"
fi

log "完成。vLLM 这样起："
echo "  MODEL_DIR=$MP CHAT_TEMPLATE=\$(ls $MP/tokenizer-compat/chat_template.jinja 2>/dev/null) bash scripts/server/03_serve.sh awq"