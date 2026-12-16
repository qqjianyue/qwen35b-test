#!/usr/bin/env bash
# ============================================================
# 阿里云 ECS 预检（只读，不创建任何资源）
#
# 在花钱之前把会踩的坑先查清楚：
#   1. aliyun CLI 装没装、凭据能不能用
#   2. 目标可用区有没有 ecs.gn8ia.4xlarge 库存
#   3. 抢占式历史价格 / 建议出价
#   4. Ubuntu 22.04 公共镜像能不能找到
#   5. VPC / 交换机 / 安全组 / 密钥对 是否已存在（不存在会由创建脚本自动建）
#   6. 磁盘规格是否被这个实例规格支持
#
# 用法：
#   bash scripts/local/aliyun/00_preflight.sh
#   bash scripts/local/aliyun/00_preflight.sh --region cn-beijing --zone cn-beijing-l
# ============================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ENV_FILE="$ROOT/secrets/aliyun.env"

REGION="${ALIYUN_REGION:-}"
ZONE="${ALIYUN_ZONE:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --region) REGION="$2"; shift 2 ;;
    --zone)   ZONE="$2";   shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

# shellcheck source=./_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

if [[ -f "$ENV_FILE" ]]; then
  load_env_file "$ENV_FILE"
  echo "已加载 $ENV_FILE"
else
  echo "⚠️  未找到 $ENV_FILE —— 将只使用环境变量里的凭据"
  REGION="${REGION:-${ALIYUN_REGION:-cn-hangzhou}}"
  ZONE="${ZONE:-${ALIYUN_ZONE:-}}"
fi
REGION="${REGION:-${ALIYUN_REGION:-cn-hangzhou}}"
ZONE="${ZONE:-${ALIYUN_ZONE:-}}"
INSTANCE_TYPE="${ALIYUN_INSTANCE_TYPE:-ecs.gn8ia.4xlarge}"

OK=0; WARN=0; FAIL=0
mark_ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; OK=$((OK+1)); }
mark_warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; WARN=$((WARN+1)); }
mark_fail() { printf '  \033[1;31m✘\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
sec()       { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

# ------------------------------------------------------------------ 工具
PY="$(pick_python)" || { echo "✘ 需要 python3 或 python（用于解析 JSON）"; exit 2; }
# aliyun 调用：失败时把错误打出来但不中断
aliyun_try() {
  local out
  out="$(ali_compat "$@" 2>&1)" && { printf '%s' "$out"; return 0; }
  printf '%s' "$out"
  return 1
}

# ------------------------------------------------------------------ 0. 环境
sec "0. 本地环境"
ALIYUN_BIN="$(resolve_cli)" \
  && mark_ok "aliyun CLI：$ALIYUN_BIN" \
  || { mark_fail "未找到 aliyun CLI";
       echo "     下载：https://aliyuncli.alicdn.com/aliyun-cli-windows-amd64.zip";
       echo "     解压到 $ROOT/.tools/aliyun/ 即可（脚本会自动发现，不用装到系统里）";
       exit 2; }

if load_aliyun_credentials; then
  ensure_cli_profile \
    && mark_ok "凭据已就绪（profile：$CLI_CONFIG_PATH）" \
    || { mark_fail "生成 CLI profile 失败"; exit 2; }
else
  mark_warn "没读到可用的 ALIYUN_ACCESS_KEY_ID / SECRET —— 依赖 ~/.aliyun/config.json"
fi

# ------------------------------------------------------------------ 1. 连通性
sec "1. 账号连通性与地域"
# 注意：DescribeRegions 的 CLI 元数据里没有 --RegionId（ali_compat 会自动去掉重试）
REGIONS_JSON="$(aliyun_try ecs DescribeRegions)"
if printf '%s' "$REGIONS_JSON" | grep -q '"Regions"'; then
  mark_ok "账号凭据有效，可访问 ECS API"
else
  mark_fail "DescribeRegions 失败，AccessKey 或地域有问题："
  printf '%s\n' "$REGIONS_JSON" | head -5 | sed 's/^/     /'
  exit 3
fi

# ------------------------------------------------------------------ 2. 可用区与库存
sec "2. 可用区与 L20 库存"
ZONES_JSON="$(aliyun_try ecs DescribeZones --RegionId "$REGION")"
printf '%s' "$ZONES_JSON" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception as e:
    print('     解析失败:',e); raise SystemExit
zs=d.get('Zones',{}).get('Zone',[])
print('  地域可用区：')
for z in zs:
    print('     %-24s %s' % (z.get('ZoneId'), z.get('ZoneLocalName','')))
" || true

# DescribeAvailableResource 在当前 CLI 版本只认 --DestinationResource zone
# 返回 AvailableZones.AvailableZone[].StatusCategory = WithStock / NoStock
STOCK_JSON="$(aliyun_try ecs DescribeAvailableResource --RegionId "$REGION" \
              --DestinationResource zone --InstanceType "$INSTANCE_TYPE")"
STOCK_ZONES=""
if printf '%s' "$STOCK_JSON" | grep -q '"AvailableZones"'; then
  STOCK_ZONES="$(printf '%s' "$STOCK_JSON" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    zs=d.get('AvailableZones',{}).get('AvailableZone',[])
    print(','.join(z.get('ZoneId','') for z in zs if z.get('StatusCategory')=='WithStock'))
except Exception:
    print('')
")"
  if [[ -n "$STOCK_ZONES" ]]; then
    mark_ok "有 L20 库存的可用区：$STOCK_ZONES"
  else
    mark_warn "$INSTANCE_TYPE 在 $REGION 当前没有库存（返回了可用区但 StatusCategory 不是 WithStock）"
  fi
else
  mark_warn "DescribeAvailableResource 没返回结果："
  printf '%s\n' "$STOCK_JSON" | head -4 | sed 's/^/     /'
fi

if [[ -n "$ZONE" ]]; then
  if [[ -n "$STOCK_ZONES" && ",$STOCK_ZONES," != *",$ZONE,"* ]]; then
    mark_fail "指定的可用区 $ZONE 当前没有 $INSTANCE_TYPE 库存"
    mark_fail "有货的是：$STOCK_ZONES —— 改 secrets/aliyun.env 的 ALIYUN_ZONE，或留空让脚本自动选"
  else
    mark_ok "可用区：$ZONE"
  fi
else
  mark_warn "未指定可用区 —— 创建脚本会自动从有货的可用区里挑一个"
fi

# ------------------------------------------------------------------ 3. 抢占式价格
sec "3. 抢占式价格"
# 注意：DescribeSpotPriceHistory 必须带 --NetworkType，
# 且返回结构是 SpotPrices.SpotPriceType[]（不是老文档里的 SpotPriceHistory[]）
PRICE="$(aliyun_try ecs DescribeSpotPriceHistory --RegionId "$REGION" --InstanceType "$INSTANCE_TYPE" \
         --NetworkType vpc)"
printf '%s' "$PRICE" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    h=d.get('SpotPrices',{}).get('SpotPriceType',[])
    if not h:
        print('     （没有历史价格数据）'); raise SystemExit
    x=h[-1]
    print('     最新：%s' % x.get('Timestamp'))
    print('     抢占价 ¥%s   按量原价 ¥%s   可用区 %s' % (x.get('SpotPrice'), x.get('OriginPrice'), x.get('ZoneId')))
    print('     采样 %d 条，最近 5 条：' % len(h))
    for y in h[-5:]:
        print('       %s  ¥%s  %s' % (y.get('Timestamp'), y.get('SpotPrice'), y.get('ZoneId')))
except Exception as e:
    print('     解析失败:',e)
" || true

# DescribeSpotAdvice 不是所有 CLI 版本都有，失败就跳过，不影响主流程
ADVICE="$(aliyun_try ecs DescribeSpotAdvice --RegionId "$REGION" --InstanceType "$INSTANCE_TYPE" 2>/dev/null || true)"
if printf '%s' "$ADVICE" | grep -q '"SpotAdvice"'; then
  printf '%s' "$ADVICE" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    a=d.get('SpotAdvice',{}).get('SpotAdvice',[])
    for x in a[:1]:
        print('     最新建议价：¥%s   平均释放率：%s' % (x.get('LatestPrice'), x.get('ReleaseRate')))
except Exception:
    pass
" || true
else
  echo "     （当前 CLI 版本没有 DescribeSpotAdvice 接口，跳过建议价）"
fi

# ------------------------------------------------------------------ 4. 镜像
sec "4. 镜像"
GPU_PATTERN="${ALIYUN_GPU_IMAGE_PATTERN:-ubuntu_22_04*with_gpu_driver*}"
UBUNTU_PATTERN="${ALIYUN_UBUNTU_IMAGE_PATTERN:-ubuntu_22_04*x64*alibase*.vhd}"
if [[ -n "${ALIYUN_IMAGE_ID:-}" ]]; then
  mark_ok "已指定 ImageId：$ALIYUN_IMAGE_ID"
  RES="$(query_image "$REGION" "" "" "" "$ALIYUN_IMAGE_ID")"
  if [[ -n "$RES" ]]; then
    IFS='|' read -r _ NM SZ CT <<< "$RES"
    mark_ok "  $NM（${SZ:-?}GiB，发布 $CT）"
  fi
else
  RES="$(query_image "$REGION" "$GPU_PATTERN" "")"
  if [[ -n "$RES" ]]; then
    IFS='|' read -r IID NM SZ CT <<< "$RES"
    mark_ok "带驱动 + CUDA 的镜像：$NM"
    mark_ok "  ImageId=$IID　${SZ:-?}GiB　发布 $CT"
    DISK_GIB="${ALIYUN_SYSTEM_DISK_SIZE:-200}"
    if [[ -n "$SZ" && "$SZ" != "0" && "$DISK_GIB" -lt "$SZ" ]]; then
      mark_fail "系统盘 ${DISK_GIB}GiB < 镜像要求的 ${SZ}GiB，必须调大 ALIYUN_SYSTEM_DISK_SIZE"
    else
      mark_ok "系统盘 ${DISK_GIB}GiB ≥ 镜像 ${SZ:-?}GiB"
    fi
  else
    mark_warn "没找到带驱动的镜像（模式：$GPU_PATTERN）"
    mark_warn "→ 创建脚本会自动退回普通 Ubuntu 镜像 + UserData 装驱动（也能跑）"
    RES2="$(query_image "$REGION" "$UBUNTU_PATTERN" "with_gpu_driver")"
    if [[ -n "$RES2" ]]; then
      IFS='|' read -r _ NM2 SZ2 CT2 <<< "$RES2"
      mark_ok "备选普通镜像：$NM2（${SZ2:-?}GiB）"
    else
      mark_fail "连普通 Ubuntu 22.04 镜像也没查到 —— 检查地域/ImageOwnerAlias 权限"
    fi
  fi
fi

# ------------------------------------------------------------------ 5. 网络资源
sec "5. 网络资源（VPC / 交换机 / 安全组）"
if [[ -n "${ALIYUN_VPC_ID:-}" ]]; then
  R="$(aliyun_try ecs DescribeVpcs --RegionId "$REGION" --VpcId "$ALIYUN_VPC_ID")"
  printf '%s' "$R" | grep -q '"VpcId"' && mark_ok "VPC 已存在：$ALIYUN_VPC_ID" || mark_warn "VPC $ALIYUN_VPC_ID 查不到"
else
  mark_warn "未指定 VPC —— 创建脚本会自动建一个（10.90.0.0/16）"
fi
if [[ -n "${ALIYUN_VSWITCH_ID:-}" ]]; then
  R="$(aliyun_try ecs DescribeVSwitches --RegionId "$REGION" --VSwitchId "$ALIYUN_VSWITCH_ID")"
  printf '%s' "$R" | grep -q '"VSwitchId"' && mark_ok "交换机已存在：$ALIYUN_VSWITCH_ID" || mark_warn "交换机 $ALIYUN_VSWITCH_ID 查不到"
else
  mark_warn "未指定交换机 —— 创建脚本会自动建（与 VPC 同可用区）"
fi
if [[ -n "${ALIYUN_SECURITY_GROUP_ID:-}" ]]; then
  R="$(aliyun_try ecs DescribeSecurityGroups --RegionId "$REGION" --SecurityGroupIds "[\"$ALIYUN_SECURITY_GROUP_ID\"]")"
  printf '%s' "$R" | grep -q '"SecurityGroupId"' && mark_ok "安全组已存在：$ALIYUN_SECURITY_GROUP_ID" || mark_warn "安全组 $ALIYUN_SECURITY_GROUP_ID 查不到"
else
  mark_warn "未指定安全组 —— 创建脚本会自动建，并只放行 SSH（限你的 IP）+ 8000"
fi

# ------------------------------------------------------------------ 6. 密钥对
sec "6. SSH 密钥对"
if [[ -n "${ALIYUN_KEY_PAIR_NAME:-}" ]]; then
  R="$(aliyun_try ecs DescribeKeyPairs --RegionId "$REGION")"
  printf '%s' "$R" | grep -q "$ALIYUN_KEY_PAIR_NAME" && mark_ok "密钥对已存在：$ALIYUN_KEY_PAIR_NAME" || mark_warn "密钥对 $ALIYUN_KEY_PAIR_NAME 在云上找不到"
elif [[ -n "${ALIYUN_PUBLIC_KEY:-}" ]]; then
  if printf '%s' "$ALIYUN_PUBLIC_KEY" | grep -q '^ssh-'; then
    mark_ok "已填 ALIYUN_PUBLIC_KEY（ssh- 开头）—— 创建时会 ImportKeyPair"
  else
    mark_fail "ALIYUN_PUBLIC_KEY 格式不对，应该是一整行 ssh-ed25519 AAAA... user@host"
  fi
else
  mark_warn "没给密钥 —— 创建脚本会自动用 ssh-keygen 生成 ~/.ssh/aliyun_qwen4（私钥只留在本机），不用你操作"
  mark_warn "想指定自己的密钥：填 ALIYUN_KEY_PAIR_NAME（云上已有）或 ALIYUN_PUBLIC_KEY（整行公钥）"
fi

# ------------------------------------------------------------------ 7. 磁盘规格
sec "7. 磁盘规格"
# 注意：DescribeAvailableResource 不支持 --DestinationResource disk，
# 磁盘规格能不能买改用 DescribePrice 验证（它会直接返回该盘型的单价）
DISK_CAT="${ALIYUN_SYSTEM_DISK_CATEGORY:-cloud_essd}"
DISK_PL="${ALIYUN_SYSTEM_DISK_PERFORMANCE_LEVEL:-PL1}"
DISK_SIZE="${ALIYUN_SYSTEM_DISK_SIZE:-200}"
PRICED="$(aliyun_try ecs DescribePrice --RegionId "$REGION" --ResourceType instance \
            --InstanceType "$INSTANCE_TYPE" --Period 1 --PriceUnit Hour \
            --InstanceNetworkType vpc --IoOptimized optimized \
            --SystemDisk.Category "$DISK_CAT" --SystemDisk.Size "$DISK_SIZE" \
            --SystemDisk.PerformanceLevel "$DISK_PL" \
            --InternetChargeType "${ALIYUN_INTERNET_CHARGE_TYPE:-PayByTraffic}" \
            --InternetMaxBandwidthOut "${ALIYUN_INTERNET_MAX_BANDWIDTH_OUT:-30}" 2>/dev/null || true)"
if printf '%s' "$PRICED" | grep -q '"PriceInfo"'; then
  mark_ok "磁盘规格可用：${DISK_SIZE}GiB ${DISK_CAT} ${DISK_PL}"
  printf '%s' "$PRICED" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    di=d.get('PriceInfo',{}).get('Price',{}).get('DetailInfos',{}).get('DetailInfo',[])
    for x in di:
        if x.get('Resource')=='instanceType':
            print('     按量实例价：¥%s/小时' % x.get('TradePrice'))
        if x.get('Resource')=='disk':
            print('     系统盘价  ：¥%s/小时' % x.get('TradePrice'))
except Exception:
    pass
" || true
else
  mark_warn "DescribePrice 没返回结果 —— 检查磁盘规格（${DISK_SIZE}GiB ${DISK_CAT} ${DISK_PL}）"
fi
echo "     系统盘：${DISK_SIZE} GiB × ${DISK_CAT}（${DISK_PL}）—— 单盘方案，不挂数据盘"

# ------------------------------------------------------------------ 汇总
sec "汇总"
echo "  ✔ 通过 $OK　! 提醒 $WARN　✘ 失败 $FAIL"
echo
if [[ "$FAIL" -gt 0 ]]; then
  echo "  有失败项，先按上面的提示处理完再跑 01_create_instance.sh。"
else
  echo "  可以跑了：bash scripts/local/aliyun/01_create_instance.sh --dry-run"
fi
echo
echo "  提醒：本项目用单盘方案 —— 系统盘取消「随实例释放」，模型/venv 都在系统盘上。"
echo "        抢占式实例用 SpotInterruptionBehavior=Stop（节省停机），被回收后直接 StartInstance 就能接着跑。"
exit 0
