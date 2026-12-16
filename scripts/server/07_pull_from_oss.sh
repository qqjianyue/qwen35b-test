#!/usr/bin/env bash
# ============================================================
# 从 OSS 内网把模型拉到本机（在 GPU 实例上跑，走内网 endpoint，不计公网流量）
#
# 用法（在实例上）：
#   ALIYUN_ACCESS_KEY_ID=... ALIYUN_ACCESS_KEY_SECRET=... \
#   bash scripts/server/07_pull_from_oss.sh [bucket] [prefix] [dest]
#
# 默认：
#   bucket = qwen4-stage-ppj1mjuh
#   prefix = models/Qwen4-35B-A3B-AWQ-INT4
#   dest   = /data/models/Qwen4-35B-A3B-AWQ-INT4
#
# 特性：
#   - ossutil 断点续传 + 并发（默认 16）
#   - 下完用清单（--manifest）或 OSS 侧比对个数/大小
#   - 全程不落盘凭据（用环境变量；ossutil 的 config 写在 /root/.ossutilconfig 且结尾 shred）
# ============================================================
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
BUCKET="${1:-qwen4-stage-ppj1mjuh}"
PREFIX="${2:-models/Qwen4-35B-A3B-AWQ-INT4}"
DEST="${3:-$DATA_DIR/models/Qwen4-35B-A3B-AWQ-INT4}"
JOBS="${JOBS:-16}"
ENDPOINT="${OSS_ENDPOINT:-oss-cn-hangzhou-internal.aliyuncs.com}"
OSSUTIL="${OSSUTIL:-/usr/local/bin/ossutil64}"
MANIFEST="${MANIFEST:-/root/qwen4/stage-manifest.json}"

log()  { printf '\033[1;36m[pull]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[pull] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

[[ -n "${ALIYUN_ACCESS_KEY_ID:-}" && -n "${ALIYUN_ACCESS_KEY_SECRET:-}" ]] || die "缺 AccessKey 环境变量"
[[ -n "${ALIYUN_ACCESS_KEY_SECRET}" ]] || die "AccessKeySecret 为空"

# ---------------------------------------------------------------- 1. ossutil
step "1. 准备 ossutil"
if [[ ! -x "$OSSUTIL" ]]; then
  log "  下载 ossutil64 ..."
  for u in "https://gosspublic.alicdn.com/ossutil/1.7.19/ossutil64" \
           "https://gosspublic.alicdn.com/ossutil/1.7.14/ossutil64"; do
    if curl -fsSL --max-time 120 "$u" -o "$OSSUTIL.part"; then
      mv "$OSSUTIL.part" "$OSSUTIL"; chmod +x "$OSSUTIL"; break
    fi
  done
fi
[[ -x "$OSSUTIL" ]] || die "ossutil 装不上（网络问题？可以 pip install oss2 后改用 python 版）"
ok "ossutil：$("$OSSUTIL" --version 2>&1 | head -1)"

# ---------------------------------------------------------------- 2. 配置（临时）
step "2. 配置临时凭据（结束时 shred）"
CFG=/root/.ossutilconfig
umask 077
cat > "$CFG" <<EOF
[Credentials]
language=CH
endpoint=$ENDPOINT
accessKeyID=$ALIYUN_ACCESS_KEY_ID
accessKeySecret=$ALIYUN_ACCESS_KEY_SECRET
EOF
chmod 600 "$CFG"
ok "已写入 $CFG（600）"

cleanup() { shred -u "$CFG" 2>/dev/null || rm -f "$CFG"; }
trap cleanup EXIT

# ---------------------------------------------------------------- 3. 远端清单
step "3. 远端对象清单"
"$OSSUTIL" ls "oss://$BUCKET/$PREFIX/" -c "$CFG" > /tmp/oss-list.txt 2>/dev/null || die "列举失败（权限或 bucket/prefix 不对）"
N_REMOTE="$(grep -c 'oss://' /tmp/oss-list.txt || true)"
S_REMOTE="$(awk '/oss:\/\//{s+=$4} END{print s+0}' /tmp/oss-list.txt)"
ok "远端 $N_REMOTE 个对象，共 $((S_REMOTE/1024/1024/1024)) GiB"

# ---------------------------------------------------------------- 4. 拉取
step "4. 并发下载 → $DEST"
mkdir -p "$DEST"
log "  ossutil cp -r -f -j $JOBS（断点续传：中断后重跑即可）"
"$OSSUTIL" cp -r -f -j "$JOBS" "oss://$BUCKET/$PREFIX/" "$DEST/" -c "$CFG" 2>&1 | tail -8
ok "下载结束"

# ---------------------------------------------------------------- 5. 校验
step "5. 校验"
N_LOCAL="$(find "$DEST" -type f ! -name '*.part' | wc -l)"
S_LOCAL="$(find "$DEST" -type f ! -name '*.part' -printf '%s\n' | awk '{s+=$1} END{print s+0}')"
ok "本地 $N_LOCAL 个文件，共 $((S_LOCAL/1024/1024/1024)) GiB"
[[ "$N_LOCAL" == "$N_REMOTE" ]] || warn "个数不一致：远端 $N_REMOTE / 本地 $N_LOCAL"
[[ "$S_LOCAL" == "$S_REMOTE" ]] || warn "总字节不一致：远端 $S_REMOTE / 本地 $S_LOCAL"

if [[ -f "$MANIFEST" ]] && command -v python3 >/dev/null 2>&1; then
  log "  按清单逐文件比对 sha256（42.6GB，约 2~4 分钟）"
  python3 - "$MANIFEST" "$DEST" <<'PY'
import hashlib, json, os, sys
man, dest = sys.argv[1], sys.argv[2]
d = json.load(open(man, encoding="utf-8"))
bad = []
for f in d["files"]:
    p = os.path.join(dest, f["path"])
    if not os.path.exists(p):
        bad.append((f["path"], "缺失")); continue
    if os.path.getsize(p) != f["size"]:
        bad.append((f["path"], f"大小 {os.path.getsize(p)}≠{f['size']}")); continue
    want = f.get("sha256")
    if not want:
        continue
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for b in iter(lambda: fh.read(1 << 22), b""):
            h.update(b)
    if h.hexdigest() != want:
        bad.append((f["path"], "sha256 不符"))
print(f"  清单 {len(d['files'])} 个文件，异常 {len(bad)} 个")
for p, why in bad[:10]:
    print(f"    ✘ {p}: {why}")
sys.exit(1 if bad else 0)
PY
  [[ $? -eq 0 ]] && ok "sha256 全对" || die "有文件校验不通过（重跑本脚本会补下）"
else
  warn "没有清单 $MANIFEST，只比了个数和总大小"
fi

echo
ok "模型就位：$DEST"
echo "  下一步：bash scripts/server/03_serve.sh --model $DEST"