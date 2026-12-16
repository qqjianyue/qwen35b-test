#!/usr/bin/env bash
# ============================================================
# 临时"下载中转站"：抢占式 ecs.i2.xlarge + EIP → 并发下载 → 传 OSS → 销毁
#
# 为什么这么干：
#   hf-mirror 按连接限速（单连接 0.2~0.6MB/s），要跑满带宽只能堆并发；
#   而 OSS 是同地域内网直连（不花公网流量、可复用、可断点），
#   以后任何一台 cn-hangzhou 的机器都能从 OSS 内网几十 MB/s 拉回 42.6GB。
#
# ⚠ 关于"EIP 调到 5Gbps"：
#   单个 EIP 的带宽峰值上限是 **按流量 200Mbps / 按固定带宽 500Mbps**
#   （5Gbps 是**单地域单账号下所有按流量 EIP 的运行峰值总和**，不是单个 EIP）。
#   而 ecs.i2.xlarge 的网卡本身只有 **1Gbps**。所以本脚本默认 200Mbps 按流量，
#   实际下载上限约 25MB/s；想要"有保障"用 --eip-guaranteed（500Mbps 按固定带宽，贵）。
#   好消息：**公网入方向（下载）不计流量费**，这个方案几乎只花实例钱（~¥0.23/h）。
#
# 用法：
#   bash scripts/local/aliyun/10_stage_to_oss.sh plan     # 只看会创建什么、多少钱
#   bash scripts/local/aliyun/10_stage_to_oss.sh up       # 建桶 + 抢占实例 + EIP
#   bash scripts/local/aliyun/10_stage_to_oss.sh run      # 下载并上传 OSS（可重跑续传）
#   bash scripts/local/aliyun/10_stage_to_oss.sh verify   # 本机独立核验 OSS
#   bash scripts/local/aliyun/10_stage_to_oss.sh down     # 解绑释放 EIP + 删实例
#   bash scripts/local/aliyun/10_stage_to_oss.sh all      # up → run → verify → down
#
# 常用开关：--keep（all 时不销毁）  --bucket NAME  --zone Z  --workers 96
#          --eip-guaranteed  --force（verify 没过也销毁）
# ============================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=../../_lib/common.sh
source "$ROOT/scripts/_lib/common.sh"

STATE="$ROOT/secrets/stage.env"
REPO_DEFAULT="Brian6145/Qwen4-35B-A3B-AWQ-INT4"
DEST_NAME_DEFAULT="Qwen4-35B-A3B-AWQ-INT4"
TYPE_DEFAULT="ecs.i2.xlarge"

CMD="${1:-all}"; shift || true

KEEP=0; FORCE=0; DRY=0
BUCKET_OPT=""; ZONE_OPT=""; WORKERS_OPT=""; EIP_GUARANTEED=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --keep)           KEEP=1; shift ;;
    --force)          FORCE=1; shift ;;
    --dry-run)        DRY=1; shift ;;
    --bucket)         BUCKET_OPT="$2"; shift 2 ;;
    --zone)           ZONE_OPT="$2"; shift 2 ;;
    --workers)        WORKERS_OPT="$2"; shift 2 ;;
    --eip-guaranteed) EIP_GUARANTEED=1; shift ;;
    -h|--help)        sed -n '2,40p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m[stage]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[stage] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

# ------------------------------------------------------------------ 凭据/CLI
load_aliyun_credentials || die "没读到 AccessKey（secrets/access-token.env）"
ALIYUN_BIN="$(resolve_cli)" || die "没找到 aliyun CLI"
ensure_cli_profile || die "生成 CLI profile 失败"

REGION="${ALIYUN_REGION:-cn-hangzhou}"
TYPE="${ALIYUN_STAGE_TYPE:-$TYPE_DEFAULT}"
REPO="${ALIYUN_STAGE_REPO:-$REPO_DEFAULT}"
DEST_NAME="${ALIYUN_STAGE_DEST_NAME:-$DEST_NAME_DEFAULT}"
PREFIX="models/$DEST_NAME"
WORKERS="${WORKERS_OPT:-${ALIYUN_STAGE_WORKERS:-96}}"
KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"
KEY_PATH="${KEY_PATH/#\~/$HOME}"
AUTO_RELEASE_HOURS="${ALIYUN_STAGE_AUTO_RELEASE_HOURS:-6}"
DISK_SIZE="${ALIYUN_STAGE_DISK_SIZE:-40}"
# i2 是老一代本地盘规格，系统盘只支持 cloud_efficiency / cloud_ssd（实测不支持 cloud_essd）
DISK_CATEGORY="${ALIYUN_STAGE_DISK_CATEGORY:-cloud_ssd}"
DISK_PL="${ALIYUN_STAGE_DISK_PL:-}"
DISK_PL_ARGS=()
[[ "$DISK_CATEGORY" == "cloud_essd" && -n "$DISK_PL" ]] && DISK_PL_ARGS=(--SystemDisk.PerformanceLevel "$DISK_PL")

if [[ "$EIP_GUARANTEED" -eq 1 ]]; then
  EIP_CHARGE="PayByBandwidth"; EIP_BW="${ALIYUN_STAGE_EIP_BW:-500}"; EIP_MAX=500
else
  EIP_CHARGE="PayByTraffic";   EIP_BW="${ALIYUN_STAGE_EIP_BW:-200}"; EIP_MAX=200
fi
(( EIP_BW > EIP_MAX )) && { warn "单 EIP $EIP_CHARGE 上限 ${EIP_MAX}Mbps，$EIP_BW 已被夹到 ${EIP_MAX}"; EIP_BW=$EIP_MAX; }

az() {
  local out
  if ! out="$(ali_compat "$@" 2>&1)"; then
    printf '%s\n' "$out" | sed -E 's/(AccessKeyId=)[^&]*/\1***/g; s/(Signature=)[^&]*/\1***/g' | head -20 >&2 || true
    return 1
  fi
  printf '%s' "$out"
}

jget() { "$PY" -c "import json,sys
d=json.load(sys.stdin)
for k in sys.argv[1:]:
    if isinstance(d, list):
        d = d[int(k)] if k.isdigit() and len(d) > int(k) else {}
    else:
        d = (d or {}).get(k) or {}
print(d if not isinstance(d,(dict,list)) else '')" "$@"; }

# ------------------------------------------------------------------ state
[[ -f "$STATE" ]] || : > "$STATE"
set_state() {
  local k="$1" v="$2"
  if grep -q "^${k}=" "$STATE"; then
    awk -v k="$k" -v v="$v" '$0 ~ "^"k"=" {$0=k"="v} {print}' "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
  else
    printf '%s=%s\n' "$k" "$v" >> "$STATE"
  fi
}
get_state() { grep -m1 "^$1=" "$STATE" 2>/dev/null | cut -d= -f2- || true; }

# ------------------------------------------------------------------ 本地 oss2
ensure_oss_py() {
  local c
  for c in "$ROOT/.tools/venv-oss/Scripts/python.exe" "$ROOT/.tools/venv-oss/bin/python"; do
    if [[ -f "$c" ]] && "$c" -c "import oss2" >/dev/null 2>&1; then echo "$c"; return 0; fi
  done
  if "$PY" -c "import oss2" >/dev/null 2>&1; then echo "$PY"; return 0; fi
  log "本地缺 oss2，建隔离 venv：.tools/venv-oss"
  "$PY" -m venv "$ROOT/.tools/venv-oss" || die "建 venv 失败"
  for c in "$ROOT/.tools/venv-oss/Scripts/python.exe" "$ROOT/.tools/venv-oss/bin/python"; do
    [[ -f "$c" ]] || continue
    "$c" -m pip install -q --disable-pip-version-check \
        -i https://mirrors.aliyun.com/pypi/simple/ oss2 || die "装 oss2 失败"
    echo "$c"; return 0
  done
  die "找不到 venv 里的 python"
}
OSS_PY=""
load_oss_py() { OSS_PY="$(ensure_oss_py)"; }
oss_admin() { load_oss_py; "$OSS_PY" "$HERE/_oss_admin.py" "$@"; }

# ------------------------------------------------------------------ 选址
# 优先复用 secrets/aliyun.env 里那台交换机所在的可用区 —— 少一个 CreateVSwitch 权限依赖，
# 也少一个要维护的资源。只有它没货时才去别的可用区新建交换机。
pick_zone() {
  local stock prices best pref
  pref=""
  if [[ -n "${ALIYUN_VSWITCH_ID:-}" ]]; then
    pref="$(az ecs DescribeVSwitches --RegionId "$REGION" --VSwitchId "$ALIYUN_VSWITCH_ID" \
            | "$PY" -c "
import json,sys
try:
    v=json.load(sys.stdin).get('VSwitches',{}).get('VSwitch',[])
    print(v[0].get('ZoneId','') if v else '')
except Exception: print('')")"
  fi
  stock="$(az ecs DescribeAvailableResource --RegionId "$REGION" \
            --DestinationResource zone --InstanceType "$TYPE" \
           | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
zs=d.get('AvailableZones',{}).get('AvailableZone',[])
print(','.join(z.get('ZoneId','') for z in zs if z.get('StatusCategory')=='WithStock'))")"
  [[ -n "$stock" ]] || die "$REGION 没有 $TYPE 库存（可用区都无货）"

  prices="$(az ecs DescribeSpotPriceHistory --RegionId "$REGION" \
              --InstanceType "$TYPE" --NetworkType vpc 2>/dev/null \
            | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: print(''); raise SystemExit
best={}
for p in d.get('SpotPrices',{}).get('SpotPriceType',[]):
    z=p.get('ZoneId'); pr=p.get('SpotPrice')
    if z and pr is not None and (z not in best or pr < best[z]): best[z]=pr
print(','.join(f'{z}:{best[z]}' for z in sorted(best)))")"

  best="$(printf '%s\n%s\n%s\n' "$stock" "$prices" "$pref" | "$PY" -c "
import sys
stock=[x for x in sys.stdin.readline().strip().split(',') if x]
prices={}
for kv in sys.stdin.readline().strip().split(','):
    if ':' in kv:
        z,p=kv.split(':',1)
        try: prices[z]=float(p)
        except ValueError: pass
pref=sys.stdin.readline().strip()
cand=[(prices.get(z, 9e9), z) for z in stock]
cand.sort()
pick = pref if pref in stock else (cand[0][1] if cand else '')
print(pick)
print(' '.join(f'{z}={prices.get(z,\"?\")}{\"*\" if z==pref else \"\"}' for _,z in cand))
print(','.join(stock))")"
  echo "$best"
}

ensure_vswitch() {
  local zone="$1" vsw cidr vpc_cidr taken
  vsw="$(get_state STAGE_VSWITCH_ID)"
  if [[ -n "$vsw" ]]; then
    local z
    z="$(az ecs DescribeVSwitches --RegionId "$REGION" --VSwitchId "$vsw" | jget VSwitches VSwitch 0 ZoneId)"
    if [[ "$z" == "$zone" ]]; then echo "$vsw"; return 0; fi
    warn "已有交换机 $vsw 在 $z，与目标可用区 $zone 不符 —— 另建一个" >&2
  fi
  # 复用 secrets/aliyun.env 里那台（同区时最省事，也不用 CreateVSwitch 权限）
  if [[ -n "${ALIYUN_VSWITCH_ID:-}" ]]; then
    local z2
    z2="$(az ecs DescribeVSwitches --RegionId "$REGION" --VSwitchId "$ALIYUN_VSWITCH_ID" | jget VSwitches VSwitch 0 ZoneId)"
    if [[ "$z2" == "$zone" ]]; then
      ok "复用已有交换机 $ALIYUN_VSWITCH_ID（$zone）" >&2
      set_state STAGE_VSWITCH_ID "$ALIYUN_VSWITCH_ID"
      echo "$ALIYUN_VSWITCH_ID"; return 0
    fi
  fi
  VPC_ID="${ALIYUN_VPC_ID:-$(az ecs DescribeVpcs --RegionId "$REGION" --PageSize 30 | jget Vpcs Vpc 0 VpcId)}"
  [[ -n "$VPC_ID" ]] || die "拿不到 VPC"
  vpc_cidr="$(az ecs DescribeVpcs --RegionId "$REGION" --VpcId "$VPC_ID" | jget Vpcs Vpc 0 CidrBlock)"
  taken="$(az ecs DescribeVSwitches --RegionId "$REGION" --VpcId "$VPC_ID" --PageSize 50 \
           | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
print(','.join(v.get('CidrBlock','') for v in d.get('VSwitches',{}).get('VSwitch',[])))")"
  cidr="$("$PY" -c "
import ipaddress,sys
net=ipaddress.ip_network('$vpc_cidr')
taken=[ipaddress.ip_network(x) for x in '$taken'.split(',') if x]
if net.prefixlen>24: sys.exit(1)
for sub in net.subnets(new_prefix=24):
    if not any(sub.overlaps(t) for t in taken):
        print(sub); break")" || die "算不出空闲 /24（VPC $vpc_cidr）"
  local out
  if ! out="$(ali_compat ecs CreateVSwitch --RegionId "$REGION" --ZoneId "$zone" --VpcId "$VPC_ID" \
                --CidrBlock "$cidr" --VSwitchName "qwen4-stage-$zone" 2>&1)"; then
    if printf '%s' "$out" | grep -qi "Forbidden.RAM\|not authorized"; then
      die "当前 AccessKey 没有 ecs:CreateVSwitch 权限，而 $zone 可用区还没有现成交换机。
  两条路（任选）：
  A) 给 RAM 用户加 ecs:CreateVSwitch + ecs:DeleteVSwitch；
  B) 用主账号在该 VPC 下、$zone 可用区手工建一个交换机，
     把 VSwitchId 填到 secrets/aliyun.env 的 ALIYUN_VSWITCH_ID，脚本会自动复用。"
    fi
    die "创建交换机失败：$(printf '%s' "$out" | head -6 | sed 's/^/     /')"
  fi
  vsw="$(printf '%s' "$out" | jget VSwitchId)"
  [[ -n "$vsw" ]] || die "创建交换机失败"
  set_state STAGE_VSWITCH_ID "$vsw"
  set_state STAGE_VSWITCH_CIDR "$cidr"
  ok "已创建交换机 $vsw（$zone / $cidr）" >&2
  echo "$vsw"
}

ensure_sg() {
  local sg="${ALIYUN_SECURITY_GROUP_ID:-}" cidr="${ALIYUN_SSH_SOURCE_CIDR:-}"
  [[ -n "$sg" ]] || die "secrets/aliyun.env 里没有 ALIYUN_SECURITY_GROUP_ID（先跑 01_create_instance.sh）"
  if [[ -z "$cidr" || "$cidr" == *"你的"* ]]; then
    cidr="$(curl -4 -s --max-time 10 https://ipv4.icanhazip.com 2>/dev/null | tr -d '\r\n ')" || true
    [[ -n "$cidr" && "$cidr" != *":"* ]] || die "没有 ALIYUN_SSH_SOURCE_CIDR，也探测不到本机公网 IPv4"
    cidr="$cidr/32"
  fi
  local out
  out="$(ali_compat ecs AuthorizeSecurityGroup --RegionId "$REGION" --SecurityGroupId "$sg" \
          --IpProtocol tcp --PortRange 22/22 --SourceCidrIp "$cidr" --Priority 1 \
          --Description "stage ssh" 2>&1)" || true
  if printf '%s' "$out" | grep -qi "Existed\|already exist"; then
    ok "安全组 $sg 已放行 22 ← $cidr" >&2
  elif printf '%s' "$out" | grep -q "RequestId"; then
    ok "安全组 $sg 新放行 22 ← $cidr" >&2
  else
    warn "放行 22 的返回不明：$(printf '%s' "$out" | head -2 | tr '\n' ' ')" >&2
  fi
  # 只把值打到 stdout，日志一律走 stderr —— 否则 $(...) 会把日志当成返回值
  echo "$sg"
}

ensure_image() {
  local img="${ALIYUN_STAGE_IMAGE_ID:-}"
  if [[ -n "$img" ]]; then echo "$img"; return 0; fi
  img="$(query_image "$REGION" "${ALIYUN_UBUNTU_IMAGE_PATTERN:-ubuntu_22_04*x64*alibase*.vhd}" "with_gpu_driver" | cut -d'|' -f1)"
  [[ -n "$img" ]] || die "找不到 Ubuntu 22.04 公共镜像"
  echo "$img"
}

ensure_bucket() {
  local b="${BUCKET_OPT:-$(get_state STAGE_BUCKET)}"
  if [[ -z "$b" ]]; then
    b="qwen4-stage-$("$PY" -c "import random,string;print(''.join(random.choice(string.ascii_lowercase+string.digits) for _ in range(8)))")"
  fi
  oss_admin create-bucket --bucket "$b" --endpoint "oss-$REGION.aliyuncs.com" --region "$REGION" >/dev/null \
    || die "创建 OSS 桶失败（见上面报错）"
  oss_admin bucket-exists --bucket "$b" --endpoint "oss-$REGION.aliyuncs.com" 2>&1 | sed 's/^/  /' >&2
  set_state STAGE_BUCKET "$b"
  echo "$b"
}

inst_status() {
  az ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$1\"]" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
i=(d.get('Instances',{}).get('Instance',[]) or [{}])[0]
vpc=i.get('VpcAttributes') or {}
pip=(vpc.get('PrivateIpAddress') or {})
pip=pip.get('IpAddress') if isinstance(pip,dict) else pip
print(i.get('Status',''), (pip[0] if isinstance(pip,list) and pip else ''))"
}

# ================================================================== plan
do_plan() {
  step "1. 规格与计费"
  echo "  地域/可用区 : $REGION / ${ZONE_OPT:-自动}"
  echo "  实例规格   : $TYPE（抢占式 SpotAsPriceGo，中断行为 Stop）"
  echo "  本地盘     : 1×894GiB NVMe（下载落这里，不占系统盘）"
  echo "  系统盘     : ${DISK_SIZE}GiB ${DISK_CATEGORY}${DISK_PL:+ $DISK_PL}（仅装系统，模型落本地 NVMe）"
  echo "  EIP        : $EIP_CHARGE，峰值 ${EIP_BW}Mbps（$([[ $EIP_GUARANTEED -eq 1 ]] && echo 有保障 || echo 尽力而为)）"
  echo "  自动释放   : ${AUTO_RELEASE_HOURS} 小时后（兜底，防止忘记删）"

  step "2. 库存与价格"
  local out zone prices stock
  out="$(pick_zone)"
  zone="${ZONE_OPT:-$(echo "$out" | sed -n 1p)}"
  prices="$(echo "$out" | sed -n 2p)"
  stock="$(echo "$out" | sed -n 3p)"
  echo "  有货可用区 : $stock"
  echo "  抢占价     : $prices    （* = 现有交换机所在区，优先复用）"
  echo "  → 目标可用区：$zone"
  local spot
  spot="$(echo "$prices" | tr ' ' '\n' | grep "^$zone=" | cut -d= -f2)"
  if [[ -n "$spot" && "$spot" != "?" ]]; then
    echo "  预估 1 小时：实例 ¥${spot} + EIP 保有费 ¥0.02 + 公网流量 ¥0（下载是入方向，免费）≈ ¥$(awk -v a="$spot" 'BEGIN{printf "%.2f", a+0.02}')"
    echo "  参考：同等按量付费 1.88 元/小时 → 抢占约 $(awk -v a="$spot" 'BEGIN{printf "%.0f", (1-a/1.88)*100}')% 折扣"
  fi

  step "3. 会创建什么"
  echo "  OSS 桶     : ${BUCKET_OPT:-（自动生成 qwen4-stage-xxxxxxxx）}  @ oss-$REGION"
  echo "  对象前缀   : $PREFIX/（35 个文件 / 42.6GB）"
  echo "  交换机     : $(get_state STAGE_VSWITCH_ID || echo 新建)"
  echo "  安全组     : ${ALIYUN_SECURITY_GROUP_ID:-（缺）}"
  echo "  镜像       : $(ensure_image)"
  echo
  echo "  ⚠ EIP 单实例峰值上限：按流量 200Mbps / 按固定带宽 500Mbps；"
  echo "    5Gbps 是「单地域单账号所有按流量 EIP 的总和」，单个 EIP 拿不到。"
  echo "    且 $TYPE 网卡只有 1Gbps → 实际下载上限 ~25MB/s（200Mbps），42.6GB 约 30 分钟。"
  echo "    想更快只能换网卡更大的规格（i2.2xlarge 是 2Gbps），但 EIP 200Mbps 仍卡在前面。"
}

# ================================================================== up
do_up() {
  step "1. 选址"
  local out zone
  out="$(pick_zone)"
  zone="${ZONE_OPT:-$(echo "$out" | sed -n 1p)}"
  [[ -n "$zone" ]] || die "选不出可用区"
  ok "$TYPE 有货且最便宜：$zone（$(echo "$out" | sed -n 2p)）"
  set_state STAGE_ZONE "$zone"

  step "2. 网络"
  local vsw sg
  vsw="$(ensure_vswitch "$zone" | tail -n1)"
  sg="$(ensure_sg | tail -n1)"

  step "3. 镜像"
  local img; img="$(ensure_image)"; ok "镜像 $img"

  step "4. OSS 桶"
  local bucket; bucket="$(ensure_bucket | tail -n1)"

  step "5. 创建抢占式实例"
  local rel name iid out
  name="qwen4-stage-$(date +%m%d-%H%M)"
  rel="$("$PY" -c "
import datetime
print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(hours=$AUTO_RELEASE_HOURS))
      .strftime('%Y-%m-%dT%H:%M:%SZ'))")"
  if [[ "$DRY" -eq 1 ]]; then
    warn "dry-run：跳过 RunInstances"
    return 0
  fi
  # ⚠ 本地盘实例（i 系列）不支持 SpotInterruptionBehavior=Stop
  #    （API 报 InvalidSpotInterruptionBehavior.LocalDiskNotSupport）：
  #    被抢占时实例**直接释放**，本地盘数据一起没。所以断点只能靠 OSS 侧"已传就跳过"。
  if ! out="$(ali_compat ecs RunInstances --RegionId "$REGION" --ZoneId "$zone" \
          --ImageId "$img" --InstanceType "$TYPE" --InstanceName "$name" \
          --SecurityGroupId "$sg" --VSwitchId "$vsw" \
          --InstanceChargeType PostPaid --SpotStrategy SpotAsPriceGo \
          --SystemDisk.Category "$DISK_CATEGORY" --SystemDisk.Size "$DISK_SIZE" \
          "${DISK_PL_ARGS[@]}" \
          --KeyPairName "${ALIYUN_KEY_PAIR_NAME:?secrets/aliyun.env 缺 ALIYUN_KEY_PAIR_NAME}" \
          --AutoReleaseTime "$rel" \
          --ClientToken "stage-$RANDOM-$RANDOM" 2>&1)"; then
    printf '%s\n' "$out" | sed -E 's/(AccessKeyId=)[^&]*/\1***/g' | head -15 >&2
    die "RunInstances 失败（上面是原始返回）"
  fi
  iid="$(printf '%s' "$out" | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: print(''); raise SystemExit
s=d.get('InstanceIdSets',{}).get('InstanceIdSet',[])
print(d.get('InstanceId') or (s[0] if s else ''))")"
  [[ -n "$iid" ]] || die "RunInstances 没返回 InstanceId"
  set_state STAGE_INSTANCE_ID "$iid"; set_state STAGE_INSTANCE_NAME "$name"
  ok "实例 $iid（$name）已提交，$AUTO_RELEASE_HOURS 小时后自动释放"

  step "6. 等 Running"
  local st pip i
  for i in $(seq 1 60); do
    read -r st pip <<< "$(inst_status "$iid")"
    printf '\r  状态 %-22s 私网 %s   ' "${st:-?}" "${pip:-?}"
    [[ "$st" == "Running" ]] && break
    sleep 5
  done
  echo
  [[ "$st" == "Running" ]] || die "实例没起来（状态 $st），到控制台看原因"

  step "7. 分配并绑定 EIP"
  local eipout aid ip
  eipout="$(az vpc AllocateEipAddress --RegionId "$REGION" \
             --InternetChargeType "$EIP_CHARGE" --Bandwidth "$EIP_BW" \
             --ClientToken "eip-$RANDOM-$RANDOM")" \
    || die "AllocateEipAddress 失败（权限或带宽参数）"
  aid="$(printf '%s' "$eipout" | jget AllocationId)"
  ip="$(printf '%s' "$eipout" | jget EipAddress)"
  [[ -n "$aid" ]] || die "没拿到 AllocationId：$eipout"
  set_state STAGE_EIP_ALLOC "$aid"; set_state STAGE_EIP_ADDR "$ip"
  ok "EIP $ip（$aid，$EIP_CHARGE ${EIP_BW}Mbps）"

  az vpc AssociateEipAddress --RegionId "$REGION" --AllocationId "$aid" \
     --InstanceId "$iid" --InstanceType EcsInstance >/dev/null \
    || die "AssociateEipAddress 失败"
  ok "已绑定到 $iid"

  step "8. 等 SSH"
  local up=0
  for i in $(seq 1 40); do
    if ssh -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
           -o ConnectTimeout=5 -o LogLevel=ERROR "root@$ip" true 2>/dev/null; then up=1; break; fi
    printf '\r  等 sshd… %ss  ' $((i*5))
    sleep 5
  done
  echo
  [[ "$up" -eq 1 ]] || warn "SSH 还不通（镜像首次启动可能要 1-2 分钟）—— run 阶段会再等"
  ok "落地：ssh -i $KEY_PATH root@$ip"
  echo
  log "下一步：bash scripts/local/aliyun/10_stage_to_oss.sh run"
}

# ================================================================== run
do_run() {
  local iid ip
  iid="$(get_state STAGE_INSTANCE_ID)"; ip="$(get_state STAGE_EIP_ADDR)"
  [[ -n "$iid" && -n "$ip" ]] || die "没有实例/EIP 记录，先跑 up"
  local bucket; bucket="$(get_state STAGE_BUCKET)"
  [[ -n "$bucket" ]] || die "state 里没有桶名"
  [[ -f "$KEY_PATH" ]] || die "找不到私钥 $KEY_PATH"

  sshx() { ssh -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
                -o ConnectTimeout=10 -o ServerAliveInterval=30 -o LogLevel=ERROR "$@" ; }

  step "1. 生成文件清单（本地，走 hf-mirror 的 tree API）"
  # 清单路径放在项目内，避免 MSYS 的 /tmp 与 Windows python 的 /tmp 对不上
  local man="$ROOT/secrets/stage-manifest.json"
  "$PY" "$ROOT/scripts/local/fetch_hf_model.py" --repo "$REPO" --manifest-out "$man" >/dev/null \
    || die "生成清单失败"
  [[ -f "$man" ]] || die "清单没生成：$man"
  "$PY" -c '
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
n=len(d["files"]); t=d["total_bytes"]/2**30
print("  ✔ 清单 %d 个文件 / %.1fGiB" % (n,t))' "$man" \
    || die "读清单失败"

  step "2. 投送脚本与凭据"
  local tmpd; tmpd="$(mktemp -d)"
  cp "$man" "$tmpd/manifest.json"
  cp "$ROOT/scripts/local/fetch_hf_model.py" "$tmpd/"
  cp "$HERE/_oss_upload.py" "$tmpd/"
  cp "$HERE/_stage_remote.sh" "$tmpd/"
  ( umask 077
    cat > "$tmpd/.stage.env" <<EOF
REPO=$REPO
DEST_NAME=$DEST_NAME
BUCKET=$bucket
PREFIX=$PREFIX
OSS_ENDPOINT=oss-$REGION-internal.aliyuncs.com
WORKERS=$WORKERS
UP_THREADS=${ALIYUN_STAGE_UP_THREADS:-4}
OSS_AK=$ALIYUN_ACCESS_KEY_ID
OSS_SK=$ALIYUN_ACCESS_KEY_SECRET
EOF
  )
  scp -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
      "$tmpd/manifest.json" "$tmpd/fetch_hf_model.py" "$tmpd/_oss_upload.py" \
      "$tmpd/_stage_remote.sh" "$tmpd/.stage.env" "root@$ip:/root/" 2>/dev/null \
    || die "scp 失败（检查 EIP/安全组/私钥）"
  rm -rf "$tmpd"
  ok "已投送到 /root/（.stage.env 权限 600，脚本跑完自动 shred）"

  step "3. 远端执行：挂盘 → 下载 → 上传（可重跑续传）"
  sshx "root@$ip" "bash /root/_stage_remote.sh" 2>&1 | tee "$ROOT/secrets/stage-run.log"
  local rc=${PIPESTATUS[0]}
  [[ "$rc" -eq 0 ]] || die "远端脚本失败（exit $rc），日志见 secrets/stage-run.log；修完重跑 run 会续传"
  ok "远端完成"
  echo
  log "下一步：bash scripts/local/aliyun/10_stage_to_oss.sh verify"
}

# ================================================================== verify
do_verify() {
  local bucket; bucket="$(get_state STAGE_BUCKET)"
  [[ -n "$bucket" ]] || die "state 里没有桶名"
  step "独立核验：桶内对象 vs HF 清单"
  local man="$ROOT/secrets/stage-manifest.json"
  "$PY" "$ROOT/scripts/local/fetch_hf_model.py" --repo "$REPO" --manifest-out "$man" >/dev/null \
    || die "生成清单失败"
  oss_admin verify --bucket "$bucket" --prefix "$PREFIX" --manifest "$man" \
                    --endpoint "oss-$REGION.aliyuncs.com"
  local rc=$?
  rm -f "$man"
  if [[ "$rc" -eq 0 ]]; then
    ok "OSS 里的 42.6GB 完整（个数/大小/sha256 全对）"
    set_state STAGE_VERIFIED "1"
    echo "  下一步：bash scripts/local/aliyun/10_stage_to_oss.sh down"
  else
    warn "核验没过 —— 不要删实例，先重跑 run 补齐"
  fi
  return $rc
}

# ================================================================== down
do_down() {
  local iid aid ip
  iid="$(get_state STAGE_INSTANCE_ID)"; aid="$(get_state STAGE_EIP_ALLOC)"; ip="$(get_state STAGE_EIP_ADDR)"
  if [[ "$(get_state STAGE_VERIFIED)" != "1" && "$FORCE" -eq 0 ]]; then
    warn "还没通过 verify，拒绝销毁（确认要删就加 --force）"
    exit 3
  fi
  step "1. 解绑并释放 EIP"
  if [[ -n "$aid" ]]; then
    local est st eout
    est="$(ali vpc DescribeEipAddresses --RegionId "$REGION" --EipAddress "$ip" 2>/dev/null \
           | grep -o '"Status": *"[A-Za-z]*"' | head -1 | sed 's/.*"\([A-Za-z]*\)"$/\1/')"
    ok "EIP 状态：${est:-未知}"
    if [[ "$est" != "Available" ]]; then
      ali_compat vpc UnassociateEipAddress --RegionId "$REGION" --AllocationId "$aid" >/dev/null 2>&1 || true
    fi
    if eout="$(ali_compat vpc ReleaseEipAddress --RegionId "$REGION" --AllocationId "$aid" 2>&1)"; then
      ok "EIP $ip 已释放"
    else
      warn "释放 EIP 失败：$(printf '%s' "$eout" | tr '\n' ' ' | cut -c1-160)"
      warn "到控制台手动删（否则会一直收保有费）：$ip / $aid"
    fi
    set_state STAGE_EIP_ALLOC ""
  else
    ok "没有待释放的 EIP"
  fi

  step "2. 删除实例"
  if [[ -n "$iid" ]]; then
    if az ecs DeleteInstance --RegionId "$REGION" --InstanceId "$iid" --Force true >/dev/null 2>&1; then
      ok "实例 $iid 已删除（本地盘数据一并消失，模型已在 OSS）"
    else
      warn "DeleteInstance 失败，到控制台确认 $iid 状态"
    fi
    set_state STAGE_INSTANCE_ID ""
  else
    ok "没有待删除的实例"
  fi

  step "3. 收尾"
  echo "  保留：OSS 桶 $(get_state STAGE_BUCKET)（prefix $PREFIX/）"
  echo "  保留：交换机 $(get_state STAGE_VSWITCH_ID)（不收费；不要了就在控制台删）"
  echo "  拉取：在任意 cn-hangzhou 实例上"
  echo "        ossutil cp -r oss://$(get_state STAGE_BUCKET)/$PREFIX/ /data/models/$DEST_NAME/ --endpoint oss-$REGION-internal.aliyuncs.com"
}

# ================================================================== main
case "$CMD" in
  plan)   do_plan ;;
  up)     do_up ;;
  run)    do_run ;;
  verify) do_verify ;;
  down)   do_down ;;
  all)
    do_plan
    do_up
    do_run
    if do_verify; then
      if [[ "$KEEP" -eq 1 ]]; then
        log "--keep：实例保留，手动 down 或等自动释放"
      else
        do_down
      fi
    else
      warn "核验没过 → 不销毁实例。修完 run 再 verify"
      exit 1
    fi
    ;;
  status)
    echo "实例 : $(get_state STAGE_INSTANCE_ID)  EIP: $(get_state STAGE_EIP_ADDR)"
    echo "桶   : $(get_state STAGE_BUCKET)  前缀: $PREFIX"
    echo "可用区: $(get_state STAGE_ZONE)  交换机: $(get_state STAGE_VSWITCH_ID)"
    echo "已核验: $(get_state STAGE_VERIFIED)"
    ;;
  *) echo "用法：$0 {plan|up|run|verify|down|all|status} [--keep] [--force] [--bucket NAME] [--zone Z] [--workers N] [--eip-guaranteed]"; exit 2 ;;
esac