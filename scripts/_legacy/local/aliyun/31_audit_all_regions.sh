#!/usr/bin/env bash
# 全 region 扫一遍 ECS 实例 / 云盘 / 快照 / EIP（防止别的区域躺着收费资源）
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=_common.sh
source "$HERE/_common.sh"
load_aliyun_credentials >/dev/null 2>&1 || { echo "读不到 AccessKey" >&2; exit 1; }
ALIYUN_BIN="$(resolve_cli)"; ensure_cli_profile >/dev/null 2>&1 || true

REGIONS="$(ali ecs DescribeRegions 2>/dev/null | grep -o '"RegionId": *"[a-z0-9-]*"' | sed 's/.*"\([a-z0-9-]*\)"$/\1/' | sort -u)"
[[ -n "$REGIONS" ]] || { echo "拿不到 region 列表"; exit 1; }
echo "扫描 $(wc -l <<<"$REGIONS") 个 region…"

for r in $REGIONS; do
  I="$(ali ecs DescribeInstances --RegionId "$r" --PageSize 100 2>/dev/null | grep -o '"InstanceId": *"i-[a-z0-9]*"' | sed 's/.*"\(i-[a-z0-9]*\)"$/\1/' | sort -u)"
  D="$(ali ecs DescribeDisks --RegionId "$r" --PageSize 100 2>/dev/null | grep -o '"DiskId": *"d-[a-z0-9]*"' | sed 's/.*"\(d-[a-z0-9]*\)"$/\1/' | sort -u)"
  S="$(ali ecs DescribeSnapshots --RegionId "$r" --PageSize 100 2>/dev/null | grep -o '"SnapshotId": *"s-[a-z0-9]*"' | sed 's/.*"\(s-[a-z0-9]*\)"$/\1/' | sort -u)"
  E="$(ali vpc DescribeEipAddresses --RegionId "$r" 2>/dev/null | grep -o '"AllocationId": *"eip-[a-z0-9]*"' | sed 's/.*"\(eip-[a-z0-9]*\)"$/\1/' | sort -u)"
  if [[ -n "$I$D$S$E" ]]; then
    printf '\n\033[1;36m%s\033[0m\n' "$r"
    [[ -n "$I" ]] && { echo "  实例:"; sed 's/^/    /' <<<"$I"; }
    [[ -n "$D" ]] && { echo "  云盘:"; sed 's/^/    /' <<<"$D"; }
    [[ -n "$S" ]] && { echo "  快照:"; sed 's/^/    /' <<<"$S"; }
    [[ -n "$E" ]] && { echo "  EIP:";  sed 's/^/    /' <<<"$E"; }
  fi
done
echo
echo "扫完。"