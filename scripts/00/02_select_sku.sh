#!/usr/bin/env bash
# ============================================================
# 00 层子步骤 02：在指定可用区内列举四种 L20 规格的抢占价，选最便宜的 (规格, 可用区)
# 只读：只调 DescribeAvailableResource / DescribeSpotPriceHistory，不创建资源。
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
DESIRED_ZONES="${ZONES:-${ALIYUN_ZONES:-}}"
if [[ -z "$DESIRED_ZONES" && "$REGION" == cn-hangzhou ]]; then
  DESIRED_ZONES="cn-hangzhou-b,cn-hangzhou-k,cn-hangzhou-j"
fi
DESIRED_ZONES="${DESIRED_ZONES// /}"
export DESIRED_ZONES

DEFAULT_TYPES="ecs.gn8ia.2xlarge,ecs.gn8ia.4xlarge,ecs.gn8is.2xlarge,ecs.gn8is.4xlarge"
CANDIDATE_TYPES="${TYPES:-${ALIYUN_CANDIDATE_TYPES:-$DEFAULT_TYPES}}"
if [[ -n "${INSTANCE_TYPE:-}" ]]; then
  CANDIDATE_TYPES="$INSTANCE_TYPE"
fi
CANDIDATE_TYPES="${CANDIDATE_TYPES// /}"
export CANDIDATE_TYPES

ROWS_FILE="${ROWS_FILE:-${RUN_DIR:-/tmp}/00_02_rows.tsv}"
SELECTED_ENV="${SELECTED_ENV:-$ROOT/results/preflight-selected.env}"
: > "$ROWS_FILE"

pf_sec "3. 规格 / 可用区 / 抢占价"

if [[ -z "${ALIYUN_BIN:-}" ]]; then
  ALIYUN_BIN="$(resolve_cli 2>/dev/null || true)"; export ALIYUN_BIN
fi
if [[ -z "${ALIYUN_BIN:-}" ]]; then
  pf_fail "CLI 不可用，无法比价"
else
  if [[ -n "$DESIRED_ZONES" ]]; then
    pf_line "指定可用区：$DESIRED_ZONES"
  else
    pf_line "未指定可用区，使用接口返回的全部有货区"
  fi
  pf_line "候选规格：$CANDIDATE_TYPES"

  IFS=',' read -ra TYPE_ARR <<< "$CANDIDATE_TYPES"

  # 可用区是否有现成交换机（只读查询）。ecs-user 没有 CreateVSwitch 权限，
  # 所以同价时优先选有现成交换机的区，避免选出一个「要额外授权才能落地」的组合。
  VSW_ZONES_FILE="$RUN_DIR/00_02_vsw_zones.txt"
  : > "$VSW_ZONES_FILE"
  VSW_ARGS=(ecs DescribeVSwitches --RegionId "$REGION" --PageSize 50)
  [[ -n "${ALIYUN_VPC_ID:-}" ]] && VSW_ARGS+=(--VpcId "$ALIYUN_VPC_ID")
  ali_compat "${VSW_ARGS[@]}" > "$RUN_DIR/00_02_vswitches.json" 2>/dev/null || true
  "$PY" -c "
import json,sys
try:
    d=json.load(open(sys.argv[1],encoding='utf-8'))
except Exception:
    raise SystemExit
zones=set()
for v in d.get('VSwitches',{}).get('VSwitch',[]):
    z=str(v.get('ZoneId') or '')
    if z: zones.add(z)
open(sys.argv[2],'w',encoding='utf-8').write('\n'.join(sorted(zones))+'\n')
" "$RUN_DIR/00_02_vswitches.json" "$VSW_ZONES_FILE" 2>/dev/null || true
  VSW_ZONES="$(paste -sd, "$VSW_ZONES_FILE" 2>/dev/null || true)"
  [[ -n "$VSW_ZONES" ]] && pf_line "已有交换机的可用区：$VSW_ZONES（同价时优先）" || pf_line "未查到已有交换机"

  pf_line "查询规格硬件配置（DescribeInstanceTypes）"
  SPEC_DIR="$RUN_DIR/00_02_specs"
  SPEC_TSV="$RUN_DIR/00_02_specs.tsv"
  mkdir -p "$SPEC_DIR"
  : > "$SPEC_TSV"
  SPEC_FAMILIES="$(printf '%s\n' "${TYPE_ARR[@]}" | sed -E 's/\.[^.]+$//' | sort -u)"
  while IFS= read -r fam; do
    [[ -n "$fam" ]] || continue
    ali_compat ecs DescribeInstanceTypes --InstanceTypeFamily "$fam" > "$SPEC_DIR/$fam.json" 2>/dev/null || true
  done <<< "$SPEC_FAMILIES"

  "$PY" - "$SPEC_DIR" "$SPEC_TSV" <<'PY'
import glob, json, os, sys
rows = []
for path in glob.glob(os.path.join(sys.argv[1], "*.json")):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        continue
    for item in data.get("InstanceTypes", {}).get("InstanceType", []):
        tid = str(item.get("InstanceTypeId") or "")
        if not tid:
            continue
        def clean(value):
            return str("" if value is None else value).replace("\t", " ").replace("\n", " ")
        rows.append([
            tid,
            clean(item.get("PhysicalProcessorModel")),
            clean(item.get("CpuCoreCount")),
            clean(item.get("MemorySize")),
            clean(item.get("GPUSpec")),
            clean(item.get("GPUAmount")),
            clean(item.get("GPUMemorySize")),
            clean(item.get("CpuSpeedFrequency")),
            clean(item.get("CpuTurboFrequency")),
        ])
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    for row in rows:
        fh.write("\t".join(row) + "\n")
PY

  pf_line ""
  pf_line "规格                     CPU                                       核 / 内存          GPU / 显存"
  "$PY" - "$SPEC_TSV" "$CANDIDATE_TYPES" <<'PY'
import sys
specs = {}
for line in open(sys.argv[1], encoding="utf-8"):
    parts = line.rstrip("\n").split("\t")
    if parts[0]:
        specs[parts[0]] = parts

for tid in [x for x in sys.argv[2].split(",") if x]:
    row = specs.get(tid)
    if not row:
        print("     %-24s %-42s %-18s %s" % (tid, "未找到（规格不存在或地域不可售）", "—", "—"))
        continue
    cpu = row[1] or "—"
    core_mem = ("%s 核 / %s GiB" % (row[2], row[3])) if (row[2] or row[3]) else "—"
    gpu = ("%s × %s" % (row[5], row[4])) if (row[4] or row[5]) else "—"
    vram = ""
    try:
        total = float(row[5]) * float(row[6])
        vram = "（合计 %.0f GiB）" % total
    except Exception:
        pass
    gmem = ("%s GiB/卡%s" % (row[6], vram)) if row[6] else "—"
    print("     %-24s %-42s %-18s %s / %s" % (tid, cpu[:42], core_mem, gpu, gmem))
PY

  for t in "${TYPE_ARR[@]}"; do
    [[ -n "$t" ]] || continue
    STOCK_JSON="$(ali_compat ecs DescribeAvailableResource \
                  --RegionId "$REGION" --DestinationResource zone --InstanceType "$t" 2>&1)" || STOCK_JSON=""
    STOCK_ZONES="$(printf '%s' "$STOCK_JSON" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print(''); raise SystemExit
zs=d.get('AvailableZones',{}).get('AvailableZone',[])
print(','.join(str(z.get('ZoneId','')) for z in zs if z.get('StatusCategory')=='WithStock'))
" 2>/dev/null || true)"

    ALLOWED="$("$PY" - "$STOCK_ZONES" "$DESIRED_ZONES" <<'PY'
import sys
stock = set(x for x in sys.argv[1].split(',') if x)
want = set(x for x in sys.argv[2].split(',') if x)
print(','.join(sorted(stock & want) if want else sorted(stock)))
PY
)"
    if [[ -z "$ALLOWED" ]]; then
      pf_warn "$t 在指定可用区没有库存"
      continue
    fi

    # 细粒度复核：zone 级 WithStock 只代表「该区有这个规格的资源记录」，
    # 不代表该规格此刻真的能创建。实测过 RunInstances 报 OperationDenied.NoStock，
    # 而粗粒度查询仍说 WithStock 的情况。必须逐个可用区查 InstanceType 级状态。
    FINE_STOCK=""
    IFS=',' read -ra ZONE_ARR <<< "$ALLOWED"
    for z in "${ZONE_ARR[@]}"; do
      [[ -n "$z" ]] || continue
      FINE_FILE="$RUN_DIR/00_02_fine_${t}_${z}.json"
      ali_compat ecs DescribeAvailableResource \
          --RegionId "$REGION" --ZoneId "$z" --DestinationResource InstanceType \
          --InstanceType "$t" --InstanceChargeType PostPaid \
          --SpotStrategy SpotAsPriceGo > "$FINE_FILE" 2>/dev/null || true
      FINE_OK="$("$PY" -c "
import json,sys
try:
    d=json.load(open(sys.argv[1],encoding='utf-8'))
except Exception:
    print('0'); raise SystemExit
typ, zone = sys.argv[2], sys.argv[3]
ok=False
for zz in d.get('AvailableZones',{}).get('AvailableZone',[]):
    if zone and zz.get('ZoneId') != zone: continue
    for r in zz.get('AvailableResources',{}).get('AvailableResource',[]):
        for s in r.get('SupportedResources',{}).get('SupportedResource',[]):
            if s.get('Value')==typ and s.get('StatusCategory')=='WithStock': ok=True
print('1' if ok else '0')
" "$FINE_FILE" "$t" "$z" 2>/dev/null || true)"
      if [[ "$FINE_OK" == "1" ]]; then
        FINE_STOCK="${FINE_STOCK:+$FINE_STOCK,}$z"
      else
        pf_warn "细粒度复核：$t @ $z 已售罄（SoldOut），从比价里剔除"
      fi
    done
    ALLOWED="$FINE_STOCK"
    if [[ -z "$ALLOWED" ]]; then
      pf_warn "$t 细粒度复核后无可用区（粗粒度有货但实际售罄）"
      continue
    fi

    PRICE_JSON="$(ali_compat ecs DescribeSpotPriceHistory \
                  --RegionId "$REGION" --InstanceType "$t" --NetworkType vpc 2>&1)" || PRICE_JSON=""
    PRICE_FILE="$RUN_DIR/00_02_price_${t}.json"
    printf '%s' "$PRICE_JSON" > "$PRICE_FILE"
    "$PY" - "$t" "$ALLOWED" "$ROWS_FILE" "$PRICE_FILE" <<'PY'
import json, sys
typ, allowed_csv, rows_path, price_path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
allowed = set(x for x in allowed_csv.split(',') if x)
try:
    with open(price_path, encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    sys.exit(0)
history = data.get("SpotPrices", {}).get("SpotPriceType", []) or []
latest = {}
for item in sorted(history, key=lambda x: str(x.get("Timestamp", ""))):
    zone = str(item.get("ZoneId") or "")
    if zone and zone in allowed:
        latest[zone] = item
with open(rows_path, "a", encoding="utf-8") as fh:
    for zone, item in latest.items():
        fh.write("%s\t%s\t%s\t%s\n" % (
            typ, zone, item.get("SpotPrice", ""), item.get("OriginPrice", "")))
PY

    COUNT="$(grep -c "^$t" "$ROWS_FILE" 2>/dev/null || true)"
    if [[ "${COUNT:-0}" -eq 0 ]]; then
      pf_warn "$t 有库存，但没有拿到抢占价历史"
    else
      pf_ok "$t 拿到 $COUNT 条可用区价格"
    fi
  done

  if [[ -s "$ROWS_FILE" ]]; then
    pf_line ""
    pf_line "规格                     可用区            抢占价    按量价"
    "$PY" - "$ROWS_FILE" <<'PY'
import sys
for line in open(sys.argv[1], encoding="utf-8"):
    typ, zone, spot, origin = line.rstrip("\n").split("\t")
    print("     %-24s %-18s ¥%-8s ¥%s" % (typ, zone, spot, origin))
PY

    BEST="$("$PY" - "$ROWS_FILE" "$VSW_ZONES_FILE" <<'PY'
import sys
try:
    vsw_zones = set(x.strip() for x in open(sys.argv[2], encoding="utf-8") if x.strip())
except Exception:
    vsw_zones = set()
rows = []
for line in open(sys.argv[1], encoding="utf-8"):
    typ, zone, spot, origin = line.rstrip("\n").split("\t")
    try:
        price = float(spot)
    except Exception:
        continue
    # 价格第一，其次「该区是否已有交换机」（有=0 排前面），最后按区名稳定排序
    rows.append((price, 0 if zone in vsw_zones else 1, zone, typ, spot, origin))
if rows:
    rows.sort()
    _, _, zone, typ, spot, origin = rows[0]
    print("\t".join([typ, zone, spot, origin]))
PY
)"
    if [[ -n "$BEST" ]]; then
      IFS=$'\t' read -r BEST_TYPE BEST_ZONE BEST_SPOT BEST_ORIGIN <<< "$BEST"
      pf_ok "最便宜：$BEST_TYPE @ $BEST_ZONE，抢占价 ¥$BEST_SPOT/h（按量 ¥$BEST_ORIGIN/h）"
      mkdir -p "$(dirname "$SELECTED_ENV")"
      {
        echo "SELECTED_INSTANCE_TYPE=$BEST_TYPE"
        echo "SELECTED_ZONE=$BEST_ZONE"
        echo "SELECTED_SPOT_PRICE=$BEST_SPOT"
        echo "SELECTED_ORIGIN_PRICE=$BEST_ORIGIN"
      } > "$SELECTED_ENV"
      "$PY" - "$SPEC_TSV" "$SELECTED_ENV" "$BEST_TYPE" <<'PY'
import sys
spec = {}
for line in open(sys.argv[1], encoding="utf-8"):
    parts = line.rstrip("\n").split("\t")
    spec[parts[0]] = parts
row = spec.get(sys.argv[3])
if row:
    values = {
        "SELECTED_CPU_MODEL": row[1],
        "SELECTED_CPU_CORES": row[2],
        "SELECTED_MEMORY_GIB": row[3],
        "SELECTED_GPU_SPEC": row[4],
        "SELECTED_GPU_COUNT": row[5],
        "SELECTED_GPU_MEMORY_GIB": row[6],
        "SELECTED_CPU_FREQ_GHZ": row[7],
        "SELECTED_CPU_TURBO_GHZ": row[8],
    }
    with open(sys.argv[2], "a", encoding="utf-8") as fh:
        for key, value in values.items():
            fh.write("%s=%s\n" % (key, value))
PY
      pf_line "已写入 $SELECTED_ENV（含规格与硬件信息，供 01_create_instance.sh 使用）"
    else
      pf_fail "价格记录里没有可解析的数字"
    fi
  else
    pf_fail "四种规格在指定可用区都没有可用的抢占价"
  fi
fi

if [[ -n "${FRAGMENT_DIR:-}" ]]; then
  pf_write_fragment "$FRAGMENT_DIR/00_02.json" "02_select_sku"
fi

pf_summary "规格比价"
