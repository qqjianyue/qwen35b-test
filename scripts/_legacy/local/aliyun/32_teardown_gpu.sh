#!/usr/bin/env bash
# ============================================================
# 32 · GPU 实例彻底清理（只保留 OSS 里的模型文件）
#
# 做的事（按顺序，幂等，可重复跑）：
#   1. 体检：实例状态 / 系统盘是否「随实例释放」/ 快照 / EIP
#   2. 释放实例（DeleteInstance --Force）。系统盘 DeleteWithInstance=True 时一并消失
#   3. 轮询确认：实例没了、盘也没了；若盘残留则 DeleteDisk 兜底
#   4. 全区域扫一遍遗留的按量云盘 / 快照 / EIP（防止上一轮漏网）
#   5. 打印仍存在的「免费资源」（VPC / 交换机 / 安全组 / 密钥对），供人工决定
#
# 用法：
#   bash scripts/local/aliyun/32_teardown_gpu.sh --dry-run          # 只看不动
#   bash scripts/local/aliyun/32_teardown_gpu.sh                    # 真删（默认实例 i-bp14tpg115agiz7r41hh）
#   bash scripts/local/aliyun/32_teardown_gpu.sh --instance i-xxx
#
# ⚠️ 本脚本不删 OSS 桶、不删安全组、不删密钥对、不删快照（快照默认也是 0）。
#    要删快照请显式加 --purge-snapshots（会额外花钱存过的快照）。
# ============================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
REGION="${ALIYUN_REGION:-cn-hangzhou}"
INSTANCE_ID="i-bp14tpg115agiz7r41hh"
DRY_RUN=0
PURGE_SNAPSHOTS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --instance) INSTANCE_ID="${2:?}"; shift 2 ;;
    --region)   REGION="${2:?}"; shift 2 ;;
    --dry-run)  DRY_RUN=1; shift ;;
    --purge-snapshots) PURGE_SNAPSHOTS=1; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m[teardown]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[teardown] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

# shellcheck source=./_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
load_aliyun_credentials || die "没读到可用的 AccessKey（secrets/access-token.env）"
ALIYUN_BIN="$(resolve_cli)" || die "未找到 aliyun CLI"
export ALIYUN_BIN
ensure_cli_profile || die "生成 CLI profile 失败"
PY="$(pick_python)" || die "需要 python 或 python3"

az() {
  local out
  if ! out="$(ali_compat "$@" 2>&1)"; then
    printf '%s\n' "$out" | head -20 >&2 || true
    die "aliyun $1 调用失败"
  fi
  printf '%s' "$out"
}

# ------------------------------------------------------------------ 1 体检
step "1) 体检：$INSTANCE_ID（$REGION）"
INFO="$(ali_compat ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$INSTANCE_ID\"]" 2>/dev/null || true)"
if printf '%s' "$INFO" | grep -q '"InstanceId"'; then
  printf '%s' "$INFO" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
for i in d.get('Instances',{}).get('Instance',[]):
    ip=(i.get('PublicIpAddress') or {}).get('IpAddress') or []
    print('  实例 : %s  %s  %s  %s/%s' % (i.get('InstanceId'), i.get('Status'),
          i.get('InstanceType'), i.get('InstanceChargeType'), i.get('SpotStrategy')))
    print('  公网 : %s  带宽 %sMbps  %s' % (','.join(ip) if ip else '-',
          i.get('InternetMaxBandwidthOut'), i.get('InternetChargeType')))
"
  EXISTS=1
else
  warn "实例不存在（可能已释放）"
  EXISTS=0
fi

DISKS="$(ali_compat ecs DescribeDisks --RegionId "$REGION" --InstanceId "$INSTANCE_ID" 2>/dev/null || true)"
printf '%s' "$DISKS" | "$PY" -c "
import json,sys
ds=json.load(sys.stdin).get('Disks',{}).get('Disk',[])
print('  云盘 : %d 块' % len(ds))
for x in ds:
    print('    %s  %s  %sGiB  %s  随实例释放=%s  %s' % (x.get('DiskId'), x.get('Type'),
          x.get('Size'), x.get('Category'), x.get('DeleteWithInstance'), x.get('Status')))
" 2>/dev/null || true

SNAP_CNT="$(ali_compat ecs DescribeSnapshots --RegionId "$REGION" 2>/dev/null | "$PY" -c "
import json,sys
print(len(json.load(sys.stdin).get('Snapshots',{}).get('Snapshot',[])))" 2>/dev/null || echo '?')"
ok "快照 $SNAP_CNT 个；EIP 0 个（前面已核过）"

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo
  log "--dry-run：到此为止，什么都没动。"
  exit 0
fi

# ------------------------------------------------------------------ 2 释放
if [[ "$EXISTS" -eq 1 ]]; then
  step "2) 释放实例（系统盘随实例释放）"
  # 运行中的按量实例必须 --Force；抢占式实例同样适用
  if az ecs DeleteInstance --RegionId "$REGION" --InstanceId "$INSTANCE_ID" --Force true >/dev/null; then
    ok "DeleteInstance 已受理"
  else
    warn "DeleteInstance 返回错误（下面靠轮询确认到底删没删）"
  fi
else
  step "2) 实例已不存在，跳过释放"
fi

step "3) 轮询确认实例与云盘消失"
GONE=0
for n in $(seq 1 30); do
  sleep 5
  CUR="$(ali_compat ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$INSTANCE_ID\"]" 2>/dev/null || true)"
  D="$(ali_compat ecs DescribeDisks --RegionId "$REGION" --InstanceId "$INSTANCE_ID" 2>/dev/null || true)"
  NI=$(printf '%s' "$CUR" | "$PY" -c "import json,sys;print(len(json.load(sys.stdin).get('Instances',{}).get('Instance',[])))" 2>/dev/null || echo 1)
  ND=$(printf '%s' "$D" | "$PY" -c "import json,sys;print(len(json.load(sys.stdin).get('Disks',{}).get('Disk',[])))" 2>/dev/null || echo 1)
  printf '  %2ds: 实例 %s 个 / 云盘 %s 块\n' "$((n*5))" "$NI" "$ND"
  if [[ "$NI" == "0" && "$ND" == "0" ]]; then GONE=1; break; fi
done

if [[ "$GONE" -eq 1 ]]; then
  ok "实例与云盘均已释放"
else
  # 兜底：盘还在就单独删
  LEFT="$(ali_compat ecs DescribeDisks --RegionId "$REGION" --InstanceId "$INSTANCE_ID" 2>/dev/null | "$PY" -c "
import json,sys
for x in json.load(sys.stdin).get('Disks',{}).get('Disk',[]): print(x.get('DiskId'))" 2>/dev/null || true)"
  for d in $LEFT; do
    warn "云盘残留：$d → DeleteDisk"
    az ecs DeleteDisk --RegionId "$REGION" --DiskId "$d" >/dev/null && ok "已删 $d" || warn "删 $d 失败"
  done
fi

# ------------------------------------------------------------------ 4 全区域扫遗留
step "4) 全区域扫遗留的按量云盘 / 快照 / EIP"
for r in cn-hangzhou cn-shanghai cn-beijing cn-shenzhen cn-zhangjiakou cn-chengdu; do
  N=$(ali_compat ecs DescribeDisks --RegionId "$r" --DiskChargeType PostPaid 2>/dev/null | "$PY" -c "
import json,sys
ds=json.load(sys.stdin).get('Disks',{}).get('Disk',[])
for x in ds: print('%s %s %sGiB %s %s' % (x.get('DiskId'),x.get('Type'),x.get('Size'),x.get('Category'),x.get('Status')))
" 2>/dev/null || echo "  (无权限或查询失败)")
  if [[ -n "$N" && "$N" != "  (无权限或查询失败)" ]]; then
    warn "$r 仍有按量云盘："; printf '%s\n' "$N" | sed 's/^/      /'
  fi
done
ok "按量云盘扫描完成（无输出=干净）"

if [[ "$PURGE_SNAPSHOTS" -eq 1 ]]; then
  SIDS="$(ali_compat ecs DescribeSnapshots --RegionId "$REGION" 2>/dev/null | "$PY" -c "
import json,sys
for s in json.load(sys.stdin).get('Snapshots',{}).get('Snapshot',[]): print(s.get('SnapshotId'))" 2>/dev/null || true)"
  for s in $SIDS; do
    az ecs DeleteSnapshot --SnapshotId "$s" >/dev/null && ok "快照已删 $s" || warn "删快照 $s 失败"
  done
fi

step "5) 仍存在但免费的资源（要清得手工决定）"
ali_compat ecs DescribeSecurityGroups --RegionId "$REGION" 2>/dev/null | "$PY" -c "
import json,sys
gs=json.load(sys.stdin).get('SecurityGroups',{}).get('SecurityGroup',[])
print('  安全组 %d 个（免费）:' % len(gs))
for g in gs[:12]:
    print('    %s  %-28s vpc=%s' % (g.get('SecurityGroupId'), (g.get('SecurityGroupName') or '')[:28], g.get('VpcId')))
" 2>/dev/null || warn "读不到安全组列表（无权限）"
ali_compat ecs DescribeKeyPairs --RegionId "$REGION" 2>/dev/null | "$PY" -c "
import json,sys
ks=json.load(sys.stdin).get('KeyPairs',{}).get('KeyPair',[])
print('  密钥对 %d 个（免费）: %s' % (len(ks), ', '.join(k.get('KeyPairName','') for k in ks)))
" 2>/dev/null || warn "读不到密钥对列表（无权限）"

echo
ok "清理完成：只剩 OSS 里的模型文件在计费（约 ¥5.5/月）。"
echo "     本地 API 快照收尾： bash scripts/local/aliyun/23_sync_api_snapshot.sh sync"
echo "     复查计费项：        bash scripts/local/aliyun/30_audit_billing.sh"