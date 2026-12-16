#!/usr/bin/env bash
# ============================================================
# 00 层子步骤 03：镜像、系统盘、网络资源、密钥对（只读）
# 合并旧 local/aliyun/00_preflight.sh 的第 4~7 节，并在上层新增 100GB PL1 默认值。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"

ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
[[ -f "$ENV_FILE" ]] && load_env_file "$ENV_FILE"

REGION="${REGION:-${ALIYUN_REGION:-cn-hangzhou}}"
export REGION

SELECTED_ENV="${SELECTED_ENV:-$ROOT/results/preflight-selected.env}"
if [[ -z "${INSTANCE_TYPE:-}" && -f "$SELECTED_ENV" ]]; then
  INSTANCE_TYPE="$(grep '^SELECTED_INSTANCE_TYPE=' "$SELECTED_ENV" | tail -1 | cut -d= -f2-)"
fi
INSTANCE_TYPE="${INSTANCE_TYPE:-${ALIYUN_INSTANCE_TYPE:-ecs.gn8ia.4xlarge}}"

pf_sec "4. 镜像"

GPU_PATTERN="${ALIYUN_GPU_IMAGE_PATTERN:-ubuntu_22_04*with_gpu_driver*}"
UBUNTU_PATTERN="${ALIYUN_UBUNTU_IMAGE_PATTERN:-ubuntu_22_04*x64*alibase*.vhd}"

if [[ -n "${ALIYUN_IMAGE_ID:-}" ]]; then
  pf_ok "已指定 ImageId：$ALIYUN_IMAGE_ID"
  RES="$(query_image "$REGION" "" "" "" "$ALIYUN_IMAGE_ID")"
  if [[ -n "$RES" ]]; then
    IFS='|' read -r _ NM SZ CT <<< "$RES"
    pf_ok "  $NM（${SZ:-?}GiB，发布 $CT）"
  fi
else
  RES="$(query_image "$REGION" "$GPU_PATTERN" "")"
  if [[ -n "$RES" ]]; then
    IFS='|' read -r IID NM SZ CT <<< "$RES"
    pf_ok "带驱动 + CUDA 的镜像：$NM"
    pf_line "ImageId=$IID，${SZ:-?}GiB，发布 $CT"
    DISK_GIB="${ALIYUN_SYSTEM_DISK_SIZE:-100}"
    if [[ -n "$SZ" && "$SZ" != "0" && "$DISK_GIB" -lt "$SZ" ]]; then
      pf_fail "系统盘 ${DISK_GIB}GiB < 镜像要求的 ${SZ}GiB，需要调大 ALIYUN_SYSTEM_DISK_SIZE"
    else
      pf_ok "系统盘 ${DISK_GIB}GiB ≥ 镜像 ${SZ:-?}GiB"
    fi
  else
    pf_warn "没找到带驱动的镜像（模式：$GPU_PATTERN）"
    pf_warn "创建脚本会回退普通 Ubuntu + UserData 装驱动"
    RES2="$(query_image "$REGION" "$UBUNTU_PATTERN" "with_gpu_driver")"
    if [[ -n "$RES2" ]]; then
      IFS='|' read -r _ NM2 SZ2 CT2 <<< "$RES2"
      pf_ok "备选普通镜像：$NM2（${SZ2:-?}GiB）"
    else
      pf_fail "普通 Ubuntu 22.04 镜像也没查到 —— 检查地域 / ImageOwnerAlias 权限"
    fi
  fi
fi

pf_sec "5. 网络资源（VPC / 交换机 / 安全组）"
if [[ -z "${ALIYUN_BIN:-}" ]]; then
  ALIYUN_BIN="$(resolve_cli 2>/dev/null || true)"; export ALIYUN_BIN
fi

if [[ -n "${ALIYUN_VPC_ID:-}" ]]; then
  R="$(ali_compat ecs DescribeVpcs --RegionId "$REGION" --VpcId "$ALIYUN_VPC_ID" 2>&1)" || R=""
  printf '%s' "$R" | grep -q '"VpcId"' && pf_ok "VPC 已存在：$ALIYUN_VPC_ID" || pf_warn "VPC $ALIYUN_VPC_ID 查不到"
else
  pf_warn "未指定 VPC —— 01_create_instance.sh 会自动创建"
fi

if [[ -n "${ALIYUN_VSWITCH_ID:-}" ]]; then
  R="$(ali_compat ecs DescribeVSwitches --RegionId "$REGION" --VSwitchId "$ALIYUN_VSWITCH_ID" 2>&1)" || R=""
  printf '%s' "$R" | grep -q '"VSwitchId"' && pf_ok "交换机已存在：$ALIYUN_VSWITCH_ID" || pf_warn "交换机 $ALIYUN_VSWITCH_ID 查不到"
else
  pf_warn "未指定交换机 —— 01_create_instance.sh 会自动创建"
fi

if [[ -n "${ALIYUN_SECURITY_GROUP_ID:-}" ]]; then
  R="$(ali_compat ecs DescribeSecurityGroups --RegionId "$REGION" --SecurityGroupIds "[\"$ALIYUN_SECURITY_GROUP_ID\"]" 2>&1)" || R=""
  printf '%s' "$R" | grep -q '"SecurityGroupId"' && pf_ok "安全组已存在：$ALIYUN_SECURITY_GROUP_ID" || pf_warn "安全组 $ALIYUN_SECURITY_GROUP_ID 查不到"
else
  pf_warn "未指定安全组 —— 01_create_instance.sh 会创建，并只放行本机出口 IP 的 22"
fi

pf_sec "6. SSH 密钥对"
if [[ -n "${ALIYUN_KEY_PAIR_NAME:-}" ]]; then
  R="$(ali_compat ecs DescribeKeyPairs --RegionId "$REGION" 2>&1)" || R=""
  printf '%s' "$R" | grep -q "$ALIYUN_KEY_PAIR_NAME" && pf_ok "密钥对已存在：$ALIYUN_KEY_PAIR_NAME" || pf_warn "密钥对 $ALIYUN_KEY_PAIR_NAME 在云上找不到"
elif [[ -n "${ALIYUN_PUBLIC_KEY:-}" ]]; then
  printf '%s' "$ALIYUN_PUBLIC_KEY" | grep -q '^ssh-' \
    && pf_ok "已填 ALIYUN_PUBLIC_KEY，创建时会 ImportKeyPair" \
    || pf_fail "ALIYUN_PUBLIC_KEY 格式不对，应为整行 ssh-ed25519 AAAA... user@host"
else
  pf_warn "未给密钥 —— 01_create_instance.sh 会生成 ~/.ssh/aliyun_qwen4"
fi

pf_sec "7. 系统盘规格"
DISK_CAT="${ALIYUN_SYSTEM_DISK_CATEGORY:-cloud_essd}"
DISK_PL="${ALIYUN_SYSTEM_DISK_PERFORMANCE_LEVEL:-PL1}"
DISK_SIZE="${ALIYUN_SYSTEM_DISK_SIZE:-100}"
pf_line "配置：$INSTANCE_TYPE / ${DISK_SIZE}GiB $DISK_CAT $DISK_PL（新默认 100GiB）"
if [[ -n "${ALIYUN_SYSTEM_DISK_SIZE:-}" && "$DISK_SIZE" != "100" ]]; then
  pf_line "注意：secrets/aliyun.env 把磁盘覆盖为 ${DISK_SIZE}GiB；01 层实现时会统一改成 100GiB"
fi

if [[ -n "${ALIYUN_BIN:-}" ]]; then
  PRICED="$(ali_compat ecs DescribePrice --RegionId "$REGION" --ResourceType instance \
              --InstanceType "$INSTANCE_TYPE" --Period 1 --PriceUnit Hour \
              --InstanceNetworkType vpc --IoOptimized optimized \
              --SystemDisk.Category "$DISK_CAT" --SystemDisk.Size "$DISK_SIZE" \
              --SystemDisk.PerformanceLevel "$DISK_PL" \
              --InternetChargeType "${ALIYUN_INTERNET_CHARGE_TYPE:-PayByTraffic}" \
              --InternetMaxBandwidthOut "${ALIYUN_INTERNET_MAX_BANDWIDTH_OUT:-30}" 2>&1)" || PRICED=""
  if printf '%s' "$PRICED" | grep -q '"PriceInfo"'; then
    pf_ok "DescribePrice 接受该磁盘规格"
    printf '%s' "$PRICED" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
    for x in d.get('PriceInfo',{}).get('Price',{}).get('DetailInfos',{}).get('DetailInfo',[]):
        if x.get('Resource')=='instanceType': print('     按量实例价：¥%s/小时' % x.get('TradePrice'))
        if x.get('Resource')=='disk': print('     系统盘价  ：¥%s/小时' % x.get('TradePrice'))
except Exception: pass
" 2>/dev/null || true
  else
    pf_warn "DescribePrice 没返回结果，检查磁盘规格 / 权限"
  fi
fi

if [[ -n "${FRAGMENT_DIR:-}" ]]; then
  pf_write_fragment "$FRAGMENT_DIR/00_03.json" "03_check_image_disk_network"
fi

pf_summary "镜像与依赖检查"
