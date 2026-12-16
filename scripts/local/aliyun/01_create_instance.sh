#!/usr/bin/env bash
# ============================================================
# 阿里云 ECS 自动创建实例（第 2 步 · 第 1 个动作）
#
# 一条命令把整套基础设施拉起来：
#   VPC → 交换机 → 安全组(+规则) → 镜像查找 → 密钥对导入
#   → RunInstances（抢占式 / 节省停机 / 单盘不随实例释放）
#   → 回填 secrets/aliyun.env
#
# 用法：
#   bash scripts/local/aliyun/01_create_instance.sh --dry-run   # 只校验参数，不真的创建
#   bash scripts/local/aliyun/01_create_instance.sh             # 真的创建
#   bash scripts/local/aliyun/01_create_instance.sh --postpaid  # 临时改成按量付费（配额/缺货时用）
#
# 前置：secrets/aliyun.env 已填好 AccessKey；已跑过 00_preflight.sh
# ============================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"

DRY_RUN=0
CHARGE_OVERRIDE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)  DRY_RUN=1; shift ;;
    --postpaid) CHARGE_OVERRIDE="PostPaid"; shift ;;
    -h|--help)  sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m[create]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[create] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

# ------------------------------------------------------------------ 载入配置
# shellcheck source=../../_lib/common.sh
source "$ROOT/scripts/_lib/common.sh"

[[ -f "$ENV_FILE" ]] || die "找不到 $ENV_FILE
  先准备凭据：cp secrets/aliyun.env.example secrets/aliyun.env
  凭据也可以单独放 secrets/access-token.env（推荐；密钥不要贴在聊天里）"
load_env_file "$ENV_FILE"

load_aliyun_credentials \
  || die "没读到可用的 AccessKey。
  把 ALIYUN_ACCESS_KEY_ID / ALIYUN_ACCESS_KEY_SECRET 写进 secrets/access-token.env
  （或 secrets/aliyun.env）—— 这两个文件都已在 .gitignore 里，不会进仓库。"

# load_aliyun_credentials 会再次读取 secrets/aliyun.env；若 ENV_FILE 指向 overlay，
# 这里重新加载一次，确保新分层传入的规格/磁盘等覆盖最终生效。
load_env_file "$ENV_FILE"

ALIYUN_BIN="$(resolve_cli)" || die "未找到 aliyun CLI
  下载 https://aliyuncli.alicdn.com/aliyun-cli-windows-amd64.zip 解压到 $ROOT/.tools/aliyun/
  或从 https://github.com/aliyun/aliyun-cli/releases 下载后放进 PATH"

ensure_cli_profile || die "生成 CLI profile 失败（$CLI_CONFIG_PATH）—— 检查 secrets/access-token.env"

PY="$(pick_python)" || die "需要 python3 或 python"
REGION="${ALIYUN_REGION:-cn-hangzhou}"
ZONE="${ALIYUN_ZONE:-}"
INSTANCE_TYPE="${ALIYUN_INSTANCE_TYPE:-ecs.gn8ia.4xlarge}"
INSTANCE_NAME="${ALIYUN_INSTANCE_NAME:-qwen4-l20}"
CHARGE_TYPE="${CHARGE_OVERRIDE:-${ALIYUN_INSTANCE_CHARGE_TYPE:-PostPaid}}"
SPOT_STRATEGY="${ALIYUN_SPOT_STRATEGY:-SpotAsPriceGo}"
SPOT_INTERRUPTION="${ALIYUN_SPOT_INTERRUPTION_BEHAVIOR:-Stop}"
DISK_SIZE="${ALIYUN_SYSTEM_DISK_SIZE:-200}"
DISK_CATEGORY="${ALIYUN_SYSTEM_DISK_CATEGORY:-cloud_essd}"
DISK_PL="${ALIYUN_SYSTEM_DISK_PERFORMANCE_LEVEL:-PL1}"
BANDWIDTH="${ALIYUN_INTERNET_MAX_BANDWIDTH_OUT:-30}"
INET_CHARGE="${ALIYUN_INTERNET_CHARGE_TYPE:-PayByTraffic}"

# aliyun 调用，失败直接打印并退出
az() {
  local out
  if ! out="$(ali_compat "$@" 2>&1)"; then
    # head 提前退出会让上游收到 SIGPIPE，pipefail 下会让 set -e 直接退出 → 兜住
    printf '%s\n' "$out" | head -30 >&2 || true
    die "aliyun $1 调用失败"
  fi
  printf '%s' "$out"
}

# 回填 secrets/aliyun.env
set_env() {
  local key="$1" val="$2"
  [[ -f "$ENV_FILE" ]] || { printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"; return; }
  if grep -q "^${key}=" "$ENV_FILE"; then
    awk -v k="$key" -v v="$val" '$0 ~ "^"k"=" {$0=k"="v} {print}' "$ENV_FILE" > "$ENV_FILE.tmp" \
      && mv "$ENV_FILE.tmp" "$ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
  fi
}

log "地域 $REGION　规格 $INSTANCE_TYPE　计费 $CHARGE_TYPE/$SPOT_STRATEGY"
if [[ "$DRY_RUN" -eq 1 ]]; then log "模式：--dry-run（只校验参数，不会真的创建）"; fi

# ------------------------------------------------------------------ 1. 可用区
step "1. 可用区"
# 交换机是可用区绑定的：指定了 VSwitch 就必须在同一个可用区起实例。
# 这条很关键 —— 账号里现成的交换机在 cn-hangzhou-b，而 L20 库存常常在别的区。
VSW_ZONE=""
if [[ -n "${ALIYUN_VSWITCH_ID:-}" ]]; then
  VSW_ZONE="$(az ecs DescribeVSwitches --RegionId "$REGION" --VSwitchId "$ALIYUN_VSWITCH_ID" \
    | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    v=d.get('VSwitches',{}).get('VSwitch',[])
    print(v[0].get('ZoneId','') if v else '')
except Exception:
    print('')
")"
  if [[ -n "$VSW_ZONE" ]]; then
    ok "指定交换机 $ALIYUN_VSWITCH_ID 位于 $VSW_ZONE"
  else
    warn "查不到交换机 $ALIYUN_VSWITCH_ID 的可用区"
  fi
fi

# DescribeAvailableResource 在当前 CLI 版本只认 --DestinationResource zone，
# 返回里 StatusCategory = WithStock 的才是有货的可用区
STOCK="$(az ecs DescribeAvailableResource --RegionId "$REGION" --DestinationResource zone \
         --InstanceType "$INSTANCE_TYPE")"
STOCK_ZONES="$(printf '%s' "$STOCK" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    zs=d.get('AvailableZones',{}).get('AvailableZone',[])
    print(','.join(z.get('ZoneId','') for z in zs if z.get('StatusCategory')=='WithStock'))
except Exception:
    print('')
")"

if [[ -n "$VSW_ZONE" ]]; then
  # 交换机所在区就是实例所在区
  if [[ -n "$STOCK_ZONES" && ",$STOCK_ZONES," != *",$VSW_ZONE,"* ]]; then
    die "交换机在 $VSW_ZONE，但 $INSTANCE_TYPE 在那里没货（有货的是：$STOCK_ZONES）。
  两个办法：换一个可用区有货的交换机，或等 $VSW_ZONE 补货。"
  fi
  ZONE="$VSW_ZONE"
  ok "可用区跟着交换机走：$ZONE"
  set_env ALIYUN_ZONE "$ZONE"
elif [[ -z "$ZONE" ]]; then
  ZONE="${STOCK_ZONES%%,*}"
  [[ -n "$ZONE" ]] || die "$REGION 当前没有 $INSTANCE_TYPE 库存。
  换地域试试，或到控制台申请 GPU 配额。
  接口返回的有货可用区：${STOCK_ZONES:-（空）}"
  ok "自动选了有货的可用区：$ZONE"
  set_env ALIYUN_ZONE "$ZONE"
else
  if [[ -n "$STOCK_ZONES" && ",$STOCK_ZONES," != *",$ZONE,"* ]]; then
    warn "指定的可用区 $ZONE 当前没货 —— 有货的是：$STOCK_ZONES"
    warn "继续用 $ZONE 创建大概率失败，建议改 secrets/aliyun.env 的 ALIYUN_ZONE"
  else
    ok "可用区：$ZONE"
  fi
fi

# ------------------------------------------------------------------ 2. VPC
step "2. VPC 与交换机"
VPC_ID="${ALIYUN_VPC_ID:-}"
VPC_CIDR=""
if [[ -z "$VPC_ID" ]]; then
  EXIST="$(az ecs DescribeVpcs --RegionId "$REGION" --PageSize 30)"
  VPC_ID="$(printf '%s' "$EXIST" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
vs=d.get('Vpcs',{}).get('Vpc',[])
print(vs[0].get('VpcId') if vs else '')
")"
  if [[ -n "$VPC_ID" ]]; then
    ok "复用已有 VPC：$VPC_ID"
  else
    VPC_ID="$(az ecs CreateVpc --RegionId "$REGION" --VpcName qwen4-vpc \
              --CidrBlock 10.90.0.0/16 --Description "qwen4-test" \
              | "$PY" -c "import json,sys; print(json.load(sys.stdin).get('VpcId',''))")"
    ok "已创建 VPC：$VPC_ID"
  fi
  set_env ALIYUN_VPC_ID "$VPC_ID"
else
  ok "VPC：$VPC_ID"
fi

# VPC 网段 —— 决定交换机子网能取哪一段
VPC_CIDR="$(az ecs DescribeVpcs --RegionId "$REGION" --VpcId "$VPC_ID" \
  | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    vs=d.get('Vpcs',{}).get('Vpc',[])
    print(vs[0].get('CidrBlock','') if vs else '')
except Exception:
    print('')
")"
ok "VPC 网段：${VPC_CIDR:-未知}"

VSWITCH_ID="${ALIYUN_VSWITCH_ID:-}"
if [[ -z "$VSWITCH_ID" ]]; then
  # 交换机子网必须落在 VPC 网段内。
  # 复用默认 VPC（172.16.0.0/12）时不能沿用 10.90.x.x，所以现算一个没被占用的 /24。
  VSW_CIDR=""
  VSW_ALL="$(az ecs DescribeVSwitches --RegionId "$REGION" --VpcId "$VPC_ID" --PageSize 50)"
  VSW_CIDR="$(printf '%s' "$VSW_ALL" | "$PY" -c "
import json, sys, ipaddress
try:
    d=json.load(sys.stdin)
except Exception:
    print(''); raise SystemExit
vpcs=d.get('VSwitches',{}).get('VSwitch',[])
net=ipaddress.ip_network('$VPC_CIDR') if '$VPC_CIDR' else None
if net is None:
    print(''); raise SystemExit
taken=[]
for v in vpcs:
    try: taken.append(ipaddress.ip_network(v.get('CidrBlock','')))
    except Exception: pass
if net.prefixlen > 24:
    print(''); raise SystemExit
for sub in net.subnets(new_prefix=24):
    if not any(sub.overlaps(t) for t in taken):
        print(str(sub)); break
")"
  [[ -n "$VSW_CIDR" ]] || die "算不出可用的交换机子网（VPC 网段 $VPC_CIDR）。
  在 secrets/aliyun.env 里手工填 ALIYUN_VSWITCH_ID 复用已有交换机，或换 VPC"

  VSW_OUT=""
  if ! VSW_OUT="$(ali_compat ecs CreateVSwitch --RegionId "$REGION" --VSwitchName "qwen4-vsw-$ZONE" \
                   --VpcId "$VPC_ID" --CidrBlock "$VSW_CIDR" --ZoneId "$ZONE" 2>&1)"; then
    if printf '%s' "$VSW_OUT" | grep -qi "Forbidden.RAM\|not authorized"; then
      die "当前 AccessKey 没有创建交换机的权限（Forbidden.RAM）。两个办法：
  A) 给 RAM 子账号 'ecs-user' 加权限（推荐）：
     控制台 → RAM → 访问控制 → 权限策略 → 新建自定义策略 → 加上
       ecs:CreateVSwitch、ecs:DeleteVSwitch
     然后挂到 ecs-user 这个用户上（立即生效，不用等）。
  B) 用主账号在控制台手工建一个交换机（可用区 $ZONE，VPC $VPC_ID），
     把 VSwitchId 填进 secrets/aliyun.env 的 ALIYUN_VSWITCH_ID，脚本会直接复用。"
    fi
    die "创建交换机失败：
$(printf '%s' "$VSW_OUT" | head -6 | sed 's/^/     /')"
  fi
  VSWITCH_ID="$(printf '%s' "$VSW_OUT" | "$PY" -c "import json,sys; print(json.load(sys.stdin).get('VSwitchId',''))")"
  ok "已创建交换机：$VSWITCH_ID（$ZONE / $VSW_CIDR）"
  set_env ALIYUN_VSWITCH_ID "$VSWITCH_ID"
else
  ok "交换机：$VSWITCH_ID"
fi

# ------------------------------------------------------------------ 3. 安全组
step "3. 安全组"
SSH_CIDR="${ALIYUN_SSH_SOURCE_CIDR:-}"
if [[ -z "$SSH_CIDR" || "$SSH_CIDR" == *"你的公网IP"* ]]; then
  # 必须强制 IPv4：这台机器默认走 IPv6，拿到 IPv6 地址安全组没法用
  DETECTED=""
  for u in "https://ifconfig.me" "https://ipv4.icanhazip.com" "https://ipinfo.io/ip"; do
    DETECTED="$(curl -4 -s --max-time 10 "$u" 2>/dev/null | tr -d '\r\n ' || true)"
    [[ -n "$DETECTED" && "$DETECTED" != *":"* ]] && break
  done
  if [[ -n "$DETECTED" && "$DETECTED" != *":"* ]]; then
    SSH_CIDR="$DETECTED/32"
    warn "ALIYUN_SSH_SOURCE_CIDR 没填，探测到你的公网 IPv4 是 $DETECTED —— 用 $SSH_CIDR"
    set_env ALIYUN_SSH_SOURCE_CIDR "$SSH_CIDR"
  else
    die "ALIYUN_SSH_SOURCE_CIDR 没填，也探测不到公网 IPv4。
  查一下你的公网 IP，填成 1.2.3.4/32 再跑。
  （不要用 0.0.0.0/0 —— 等于把 SSH 开到全网）"
  fi
fi

SG_ID="${ALIYUN_SECURITY_GROUP_ID:-}"
SG_NEW=0
if [[ -z "$SG_ID" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    SG_ID="sg-dryrun-placeholder"
    warn "dry-run：跳过创建安全组（真跑时会建一个 qwen4-sg）"
  else
    SG_ID="$(az ecs CreateSecurityGroup --RegionId "$REGION" --SecurityGroupName qwen4-sg \
             --Description "qwen4-test: ssh + vllm api" --VpcId "$VPC_ID" \
             | "$PY" -c "import json,sys; print(json.load(sys.stdin).get('SecurityGroupId',''))")"
    [[ -n "$SG_ID" ]] || die "安全组创建失败"
    SG_NEW=1
    ok "已创建安全组：$SG_ID"
    set_env ALIYUN_SECURITY_GROUP_ID "$SG_ID"
  fi
else
  ok "安全组：$SG_ID"
fi

# 放行规则：幂等 —— 已存在就跳过（复用旧安全组时尤其重要，否则连不上）
ensure_sg_rule() {
  local port="$1" prio="$2" desc="$3" out=""
  if [[ "$DRY_RUN" -eq 1 ]]; then
    ok "dry-run：会放行 $port ← $SSH_CIDR"
    return 0
  fi
  if out="$(ali_compat ecs AuthorizeSecurityGroup --RegionId "$REGION" --SecurityGroupId "$SG_ID" \
             --IpProtocol tcp --PortRange "$port/$port" --SourceCidrIp "$SSH_CIDR" \
             --Priority "$prio" --Description "$desc" 2>&1)"; then
    ok "已放行 $port ← $SSH_CIDR"
    return 0
  fi
  if printf '%s' "$out" | grep -qi "Existed\|already exist"; then
    ok "规则已存在：$port ← $SSH_CIDR"
    return 0
  fi
  die "放行 $port 失败：
$(printf '%s' "$out" | head -4 | sed 's/^/     /')"
}
ensure_sg_rule "${ALIYUN_SSH_PORT:-22}" 1 "ssh from my ip"
ensure_sg_rule "${ALIYUN_API_PORT:-8000}" 2 "vllm api"

# ------------------------------------------------------------------ 4. 镜像
step "4. 镜像"
# 公共镜像 ID 跨地域不通用（cn-shenzhen 和 cn-guangzhou 不是同一个），
# 版本还会迭代（名字尾部的日期），所以每次现查，绝不写死。
#
# 阿里云 Ubuntu 镜像命名规则：
#   ubuntu_22_04_x64_100G_with_gpu_driver_and_cuda_alibase_20251229.vhd
#                    │       │        │
#                    │       │        └─ 版本日期，会变
#                    │       └─ 镜像体积 → 系统盘必须 ≥ 它
#                    └─ with_gpu_driver_and_cuda → 带驱动 + CUDA 的那个
#
# 优先用「带驱动」的镜像（省掉 UserData 装驱动这一步，也更稳）。
IMAGE_KIND=""        # gpu = 镜像自带驱动 | plain = 普通镜像 + UserData 装驱动
IMAGE_ID="${ALIYUN_IMAGE_ID:-}"
IMAGE_NAME=""
IMAGE_SIZE=""
IMAGE_CT=""
GPU_IMAGE_PATTERN="${ALIYUN_GPU_IMAGE_PATTERN:-ubuntu_22_04*with_gpu_driver*}"
UBUNTU_IMAGE_PATTERN="${ALIYUN_UBUNTU_IMAGE_PATTERN:-ubuntu_22_04*x64*alibase*.vhd}"

if [[ -n "$IMAGE_ID" ]]; then
  ok "已指定 ImageId：$IMAGE_ID（跳过自动查找）"
  RES="$(query_image "$REGION" "" "" "" "$IMAGE_ID")"
  if [[ -n "$RES" ]]; then
    IFS='|' read -r _ IMAGE_NAME IMAGE_SIZE IMAGE_CT <<< "$RES"
    ok "  $IMAGE_NAME"
    ok "  体积=${IMAGE_SIZE:-?}GiB　发布日期=${IMAGE_CT:-?}"
  else
    warn "查不到这个 ImageId 的元信息（可能是自定义镜像或已下架）"
  fi
else
  if [[ "${ALIYUN_IMAGE_MODE:-auto}" != "plain" ]]; then
    RES="$(query_image "$REGION" "$GPU_IMAGE_PATTERN" "")"
    if [[ -n "$RES" ]]; then
      IFS='|' read -r IMAGE_ID IMAGE_NAME IMAGE_SIZE IMAGE_CT <<< "$RES"
      ok "找到带驱动 + CUDA 的镜像："
      ok "  $IMAGE_NAME"
      ok "  ImageId=$IMAGE_ID"
      ok "  体积=${IMAGE_SIZE:-?}GiB　发布日期=${IMAGE_CT:-?}"
    else
      if [[ "${ALIYUN_IMAGE_MODE:-auto}" == "gpu" ]]; then
        die "ALIYUN_IMAGE_MODE=gpu，但没找到带驱动的镜像（模式：$GPU_IMAGE_PATTERN）。
  换个地域/可用区，或把模式改成 auto 让脚本自动退回普通镜像 + UserData 装驱动"
      fi
      warn "没找到带驱动的镜像（模式：$GPU_IMAGE_PATTERN）"
      warn "→ 退回普通 Ubuntu 镜像 + UserData 装驱动"
    fi
  fi
  if [[ -z "$IMAGE_ID" ]]; then
    RES="$(query_image "$REGION" "$UBUNTU_IMAGE_PATTERN" "with_gpu_driver")"
    if [[ -z "$RES" ]]; then
      # 名字规则对不上时，退到镜像族系查询
      RES="$(query_image "$REGION" "" "" "${ALIYUN_IMAGE_FAMILY:-ubuntu_22_64_lts}")"
    fi
    [[ -n "$RES" ]] || die "没找到可用的 Ubuntu 22.04 公共镜像。
  在 secrets/aliyun.env 里手工填 ALIYUN_IMAGE_ID，或调整 ALIYUN_GPU_IMAGE_PATTERN / ALIYUN_UBUNTU_IMAGE_PATTERN"
    IFS='|' read -r IMAGE_ID IMAGE_NAME IMAGE_SIZE IMAGE_CT <<< "$RES"
    ok "使用普通 Ubuntu 镜像："
    ok "  $IMAGE_NAME"
    ok "  ImageId=$IMAGE_ID"
    ok "  体积=${IMAGE_SIZE:-?}GiB　发布日期=${IMAGE_CT:-?}"
  fi
  set_env ALIYUN_IMAGE_ID "$IMAGE_ID"
  set_env ALIYUN_IMAGE_NAME "$IMAGE_NAME"
fi

# 镜像种类从**名字**判定，而不是从查找路径判定：
# 否则 dry-run 回填了 ImageId 之后，下一次运行会当成"用户手动指定"而丢掉这个信息。
if [[ "$IMAGE_NAME" == *with_gpu_driver* ]]; then
  IMAGE_KIND="gpu"          # 驱动已预装
elif [[ -z "$IMAGE_KIND" ]]; then
  IMAGE_KIND="plain"        # 未知镜像一律按"要装驱动"处理，保证 nvidia-smi 一定有
fi
set_env ALIYUN_IMAGE_KIND "$IMAGE_KIND"

# 系统盘必须 ≥ 镜像体积（API 也会拦，错误码 InvalidSystemDiskSize.LessThanImageSize）
if [[ -n "$IMAGE_SIZE" && "$IMAGE_SIZE" != "0" && "$DISK_SIZE" -lt "$IMAGE_SIZE" ]]; then
  die "系统盘 ${DISK_SIZE}GiB 小于镜像要求的 ${IMAGE_SIZE}GiB。
  把 secrets/aliyun.env 里的 ALIYUN_SYSTEM_DISK_SIZE 调到 ${IMAGE_SIZE} 以上再跑"
fi
if [[ -n "$IMAGE_SIZE" && "$IMAGE_SIZE" != "0" ]]; then
  ok "系统盘 ${DISK_SIZE}GiB ≥ 镜像 ${IMAGE_SIZE}GiB ✔"
fi

# ------------------------------------------------------------------ 5. 密钥对
step "5. SSH 密钥对"
KEY_PAIR="${ALIYUN_KEY_PAIR_NAME:-}"
SSH_KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"
SSH_KEY_PATH="${SSH_KEY_PATH/#\~/$HOME}"        # 支持 ~ 开头（变量里的 ~ 不会被 shell 自动展开）
if [[ -z "$KEY_PAIR" ]]; then
  PUB="${ALIYUN_PUBLIC_KEY:-}"
  if [[ -z "$PUB" ]]; then
    # 自动生成一对 ed25519：私钥只留在本机，只把公钥导入云上
    if [[ ! -f "$SSH_KEY_PATH" ]]; then
      command -v ssh-keygen >/dev/null 2>&1 \
        || die "本机没有 ssh-keygen，而且也没给 ALIYUN_PUBLIC_KEY。
  装 OpenSSH 客户端后重跑，或手动把公钥整行填进 secrets/aliyun.env 的 ALIYUN_PUBLIC_KEY"
      mkdir -p "$(dirname "$SSH_KEY_PATH")"
      ssh-keygen -t ed25519 -f "$SSH_KEY_PATH" -N "" -C "aliyun-qwen4" >/dev/null 2>&1 \
        || die "ssh-keygen 生成密钥失败：$SSH_KEY_PATH"
      ok "已自动生成 SSH 密钥对：$SSH_KEY_PATH（私钥只在本机）"
    fi
    PUB="$(cat "$SSH_KEY_PATH.pub" 2>/dev/null || true)"
    [[ "$PUB" == ssh-* ]] || die "读不到公钥 $SSH_KEY_PATH.pub，手动填 secrets/aliyun.env 的 ALIYUN_PUBLIC_KEY"
    set_env ALIYUN_PUBLIC_KEY "$PUB"
  fi
  [[ "$PUB" == ssh-* ]] || die "ALIYUN_PUBLIC_KEY 格式不对，应该一整行 ssh-ed25519 AAAA... user@host"
  KEY_PAIR="qwen4-$(date +%Y%m%d)"
  # 公钥是公开信息，可以随时记下来；密钥对名只有真的导入云上才记，
  # 否则下一次真跑会拿着一个云上不存在的名字去 RunInstances。
  set_env ALIYUN_PUBLIC_KEY "$PUB"
  set_env ALIYUN_SSH_KEY_PATH "$SSH_KEY_PATH"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    warn "dry-run：跳过导入密钥对（真跑时会导入成 $KEY_PAIR）"
  else
    az ecs ImportKeyPair --RegionId "$REGION" --KeyPairName "$KEY_PAIR" --PublicKeyBody "$PUB" >/dev/null
    ok "已导入密钥对：$KEY_PAIR"
    set_env ALIYUN_KEY_PAIR_NAME "$KEY_PAIR"
  fi
else
  ok "密钥对：$KEY_PAIR"
fi

# ------------------------------------------------------------------ 6. UserData
step "6. UserData"
USERDATA_B64=""
if [[ "$IMAGE_KIND" == "gpu" ]]; then
  # 镜像自带 NVIDIA 驱动 + CUDA，不需要再装一遍
  ok "镜像已自带 NVIDIA 驱动 + CUDA —— 跳过 UserData 装驱动"
  ok "  若启动后 nvidia-smi 不通：控制台用「云助手 RunCommand」手动装，"
  ok "  或把 secrets/aliyun.env 的 ALIYUN_IMAGE_MODE 改成 plain 走 UserData 路线"
else
  # 走 API 创建没有控制台的「安装 GPU 驱动」勾选框，只能用这段官方自动安装脚本
  # gn8ia 支持的组合：Ubuntu 22.04/24.04 + 驱动 580.126.09 + CUDA 13.0.2 + cuDNN 9.19.1.2
  USERDATA_SCRIPT=$(cat <<'EOS'
#!/bin/sh
DRIVER_VERSION="580.126.09"
CUDA_VERSION="13.0.2"
CUDNN_VERSION="9.19.1.2"
IS_INSTALL_eRDMA="FALSE"
IS_INSTALL_RDMA="FALSE"
INSTALL_DIR="/root/auto_install"
auto_install_script="auto_install_v4.0.sh"
script_download_url=$(curl http://100.100.100.200/latest/meta-data/source-address | head -1)"/opsx/ecs/linux/binary/script/${auto_install_script}"
echo $script_download_url
rm -rf $INSTALL_DIR
mkdir -p $INSTALL_DIR
cd $INSTALL_DIR && wget -t 10 --timeout=10 $script_download_url && bash ${INSTALL_DIR}/${auto_install_script} $DRIVER_VERSION $CUDA_VERSION $CUDNN_VERSION $IS_INSTALL_RDMA $IS_INSTALL_eRDMA
echo "=== driver install finished ==="
nvidia-smi > /root/auto_install/nvidia-smi.log 2>&1
EOS
)
  USERDATA_B64="$(printf '%s' "$USERDATA_SCRIPT" | base64 | tr -d '\n')"
  ok "UserData 已编码（驱动 580.126.09 / CUDA 13.0.2 / cuDNN 9.19.1.2）"
fi

# ------------------------------------------------------------------ 7. 组装参数
step "7. 组装 RunInstances 参数"
AUTO_RELEASE=""
if [[ "${ALIYUN_AUTO_RELEASE_HOURS:-12}" != "0" ]]; then
  # ISO 8601，UTC+0：yyyy-MM-ddTHH:mm:ssZ
  AUTO_RELEASE="$("$PY" -c "
import datetime, sys
print((datetime.datetime.utcnow() + datetime.timedelta(hours=int(sys.argv[1])))
      .strftime('%Y-%m-%dT%H:%M:%SZ'))
" "${ALIYUN_AUTO_RELEASE_HOURS:-12}")"
  ok "自动释放时间：$AUTO_RELEASE（UTC）"
fi

SPOT_ARGS=()
if [[ "$CHARGE_TYPE" == "PostPaid" && "$SPOT_STRATEGY" != "NoSpot" ]]; then
  SPOT_ARGS+=(--SpotStrategy "$SPOT_STRATEGY")
  if [[ "$SPOT_STRATEGY" == "SpotWithPriceLimit" ]]; then
    [[ -n "${ALIYUN_SPOT_PRICE_LIMIT:-}" ]] || die "SpotWithPriceLimit 必须填 ALIYUN_SPOT_PRICE_LIMIT"
    SPOT_ARGS+=(--SpotPriceLimit "$ALIYUN_SPOT_PRICE_LIMIT")
  fi
  # ⚠️ 这里刻意不传 SpotDuration：
  #    0 = 「无确定使用时长」（最便宜、无保护期）  1 = 「设定实例使用1小时」（有1小时保护期，较贵）
  #    SpotDuration 默认就是 0，所以不传 = 无确定使用时长 ✅
  #    而当前 aliyun CLI 3.0.20 的 RunInstances 元数据里没有 --SpotDuration，--force 也塞不进去，
  #    所以只能走默认值（正好是我们要的）。
  SPOT_ARGS+=(--SpotInterruptionBehavior "$SPOT_INTERRUPTION")
  ok "抢占策略：$SPOT_STRATEGY　中断模式：$SPOT_INTERRUPTION　使用时长：无确定使用时长（默认 SpotDuration=0）"
fi

RUN_ARGS=(
  ecs RunInstances
  --RegionId "$REGION"
  --ZoneId "$ZONE"
  --ImageId "$IMAGE_ID"
  --InstanceType "$INSTANCE_TYPE"
  --InstanceName "$INSTANCE_NAME"
  --SecurityGroupId "$SG_ID"
  --VSwitchId "$VSWITCH_ID"
  --InstanceChargeType "$CHARGE_TYPE"
  --InternetChargeType "$INET_CHARGE"
  --InternetMaxBandwidthOut "$BANDWIDTH"
  --IoOptimized optimized
  --SystemDisk.Category "$DISK_CATEGORY"
  --SystemDisk.Size "$DISK_SIZE"
  --SystemDisk.PerformanceLevel "$DISK_PL"
  --SystemDisk.DiskName "qwen4-system"
  --KeyPairName "$KEY_PAIR"
)
if [[ -n "$USERDATA_B64" ]]; then RUN_ARGS+=(--UserData "$USERDATA_B64"); fi
if [[ ${#SPOT_ARGS[@]} -gt 0 ]]; then RUN_ARGS+=("${SPOT_ARGS[@]}"); fi
if [[ -n "$AUTO_RELEASE" ]]; then RUN_ARGS+=(--AutoReleaseTime "$AUTO_RELEASE"); fi

echo "  系统盘 : ${DISK_SIZE} GiB ${DISK_CATEGORY} ${DISK_PL}（单盘，不挂数据盘）"
echo "  网络   : ${INET_CHARGE} 峰值 ${BANDWIDTH} Mbps"
echo "  密钥对 : $KEY_PAIR"
echo

# ------------------------------------------------------------------ 8. DryRun
step "8. 参数校验（DryRun）"
# 注意：--dryrun 是 aliyun CLI 的全局 flag（本地校验 + 打印请求，不调 API）；
# 而 API 参数 --DryRun true 会被 ECS 拒掉（DryRunOperation）。
# ClientToken 必须每次不同：同一个 token 会让 API 认为是同一次请求而直接返回旧结果
DRY_OUT=""
DRY_OUT="$(ali --dryrun "${RUN_ARGS[@]}" --ClientToken "qwen4-dry-$$-$(date +%s)" 2>&1)" || true
if printf '%s' "$DRY_OUT" | grep -q "Skip invoke in dry-run mode"; then
  ok "参数校验通过（CLI 本地校验，没有真正调用 API）"
else
  warn "DryRun 输出异常，先看一眼："
  # 输出里带 AccessKeyId 和签名，必须打码
  printf '%s\n' "$DRY_OUT" \
    | sed -E 's/(AccessKeyId=)[^&]*/\1***MASKED***/g; s/(Signature=)[^&]*/\1***MASKED***/g' \
    | head -12 | sed 's/^/     /' || true
  die "参数没过本地校验，先修上面的问题再重跑"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo
  log "--dry-run 结束，没有创建任何资源。去掉 --dry-run 就会真的创建。"
  exit 0
fi

# ------------------------------------------------------------------ 9. 真创建
step "9. 创建实例"
CREATE_OUT="$(az "${RUN_ARGS[@]}" --ClientToken "qwen4-run-$$-$(date +%s)")"
printf '%s\n' "$CREATE_OUT" | head -20 | sed 's/^/     /' || true
INSTANCE_ID="$(printf '%s' "$CREATE_OUT" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
iid=d.get('InstanceId')
if not iid:
    s=d.get('InstanceIdSets',{}).get('InstanceIdSet',[])
    iid=s[0] if s else ''
print(iid or '')
")"
[[ -n "$INSTANCE_ID" ]] || die "没拿到 InstanceId，原始返回：$CREATE_OUT"
ok "实例已创建：$INSTANCE_ID"
set_env ALIYUN_INSTANCE_ID "$INSTANCE_ID"

# ------------------------------------------------------------------ 10. 磁盘不随实例释放
step "10. 系统盘设为「不随实例释放」"
DISK_ID=""
for i in $(seq 1 30); do
  DISKS="$(az ecs DescribeDisks --RegionId "$REGION" --InstanceId "$INSTANCE_ID")"
  DISK_ID="$(printf '%s' "$DISKS" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
for x in d.get('Disks',{}).get('Disk',[]):
    if x.get('Type')=='system':
        print(x.get('DiskId')); break
")"
  if [[ -n "$DISK_ID" ]]; then break; fi
  sleep 3
done
if [[ -n "$DISK_ID" ]]; then
  if az ecs ModifyDiskAttribute --DiskId "$DISK_ID" --DeleteWithInstance false >/dev/null 2>&1; then
    ok "系统盘 $DISK_ID 已设为不随实例释放（释放实例后磁盘会转为数据盘保留下来）"
  else
    warn "ModifyDiskAttribute 失败 —— 请到控制台 云盘 → 编辑属性 → 关闭「随实例释放」"
  fi
  set_env ALIYUN_SYSTEM_DISK_ID "$DISK_ID"
else
  warn "没查到系统盘 ID —— 请到控制台确认「随实例释放」已关闭"
fi

# ------------------------------------------------------------------ 11. 等就绪
step "11. 等待实例就绪"
# ALIYUN_WAIT_FOR_PUBLIC_IP=0 时，实例 Running 即视为就绪，不等待公网 IP。
# 场景：新实例故意不分配 NAT 公网 IP，公网入口由 01/04 申请 EIP 绑定。
# 默认 1 保持旧行为（必须同时拿到公网 IP 才算就绪）。
WAIT_FOR_PUBLIC_IP="${ALIYUN_WAIT_FOR_PUBLIC_IP:-1}"
PUBLIC_IP=""
STATUS=""
for i in $(seq 1 80); do
  INFO="$(az ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$INSTANCE_ID\"]")"
  read -r STATUS PUBLIC_IP <<< "$(printf '%s' "$INFO" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
inst=d.get('Instances',{}).get('Instance',[])
if inst:
    i=inst[0]
    # 公网 IP 在不同 API 版本里可能是 {'IpAddress': ['1.2.3.4']} 或 {'IpAddress': '1.2.3.4'}
    ip=i.get('PublicIpAddress') or {}
    if isinstance(ip, dict): ip=ip.get('IpAddress')
    if isinstance(ip, list): ip=ip[0] if ip else ''
    print(i.get('Status',''), ip or '')
")"
  printf '\r  状态 %-22s %s' "$STATUS" "${PUBLIC_IP:-（还没有公网IP）}"
  if [[ "$STATUS" == "Running" ]]; then
    if [[ "$WAIT_FOR_PUBLIC_IP" == "0" || -n "$PUBLIC_IP" ]]; then break; fi
  fi
  sleep 5
done
echo
if [[ "$STATUS" != "Running" ]]; then
  warn "实例状态是 $STATUS —— 去控制台看详情；脚本仍把 ID 写进了 secrets/aliyun.env"
elif [[ -n "$PUBLIC_IP" ]]; then
  ok "实例运行中，公网 IP：$PUBLIC_IP"
  set_env ALIYUN_PUBLIC_IP "$PUBLIC_IP"
else
  ok "实例运行中（尚未分配公网 IP，将由 01/04 申请 EIP）"
  set_env ALIYUN_PUBLIC_IP ""
fi

# ------------------------------------------------------------------ 12. 下一步
step "12. 下一步"
cat <<EOF
  1) 等驱动装完（首次约 3–8 分钟，可 SSH 上去看 nvidia-smi）：
       ssh root@$PUBLIC_IP

  2) 同步项目并跑环境准备：
       bash scripts/02_setup_remote.sh

  3) 拿回结果、释放实例：
       bash scripts/06_destroy_instance.sh

  凭据与 ID 已回填到 secrets/aliyun.env（该文件不会进仓库）。
EOF
