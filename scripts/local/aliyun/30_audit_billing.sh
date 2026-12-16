#!/usr/bin/env bash
# ============================================================
# 阿里云在跑资源盘点（只看会花钱的），逐类列出来
#
# 用法：bash scripts/local/aliyun/30_audit_billing.sh [region]
#
# 说明：凭据只在本脚本里解析，不打印；没权限的接口标记「无权限」，不中断。
# ============================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=../../_lib/common.sh
source "$ROOT/scripts/_lib/common.sh"

REGION="${1:-${ALIYUN_REGION:-cn-hangzhou}}"
load_aliyun_credentials >/dev/null 2>&1 || { echo "读不到 AccessKey" >&2; exit 1; }
ALIYUN_BIN="$(resolve_cli)"
ensure_cli_profile >/dev/null 2>&1 || true

TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT

fetch() {  # fetch <name> <product> <action> [args...]
  local name="$1" p="$2" a="$3"; shift 3
  local out rc
  out="$(ali "$p" "$a" "$@" 2>&1)"; rc=$?
  if [[ $rc -ne 0 ]]; then
    if grep -qi "Forbidden\|NoPermission\|not authorized" <<<"$out"; then
      echo "__NOPERM__" > "$TMPD/$name.txt"
    else
      printf '__ERR__%s' "$(printf '%s' "$out" | head -2 | tr '\n' ' ' | cut -c1-110)" > "$TMPD/$name.txt"
    fi
    return 1
  fi
  printf '%s' "$out" > "$TMPD/$name.json"
}

fetch inst    ecs DescribeInstances --RegionId "$REGION" --PageSize 100 || true
fetch disks   ecs DescribeDisks     --RegionId "$REGION" --PageSize 100 || true
fetch snaps   ecs DescribeSnapshots --RegionId "$REGION" --PageSize 100 || true
fetch eips    vpc DescribeEipAddresses --RegionId "$REGION" --PageSize 50 || true
fetch nats    vpc DescribeNatGateways  --RegionId "$REGION" || true
fetch slbs    slb DescribeLoadBalancers --RegionId "$REGION" || true

.tools/venv-oss/Scripts/python.exe - "$TMPD" <<'PY'
import json, os, sys

tmp = sys.argv[1]

def load(name):
    p = os.path.join(tmp, name + ".json")
    if os.path.exists(p):
        try:
            return json.load(open(p, encoding="utf-8")), None
        except Exception as e:
            return None, str(e)
    t = os.path.join(tmp, name + ".txt")
    if os.path.exists(t):
        txt = open(t, encoding="utf-8").read().strip()
        if txt == "__NOPERM__":
            return None, "无权限"
        return None, txt.replace("__ERR__", "")[:110]
    return None, "未查询"

def head(t):
    print("\n\033[1;36m== %s ==\033[0m" % t)

def g(d, *path):
    for k in path:
        if isinstance(d, dict):
            d = d.get(k) or {}
        else:
            return []
    if isinstance(d, list):
        return d
    return []

# ---------------- ECS 实例
head("ECS 实例（含停机；停机不收计算费，但盘照收）")
d, err = load("inst")
if err:
    print("  ! " + err)
else:
    arr = g(d, "Instances", "Instance")
    if not arr:
        print("  （无）")
    for i in arr:
        spot = i.get("SpotStrategy") or "-"
        pub = (i.get("PublicIpAddress") or {}).get("IpAddress") or []
        eip = (i.get("EipAddress") or {}).get("IpAddress") or ""
        print("  %-24s %-24s %-22s %-8s %-9s spot=%-14s %s" % (
            i.get("InstanceId"), (i.get("InstanceName") or "")[:24],
            i.get("InstanceType"), i.get("Status"),
            i.get("InstanceChargeType"), spot, i.get("ZoneId")))
        print("     公网=%s  EIP=%s  创建=%s" % (pub[0] if pub else "-", eip or "-",
                                            (i.get("CreationTime") or "")[:16]))

# ---------------- 云盘
head("云盘（按量付费的盘单独计费，停机也收）")
d, err = load("disks")
if err:
    print("  ! " + err)
else:
    arr = g(d, "Disks", "Disk")
    tot = 0
    if not arr:
        print("  （无）")
    for k in arr:
        tot += k.get("Size", 0)
        print("  %-26s %-7s %5dGiB %-16s %-10s %-9s 挂载=%s" % (
            k.get("DiskId"), k.get("Type"), k.get("Size", 0), k.get("Category"),
            k.get("Status"), k.get("DiskChargeType"), k.get("InstanceId") or "-"))
    if arr:
        print("  合计 %d GiB" % tot)

# ---------------- 快照
head("快照（按容量计费，最容易忘记）")
d, err = load("snaps")
if err:
    print("  ! " + err)
else:
    arr = g(d, "Snapshots", "Snapshot")
    if not arr:
        print("  （无）")
    for s in arr:
        print("  %-26s %5dGiB %-10s %s  %s" % (
            s.get("SnapshotId"), s.get("SourceDiskSize", 0), s.get("Status", ""),
            (s.get("CreationTime") or "")[:10], (s.get("SnapshotName") or "")[:20]))

# ---------------- EIP
head("EIP 弹性公网 IP（空闲也收保有费）")
d, err = load("eips")
if err:
    print("  ! " + err)
else:
    arr = g(d, "EipAddresses", "EipAddress")
    if not arr:
        print("  （无）")
    for e in arr:
        print("  %-26s %-16s %-10s %-14s %sMbps 绑=%s" % (
            e.get("AllocationId"), e.get("IpAddress"), e.get("Status"),
            e.get("InternetChargeType"), e.get("Bandwidth"), e.get("InstanceId") or "-"))

# ---------------- NAT
head("NAT 网关（实例费 + 流量费）")
d, err = load("nats")
if err:
    print("  （%s，一般说明没有）" % err)
else:
    arr = g(d, "NatGateways", "NatGateway")
    print("  （无）" if not arr else "\n".join(
        "  %s %s %s %s" % (n.get("NatGatewayId"), n.get("Name", ""), n.get("Status"), n.get("Spec")) for n in arr))

# ---------------- SLB
head("负载均衡 SLB（实例费）")
d, err = load("slbs")
if err:
    print("  （%s，一般说明没有）" % err)
else:
    arr = g(d, "LoadBalancers", "LoadBalancer")
    print("  （无）" if not arr else "\n".join(
        "  %s %s %s" % (b.get("LoadBalancerId"), b.get("Address"), b.get("Status")) for b in arr))
PY

# ---------------------------------------------------------------- OSS
printf '\n\033[1;36m== OSS 桶（按存储量计费，闲置不免费）\033[0m\n'
.tools/venv-oss/Scripts/python.exe - <<'PY'
import os
try:
    import oss2
except Exception as e:
    print("  ! 本地没装 oss2：", e); raise SystemExit
ak, sk = os.environ.get("ALIYUN_ACCESS_KEY_ID"), os.environ.get("ALIYUN_ACCESS_KEY_SECRET")
auth = oss2.Auth(ak, sk)
svc = oss2.Service(auth, "https://oss-cn-hangzhou.aliyuncs.com")
total = 0.0
for b in oss2.BucketIterator(svc):
    try:
        bk = oss2.Bucket(auth, "https://oss-cn-hangzhou.aliyuncs.com", b.name)
        n = size = 0
        for o in oss2.ObjectIterator(bk):
            n += 1; size += o.size
        total += size / 2**30
        print("  %-40s %5d 对象 %8.2f GiB" % (b.name, n, size / 2**30))
    except Exception as e:
        print("  %-40s 读不了（可能是别的账号/无权限）：%s" % (b.name, str(e)[:60]))
print("  合计 %.2f GiB" % total)
PY

echo
echo "提示：真实账单以「费用中心 → 账单详情」为准，这里只能看资源存在与否。"