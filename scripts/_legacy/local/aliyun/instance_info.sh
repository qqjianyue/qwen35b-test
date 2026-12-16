#!/usr/bin/env bash
# ============================================================
# 阿里云实例信息查询（本地跑，需要 aliyun CLI）
# 用途：查看实例状态、抢占式价格历史、数据盘挂载情况
# 前置：
#   pip install aliyun-python-sdk-core  # 或直接用 aliyun CLI 二进制
#   export ALIBABA_CLOUD_ACCESS_KEY_ID / SECRET
# 或：把凭据写进 secrets/aliyun.env，本脚本会自动加载
# ============================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ENV_FILE="$ROOT/secrets/aliyun.env"

# shellcheck source=./_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

if [[ -f "$ENV_FILE" ]]; then
  load_env_file "$ENV_FILE"
  echo "已加载 $ENV_FILE"
else
  echo "⚠️  未找到 $ENV_FILE，将使用环境变量中的凭据"
fi

PY="$(pick_python)" || { echo "✘ 需要 python3 或 python（用于解析 JSON）"; exit 2; }

ALIYUN_BIN="$(resolve_cli)" || {
  echo "✘ 未找到 aliyun CLI"
  echo "  下载：https://aliyuncli.alicdn.com/aliyun-cli-windows-amd64.zip"
  echo "  解压到 $ROOT/.tools/aliyun/ 即可（脚本会自动发现）"
  exit 1
}

load_aliyun_credentials \
  || echo "⚠️  没读到可用的 AccessKey，将依赖 ~/.aliyun/config.json 或环境变量"
ensure_cli_profile || echo "⚠️  生成 CLI profile 失败"

REGION="${ALIYUN_REGION:-cn-hangzhou}"
INSTANCE="${ALIYUN_INSTANCE_ID:-}"

echo "地域: $REGION   实例: ${INSTANCE:-（未在 secrets/aliyun.env 里指定 ALIYUN_INSTANCE_ID）}"
echo

if [[ -n "$INSTANCE" ]]; then
  echo "== 实例详情 =="
  ali_compat ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$INSTANCE\"]" \
    | $PY -c "
import json,sys
d=json.load(sys.stdin)
for i in d.get('Instances',{}).get('Instance',[]):
    ip=i.get('PublicIpAddress') or {}
    if isinstance(ip, dict): ip=ip.get('IpAddress')
    if isinstance(ip, list): ip=ip[0] if ip else ''
    priv=(i.get('VpcAttributes') or {}).get('PrivateIpAddress') or {}
    if isinstance(priv, dict): priv=priv.get('IpAddress')
    if isinstance(priv, list): priv=priv[0] if priv else ''
    print(' 实例ID   :', i.get('InstanceId'))
    print(' 规格     :', i.get('InstanceType'))
    print(' 状态     :', i.get('Status'))
    print(' 计费     :', i.get('InstanceChargeType'), '| 抢占:', i.get('SpotInstanceStatus'))
    print(' 可用区   :', i.get('ZoneId'))
    print(' 主机名   :', i.get('HostName'))
    print(' 公网IP   :', ip or '')
    print(' 私网IP   :', priv or '')
    print(' 创建时间 :', i.get('CreationTime'))
    print(' 自动释放 :', i.get('AutoReleaseTime'))
"
  echo
  echo "== 磁盘 =="
  ali_compat ecs DescribeDisks --RegionId "$REGION" --InstanceId "$INSTANCE" \
    | $PY -c "
import json,sys
d=json.load(sys.stdin)
for x in d.get('Disks',{}).get('Disk',[]):
    print(f\"  {x.get('DiskId')}  {x.get('DiskName'):<24} {x.get('Size')}GiB  {x.get('Category')}  删除模式={x.get('DeleteWithInstance')}\")
"
  echo
  echo "== 抢占式价格历史 =="
  # 注意：DescribeSpotPriceHistory 必须带 --NetworkType，且返回结构是 SpotPrices.SpotPriceType[]
  ali_compat ecs DescribeSpotPriceHistory --RegionId "$REGION" \
    --InstanceType "${ALIYUN_INSTANCE_TYPE:-ecs.gn8is.4xlarge}" \
    --NetworkType vpc --ZoneId "${ALIYUN_ZONE:-}" 2>/dev/null \
    | $PY -c "
import json,sys
try:
    d=json.load(sys.stdin)
    rows=d.get('SpotPrices',{}).get('SpotPriceType',[])
    if not rows: print('  （暂无数据）')
    for h in rows[-5:]:
        print(f\"  {h.get('Timestamp')}  ¥{h.get('SpotPrice')}  {h.get('ZoneId')}\")
except Exception:
    print('  （暂无数据，可能实例不是抢占式或无权限）')
"
else
  echo "== 该地域所有实例 =="
  ali_compat ecs DescribeInstances --RegionId "$REGION" --PageSize 20 \
    | $PY -c "
import json,sys
d=json.load(sys.stdin)
for i in d.get('Instances',{}).get('Instance',[]):
    print(f\"  {i.get('InstanceId')}  {i.get('InstanceType'):<24} {i.get('Status'):<12} 抢占={i.get('SpotInstanceStatus')}  {(i.get('PublicIpAddress') or {}).get('IpAddress','')}\")
"
fi

echo
echo "提示：费用请在控制台「费用中心 → 账单明细」查看。"
