#!/usr/bin/env bash
# ============================================================
# 在临时 ECS 上执行：挂本地盘 → 装依赖 → 并发下载 → 上传 OSS
# 由 10_stage_to_oss.sh 通过 scp + ssh 送上来跑，不手工调用。
#
# 约定：
#   /root/.stage.env   600 权限，包含 AK（跑完 trap 掉）
#   /root/manifest.json HF 文件清单（path/size/sha256）
#   /root/fetch_hf_model.py  下载器（本地那份原样拷过来）
#   /root/_oss_upload.py     OSS 上传器
# ============================================================
set -euo pipefail

ENVF=/root/.stage.env
LOG=/root/stage.log
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1

log()  { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[[ -f "$ENVF" ]] || die "缺 $ENVF"
set -a; . "$ENVF"; set +a

cleanup() {
  # AK 只活在这台临时机上，跑完立刻抹掉
  shred -u "$ENVF" 2>/dev/null || rm -f "$ENVF"
}
trap cleanup EXIT

log "0. 机器信息"
. /etc/os-release 2>/dev/null || true
echo "  系统   : ${PRETTY_NAME:-unknown}"
echo "  内核   : $(uname -r)"
echo "  CPU    : $(nproc) vCPU / 内存 $(free -g | awk '/^Mem:/{print $2}') GiB"
echo "  规格   : ecs.i2.xlarge（本地 NVMe 1×894GiB，网卡 1Gbps）"
lsblk -dno NAME,SIZE,TYPE | sed 's/^/  盘     : /'

# ---------------------------------------------------------------- 1. 数据盘
log "1. 准备数据盘"
ROOT_PART="$(findmnt -no SOURCE / | head -1)"
ROOT_DISK="$(lsblk -no PKNAME "$ROOT_PART" 2>/dev/null | head -1)"
[[ -n "$ROOT_DISK" ]] || ROOT_DISK="$(basename "$ROOT_PART" | sed 's/[0-9]*$//')"
echo "  根分区 $ROOT_PART（所属盘 $ROOT_DISK）—— 本地盘绝不碰它"

DATA_MNT=/data
mkdir -p "$DATA_MNT"
DEV=""
# 注意：这里**不能**用 lsblk -p（-p 会把 NAME 变成 /dev/vdb，再拼一次 /dev/ 就废了）
while read -r name size type; do
  [[ "$type" == "disk" ]] || continue
  [[ "$name" == "$ROOT_DISK" ]] && continue
  dev="/dev/$name"
  sz=$(blockdev --getsize64 "$dev" 2>/dev/null || echo 0)
  (( sz > 100*1024*1024*1024 )) || continue          # 只认 >100GiB 的本地盘
  if findmnt -S "$dev" >/dev/null 2>&1; then
    DEV="$dev"; break
  fi
  if blkid "$dev" >/dev/null 2>&1; then
    ok "$dev 已有文件系统，直接挂"
  else
    # 只对「没有任何文件系统签名、不是根盘、>100GiB」的盘做格式化
    mkfs.ext4 -F -q -L stage "$dev" || { warn "$dev 格式化失败，跳过"; continue; }
    ok "$dev 已格式化 ext4"
  fi
  DEV="$dev"; break
done < <(lsblk -dno NAME,SIZE,TYPE)
# 兜底：只看系统盘以外、且 >100GiB 的盘；不够大就退系统盘（下面会检查容量）

if [[ -n "$DEV" ]]; then
  if ! findmnt -S "$DEV" -o TARGET | grep -q .; then
    mount "$DEV" "$DATA_MNT" || die "挂载 $DEV 到 $DATA_MNT 失败"
  fi
  ok "$DEV → $DATA_MNT，可用 $(df -h "$DATA_MNT" | awk 'NR==2{print $4}')"
else
  warn "没找到可用的本地盘，退回系统盘 $DATA_MNT —— 注意容量要够 43GB"
fi
df -h "$DATA_MNT" | sed 's/^/  /'

MODEL_DIR="$DATA_MNT/models/$DEST_NAME"
mkdir -p "$MODEL_DIR"

# ---------------------------------------------------------------- 2. 依赖
log "2. 安装依赖"
export DEBIAN_FRONTEND=noninteractive
# 等 dpkg 锁释放（新实例常被 unattended-upgrades 占着，直接装会失败）
for i in $(seq 1 60); do
  fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || break
  [[ $i == 1 ]] && warn "dpkg 锁被占用（多办是 unattended-upgrades），最多等 5 分钟…"
  sleep 5
done
APT_OPTS=(-y -qq -o DPkg::Lock::Timeout=300)
apt-get update -qq >/dev/null 2>&1 || warn "apt-get update 有告警（继续）"
apt-get install "${APT_OPTS[@]}" python3 python3-pip curl ca-certificates coreutils e2fsprogs >/dev/null 2>&1 \
  || die "apt 安装 python3/pip 失败"
ok "python3 $(python3 -V 2>&1 | awk '{print $2}')"

PIP_ARGS=(-q --disable-pip-version-check -i https://mirrors.aliyun.com/pypi/simple/)
python3 -m pip install "${PIP_ARGS[@]}" oss2 >/dev/null 2>&1 \
  || python3 -m pip install "${PIP_ARGS[@]}" --break-system-packages oss2 >/dev/null 2>&1 \
  || die "安装 oss2 失败"
ok "oss2 $(python3 -c 'import oss2;print(oss2.__version__)' 2>/dev/null)"

# ---------------------------------------------------------------- 3. 下载
log "3. 并发下载 $REPO"
echo "  → $MODEL_DIR（并发 $WORKERS）"
T_DL=$(date +%s)
python3 /root/fetch_hf_model.py \
  --repo "$REPO" --dest "$MODEL_DIR" \
  --workers "$WORKERS" --no-probe --chunk-mb 16 \
  || die "下载失败（重跑同一条命令会从断点续传）"
T_DL=$(( $(date +%s) - T_DL ))
ok "下载完成，用时 $(( T_DL / 60 ))分$(( T_DL % 60 ))秒，落盘 $(du -sh "$MODEL_DIR" | awk '{print $1}')"

# ---------------------------------------------------------------- 4. 上传
log "4. 上传到 OSS（内网 endpoint，不花公网流量）"
echo "  → oss://$BUCKET/$PREFIX/"
T_UP=$(date +%s)
OSS_AK="$OSS_AK" OSS_SK="$OSS_SK" python3 /root/_oss_upload.py \
  --src "$MODEL_DIR" --bucket "$BUCKET" --prefix "$PREFIX" \
  --manifest /root/manifest.json --endpoint "$OSS_ENDPOINT" \
  --threads "${UP_THREADS:-4}" \
  || die "上传失败（重跑会跳过已传完的对象）"
T_UP=$(( $(date +%s) - T_UP ))
ok "上传完成，用时 $(( T_UP / 60 ))分$(( T_UP % 60 ))秒"

# ---------------------------------------------------------------- 5. 收尾
log "5. 本机侧自检"
python3 - "$MODEL_DIR" /root/manifest.json <<'PY'
import json, os, sys
src, manf = sys.argv[1], sys.argv[2]
man = json.load(open(manf))
bad, n = [], 0
for f in man["files"]:
    p = os.path.join(src, *f["path"].split("/"))
    if not os.path.exists(p) or os.path.getsize(p) != f["size"]:
        bad.append(f["path"])
    else:
        n += 1
print(f"  本地 {n}/{len(man['files'])} 个文件大小一致" + (f"，异常 {bad}" if bad else ""))
PY
sync
echo "STAGE_DONE $REPO $(du -sb "$MODEL_DIR" | awk '{print $1}')"
log "全部完成 —— 可以回本地跑 verify，然后 down 释放实例"