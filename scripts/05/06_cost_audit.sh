#!/usr/bin/env bash
# ============================================================
# 05 层子步骤 06：计费资源盘点（只读）
#
# 只列「会持续花钱」的东西：ECS 实例、云盘、快照、EIP、NAT 网关。
# 免费但容易误删的资源（安全组、密钥对、VPC/交换机）不在这里处理，
# 它们归 06 层的 --cleanup。
#
# 默认只扫当前地域；--all-regions 时再扫常见地域，找上一轮漏网。
# 只读：全部是 Describe* 调用。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

ALL_REGIONS="${ALL_REGIONS:-0}"
AUDIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/qwen4-audit.XXXXXX")"
trap 'rm -rf "$AUDIT_DIR" 2>/dev/null || true' EXIT

pf_sec "6. 计费资源盘点（$INST_REGION）"

if [[ "$CLOUD_READY" != "1" ]]; then
  pf_fail "云侧不可用（aliyun CLI / 凭据 / profile）—— 无法盘点"
  inst_finish 05_06 "06_cost_audit" "计费资源盘点"
  exit 1
fi

REGIONS_LIST="$INST_REGION"
if [[ "$ALL_REGIONS" == "1" ]]; then
  for r in cn-hangzhou cn-shanghai cn-beijing cn-shenzhen cn-zhangjiakou cn-chengdu; do
    [[ "$r" == "$INST_REGION" ]] || REGIONS_LIST="$REGIONS_LIST $r"
  done
fi

LEFTOVER=0
for r in $REGIONS_LIST; do
  D="$AUDIT_DIR/$r"
  mkdir -p "$D"
  az ecs DescribeInstances  --RegionId "$r" --PageSize 100 > "$D/inst.json"  2>/dev/null || echo '{}' > "$D/inst.json"
  az ecs DescribeDisks      --RegionId "$r" --PageSize 100 > "$D/disk.json"  2>/dev/null || echo '{}' > "$D/disk.json"
  az ecs DescribeSnapshots  --RegionId "$r" --PageSize 100 > "$D/snap.json"  2>/dev/null || echo '{}' > "$D/snap.json"
  az vpc DescribeEipAddresses --RegionId "$r" --PageSize 50 > "$D/eip.json"  2>/dev/null || echo '{}' > "$D/eip.json"
  az vpc DescribeNatGateways  --RegionId "$r"               > "$D/nat.json"  2>/dev/null || echo '{}' > "$D/nat.json"

  printf '\n\033[1;36m-- %s --\033[0m\n' "$r"
  REPORT="$("$PY" - "$D" "$r" <<'PY' 2>/dev/null
import json, os, sys

d, region = sys.argv[1], sys.argv[2]
issues = 0
lines = []

def load(name):
    p = os.path.join(d, name)
    try:
        with open(p, encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return {}

def get(obj, *path):
    for k in path:
        if isinstance(obj, dict):
            obj = obj.get(k) or {}
        else:
            return []
    return obj if isinstance(obj, list) else []

inst = get(load("inst.json"), "Instances", "Instance")
run = [i for i in inst if i.get("Status") == "Running"]
lines.append("实例 %d 个（Running %d / 其它 %d）" % (len(inst), len(run), len(inst) - len(run)))
for i in inst:
    flag = "计费中" if i.get("Status") == "Running" else "停机（计算费停）"
    print_flag = "!" if i.get("Status") == "Running" else "-"
    lines.append("  %s %-22s %-18s %-9s %-10s spot=%s" % (
        print_flag, i.get("InstanceId"), i.get("InstanceType"), i.get("Status"),
        i.get("InstanceChargeType"), i.get("SpotStrategy") or "-"))

disks = get(load("disk.json"), "Disks", "Disk")
tot = sum(int(x.get("Size") or 0) for x in disks)
free = [x for x in disks if not x.get("InstanceId")]
lines.append("云盘 %d 块，合计 %d GiB（未挂载 %d 块）" % (len(disks), tot, len(free)))
for x in disks:
    mark = "!" if not x.get("InstanceId") else "-"
    lines.append("  %s %-26s %-6s %4sGiB %-10s 挂载=%s" % (
        mark, x.get("DiskId"), x.get("Type"), x.get("Size"),
        x.get("DiskChargeType"), x.get("InstanceId") or "未挂载"))
if free:
    issues += 1

snaps = get(load("snap.json"), "Snapshots", "Snapshot")
ssz = sum(int(s.get("SourceDiskSize") or 0) for s in snaps)
lines.append("快照 %d 个，源盘合计 %d GiB（按容量计费）" % (len(snaps), ssz))
for s in snaps:
    lines.append("  ! %-26s %4sGiB %s %s" % (
        s.get("SnapshotId"), s.get("SourceDiskSize") or 0,
        (s.get("CreationTime") or "")[:10], (s.get("SnapshotName") or "")[:24]))
if snaps:
    issues += 1

eips = get(load("eip.json"), "EipAddresses", "EipAddress")
idle = [e for e in eips if not e.get("InstanceId")]
lines.append("EIP %d 个（未绑定 %d 个，闲置也收保有费）" % (len(eips), len(idle)))
for e in eips:
    mark = "!" if not e.get("InstanceId") else "-"
    lines.append("  %s %-16s %-22s %-12s %sMbps 绑定=%s" % (
        mark, e.get("IpAddress"), e.get("AllocationId"), e.get("Status"),
        e.get("Bandwidth"), e.get("InstanceId") or "未绑定"))
if idle:
    issues += 1

nats = get(load("nat.json"), "NatGateways", "NatGateway")
lines.append("NAT 网关 %d 个" % len(nats))
for n in nats:
    lines.append("  ! %-26s %-10s %s" % (n.get("NatGatewayId"), n.get("Status"), n.get("Spec") or "-"))
if nats:
    issues += 1

print("\n".join(lines))
print("__ISSUES__%d" % issues)
PY
)"

  ISSUES="$(printf '%s' "$REPORT" | sed -n 's/^__ISSUES__//p' | tail -1)"
  printf '%s\n' "$REPORT" | grep -v '^__ISSUES__' | sed 's/^/  /'
  if [[ "${ISSUES:-0}" -gt 0 ]]; then
    pf_warn "$r 有 $ISSUES 类「在计费但不提供服务」的资源（标记 ! 的行）"
    LEFTOVER=$((LEFTOVER + ISSUES))
  fi
done

pf_sec "6b. 结论"
if [[ "$LEFTOVER" -gt 0 ]]; then
  pf_warn "存在计费遗留（未挂载云盘 / 快照 / 闲置 EIP / NAT）：按标记 ! 逐项处理"
  pf_line "整体清理：bash scripts/06_destroy_instance.sh --dry-run"
else
  pf_ok "没有发现「在计费但不服务」的资源"
fi
pf_line "提醒：账单以「费用中心 → 账单详情」为准，本步骤只能看资源是否存在"
pf_line "OSS 桶容量：bash scripts/local/aliyun/30_audit_billing.sh $INST_REGION"

inst_finish 05_06 "06_cost_audit" "计费资源盘点"
