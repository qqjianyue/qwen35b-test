#!/usr/bin/env bash
# ============================================================
# 05/06 层公共库：实例查询、状态轮询、快照、并发保护、汇总报告
#
# 与 _lib/remote.sh 的分工：
#   remote.sh  负责「ssh 侧」（目标解析、rssh/rscp、dry-run 降级）
#   instance.sh 在其之上补「云侧」（aliyun CLI 查询/变更、状态等待、EIP、快照）
#
# 安全约定（05/06 都是「会改变现状」的层，所以规则写死在这里）：
#   1. 有副作用的步骤必须先过 inst_confirm（除非 --yes）
#   2. 02 层正在跑时默认拒绝变更（inst_require_not_busy；--force 才放行），
#      避免另一条流程的实例被误停/误删
#   3. DRY_RUN=1 时所有变更调用只打印；只读查询照常（读不改变任何资源）
#   4. 目标实例以 01 层 plan 为准，不用 secrets 里的残留值
#
# 调用方需先 export：DRY_RUN（可选）、INSTANCE_ID_OPT / REGION_OPT / IP_OVERRIDE
# ============================================================

source "$ROOT/scripts/_lib/remote.sh"

INST_ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
INST_GPU_ENV="${GPU_ENV:-$ROOT/secrets/gpu.env}"
INST_PLAN_FILE="${PLAN_FILE:-$ROOT/results/01-plan.env}"
INST_STATE_FILE="${INST_STATE_FILE:-$ROOT/results/05-maintain.env}"
INST_BUSY_WINDOW_S="${INST_BUSY_WINDOW_S:-900}"

# ---------------------------------------------------------------- 初始化
# 解析目标实例 / 地域，并准备 aliyun CLI。CLOUD_READY=1 表示云侧可用。
inst_init() {
  remote_init

  INST_REGION="${REGION_OPT:-}"
  [[ -n "$INST_REGION" ]] || INST_REGION="$(state_get "$INST_PLAN_FILE" PLAN_REGION)"
  INST_REGION="${INST_REGION:-${ALIYUN_REGION:-cn-hangzhou}}"

  INST_IID="${INSTANCE_ID_OPT:-}"
  [[ -n "$INST_IID" ]] || INST_IID="$(state_get "$INST_PLAN_FILE" PLAN_INSTANCE_ID)"
  [[ -n "$INST_IID" ]] || INST_IID="$(state_get "$INST_ENV_FILE" ALIYUN_INSTANCE_ID)"
  [[ -n "$INST_IID" ]] || INST_IID="$(state_get "$INST_GPU_ENV" GPU_INSTANCE_ID)"

  INST_EIP_ALLOC="$(state_get "$INST_GPU_ENV" GPU_EIP_ALLOC)"
  INST_EIP_ADDR="$(state_get "$INST_GPU_ENV" GPU_EIP_ADDR)"
  [[ -n "$INST_EIP_ADDR" ]] || INST_EIP_ADDR="${INST_IP:-}"

  CLOUD_READY=0
  if [[ -z "${ALIYUN_BIN:-}" ]]; then
    ALIYUN_BIN="$(resolve_cli 2>/dev/null || true)"
  fi
  export ALIYUN_BIN
  if [[ -n "$ALIYUN_BIN" ]] && load_aliyun_credentials && ensure_cli_profile >/dev/null 2>&1; then
    CLOUD_READY=1
  fi

  export INST_REGION INST_IID INST_EIP_ALLOC INST_EIP_ADDR CLOUD_READY
  export INST_ENV_FILE INST_GPU_ENV INST_PLAN_FILE INST_STATE_FILE
}

# ---------------------------------------------------------------- 云侧调用
# 包一层 ali_compat：失败时把前 20 行打到 stderr 并返回非 0，成功时 stdout 只有 JSON
az() {
  local out rc
  out="$(ali_compat "$@" 2>&1)"; rc=$?
  if [[ "$rc" -ne 0 ]]; then
    printf '%s\n' "$out" | head -20 >&2
    return "$rc"
  fi
  printf '%s' "$out"
}

# 只读查询的统一收口：CLOUD_READY=0 时直接返回 1，避免每个步骤重复判断
inst_can_query() {
  [[ "$CLOUD_READY" == "1" ]] && [[ -n "$INST_IID" ]]
}

inst_describe() {
  inst_can_query || return 1
  az ecs DescribeInstances --RegionId "$INST_REGION" --InstanceIds "[\"$INST_IID\"]"
}

# 实例状态：Running / Stopped / Starting / Stopping；不存在或查不到时输出空串
inst_status() {
  local j
  j="$(inst_describe 2>/dev/null)" || j=""
  [[ -n "$j" ]] || { printf ''; return 0; }
  printf '%s' "$j" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit
xs=d.get('Instances',{}).get('Instance',[])
print(xs[0].get('Status','') if xs else '')
" 2>/dev/null
}

# 实例当前公网入口（EIP 优先，其次 NAT 公网 IP）；没有则空串
inst_public_ip() {
  local j
  j="$(inst_describe 2>/dev/null)" || j=""
  [[ -n "$j" ]] || { printf ''; return 0; }
  printf '%s' "$j" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit
xs=d.get('Instances',{}).get('Instance',[])
if not xs:
    raise SystemExit
i=xs[0]
ip=(i.get('PublicIpAddress') or {}).get('IpAddress') or []
if isinstance(ip,list):
    ip=ip[0] if ip else ''
eip=(i.get('EipAddress') or {}).get('IpAddress')
if isinstance(eip,list):
    eip=eip[0] if eip else ''
print(eip or ip or '')
" 2>/dev/null
}

# 实例概览（人读）：状态/规格/计费方式/公网/创建时间
inst_overview() {
  local j
  j="$(inst_describe 2>/dev/null)" || j=""
  [[ -n "$j" ]] || return 1
  printf '%s' "$j" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
xs=d.get('Instances',{}).get('Instance',[])
if not xs:
    raise SystemExit(3)
i=xs[0]
pub=(i.get('PublicIpAddress') or {}).get('IpAddress') or []
if isinstance(pub,list):
    pub=pub[0] if pub else ''
eip=(i.get('EipAddress') or {}).get('IpAddress')
if isinstance(eip,list):
    eip=eip[0] if eip else ''
print('实例ID  : %s' % i.get('InstanceId'))
print('状态    : %s' % i.get('Status'))
print('规格    : %s（%s）' % (i.get('InstanceType'), i.get('ZoneId') or (i.get('Placement') or {}).get('ZoneId') or '-'))
print('计费    : %s / spot=%s' % (i.get('InstanceChargeType'), i.get('SpotStrategy') or '-'))
print('公网    : EIP=%s  NAT=%s' % (eip or '-', pub or '-'))
print('创建    : %s' % (i.get('CreationTime') or '-'))
print('到期    : %s' % (i.get('ExpiredTime') or '-'))
" 2>/dev/null
  return 0
}

# 系统盘 ID（没有系统盘/查不到时输出空）
inst_system_disk_id() {
  local j
  j="$(az ecs DescribeDisks --RegionId "$INST_REGION" --InstanceId "$INST_IID" 2>/dev/null)" || j=""
  [[ -n "$j" ]] || { printf ''; return 0; }
  printf '%s' "$j" | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit
for x in d.get('Disks',{}).get('Disk',[]):
    if x.get('Type')=='system':
        print(x.get('DiskId')); break
" 2>/dev/null
}

# 实例挂载的全部云盘（人读）
inst_list_disks() {
  local j
  j="$(az ecs DescribeDisks --RegionId "$INST_REGION" --InstanceId "$INST_IID" 2>/dev/null)" || j=""
  [[ -n "$j" ]] || return 0
  printf '%s' "$j" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
xs=d.get('Disks',{}).get('Disk',[])
print('云盘    : %d 块' % len(xs))
for x in xs:
    print('  %s %-7s %4sGiB %-10s 随实例释放=%s 状态=%s' % (
        x.get('DiskId'), x.get('Type'), x.get('Size'), x.get('Category'),
        x.get('DeleteWithInstance'), x.get('Status')))
" 2>/dev/null || true
}

# ---------------------------------------------------------------- 远端脚本
# inst_run_script <本地脚本文件> [远端环境变量前缀]
# 把脚本内容经 stdin 交给远端 bash 执行，避免多层引号转义出错。
inst_run_script() {
  local file="$1" envs="${2:-}"
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "ssh $SSH_TARGET '${envs} bash -s' < $(basename "$file")"
    return 0
  fi
  MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 \
    ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "${envs} bash -s" < "$file"
}

# ---------------------------------------------------------------- 状态轮询
# inst_wait_status <目标状态> [最多次数] [间隔秒]；已满足则立即返回 0
inst_wait_status() {
  local target="$1" tries="${2:-60}" interval="${3:-5}" n cur
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "轮询实例状态直到 $target（最多 $((tries * interval))s）"
    return 0
  fi
  for n in $(seq 1 "$tries"); do
    cur="$(inst_status)"
    if [[ "$cur" == "$target" ]]; then
      [[ "$n" -gt 1 ]] && printf '\r%*s\r' 40 '' >/dev/null
      return 0
    fi
    printf '\r  等待 %s… 当前 %s（%d/%d）' "$target" "${cur:-未知}" "$n" "$tries"
    sleep "$interval"
  done
  printf '\r%*s\r' 60 ''
  return 1
}

# ---------------------------------------------------------------- 快照
# inst_create_snapshot <名称前缀>；成功时 stdout 输出 SnapshotId
inst_create_snapshot() {
  local prefix="$1" disk snap_id name
  disk="$(inst_system_disk_id)"
  if [[ -z "$disk" ]]; then
    printf ''; return 1
  fi
  name="${prefix}-$(date +%Y%m%d-%H%M)"
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "给系统盘 $disk 打快照：$name"
    printf 'dry-run-snapshot'
    return 0
  fi
  az ecs CreateSnapshot --RegionId "$INST_REGION" --DiskId "$disk" --SnapshotName "$name" \
    | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
print(d.get('SnapshotId',''))
" 2>/dev/null || { printf ''; return 1; }
}

# inst_snapshot_status <SnapshotId>；输出「Status Progress」，查不到时输出空
inst_snapshot_status() {
  local id="$1"
  [[ -n "$id" ]] || return 0
  az ecs DescribeSnapshots --RegionId "$INST_REGION" --SnapshotIds "[\"$id\"]" 2>/dev/null | "$PY" -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit
xs=d.get('Snapshots',{}).get('Snapshot',[])
if xs:
    x=xs[0]
    print('%s %s' % (x.get('Status',''), x.get('Progress','')))
" 2>/dev/null
}

# inst_wait_snapshot <SnapshotId> [超时秒=1800] [间隔秒=20]
# 必须等到 accomplished 才算「有回滚盘」：
#   CreateSnapshot 只是受理，盘一删、快照可能还在 0% 就废了。
# 返回：0=完成 1=失败/查不到 2=超时
inst_wait_snapshot() {
  local id="$1" timeout="${2:-1800}" interval="${3:-20}" st pr start now used
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "等快照 $id 打完（最多 ${timeout}s）"
    return 0
  fi
  [[ -n "$id" ]] || return 1
  start="$(date +%s)"
  while :; do
    st=""; pr=""
    read -r st pr <<<"$(inst_snapshot_status "$id")" 2>/dev/null || true
    case "$st" in
      accomplished)
        printf '\r%*s\r' 62 ''
        return 0 ;;
      failed|error|canceled|"")
        printf '\r%*s\r' 62 ''
        return 1 ;;
    esac
    used=$(( $(date +%s) - start ))
    printf '\r  快照 %s %s（已等 %ds/%ds）' "$st" "${pr:-?}" "$used" "$timeout"
    now="$(date +%s)"
    if [[ $((now - start)) -ge "$timeout" ]]; then
      printf '\r%*s\r' 62 ''
      return 2
    fi
    sleep "$interval"
  done
}

# ---------------------------------------------------------------- 并发保护
# 02 层正在跑时返回原因字符串（空串表示没在跑）。
# 判据：02 的临时片段目录里最近 INST_BUSY_WINDOW_S 秒内仍有写入，或 live 日志刚更新。
inst_busy_reason() {
  local d f mt newest=0 now cutoff
  now="$(date +%s)"
  cutoff=$((now - INST_BUSY_WINDOW_S))
  for d in "$ROOT"/results/.setup.* "$ROOT"/results/.preflight.*; do
    [[ -d "$d" ]] || continue
    for f in "$d"/*; do
      [[ -e "$f" ]] || continue
      mt="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
      [[ "$mt" -gt "$newest" ]] && newest="$mt"
    done
  done
  for f in "$ROOT"/results/02-setup-live.log; do
    [[ -f "$f" ]] || continue
    mt="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
    [[ "$mt" -gt "$newest" ]] && newest="$mt"
  done
  if [[ "$newest" -gt 0 && "$newest" -ge "$cutoff" ]]; then
    printf '02 层流程似乎正在运行（%d 秒前仍有输出）' "$((now - newest))"
  fi
}

# 变更前的并发门禁：忙则 pf_fail 并返回 1（--force 放行）
inst_require_not_busy() {
  local reason
  if [[ "$DRY_RUN" == "1" ]]; then
    pf_line "演练：跳过并发检查（不改变任何资源）"
    return 0
  fi
  reason="$(inst_busy_reason)"
  [[ -z "$reason" ]] && return 0
  if [[ "${FORCE_BUSY:-0}" == "1" ]]; then
    pf_warn "$reason —— 已给 --force，继续（风险自负）"
    return 0
  fi
  pf_fail "$reason，拒绝变更，避免影响另一个实例的流程"
  pf_line "确认对方已经结束再加 --force；只想看现状请用默认（只读）模式"
  return 1
}

# ---------------------------------------------------------------- 确认
# 变更前的统一确认：--yes 直接通过；非交互环境没有 --yes 则拒绝
inst_confirm() {
  local prompt="${1:-确认执行}"
  if [[ "$DRY_RUN" == "1" ]]; then
    pf_line "演练：跳过确认（$prompt）"
    return 0
  fi
  if [[ "${ASSUME_YES:-0}" == "1" ]]; then
    pf_line "--yes：跳过确认"
    return 0
  fi
  if [[ ! -t 0 ]]; then
    pf_warn "非交互环境且未给 --yes —— 不做任何变更"
    return 1
  fi
  local ans
  read -r -p "  ${prompt}（输入 yes 继续）: " ans || return 1
  [[ "$ans" == "yes" ]]
}

# ---------------------------------------------------------------- 状态与报告
# 写状态（dry-run 不落盘）
inst_state_set() {
  local file="$1" key="$2" val="$3"
  state_write "$file" "$key" "$val"
}

# 子步骤收尾：inst_finish <片段名如 05_01> <步骤名> <中文标签>
inst_finish() {
  local frag="$1" name="$2" label="$3"
  if [[ -n "${FRAGMENT_DIR:-}" ]]; then
    pf_write_fragment "$FRAGMENT_DIR/${frag}.json" "$name"
  fi
  pf_summary "$label"
}

# 汇总报告：layer_report <片段目录> <glob> <输出 json> <layer 名> [k=v ...]
# stdout 输出 overall（pass/warn/fail），调用方直接捕获
layer_report() {
  local frag_dir="$1" pattern="$2" out="$3" layer="$4"
  shift 4
  local generated_at
  generated_at="$(date -Is)"
  "$PY" - "$frag_dir" "$pattern" "$out" "$layer" "$generated_at" "$DRY_RUN" "$@" <<'PY' 2>/dev/null
import glob, json, os, sys

frag_dir, pattern, out, layer, generated_at, dry_run = sys.argv[1:7]
extras = {}
for kv in sys.argv[7:]:
    if "=" in kv:
        k, v = kv.split("=", 1)
        extras[k] = v

steps = []
for path in sorted(glob.glob(os.path.join(frag_dir, pattern))):
    try:
        with open(path, encoding="utf-8") as fh:
            steps.append(json.load(fh))
    except Exception:
        pass

statuses = [str(s.get("status", "fail")) for s in steps]
if "fail" in statuses:
    overall = "fail"
elif "warn" in statuses:
    overall = "warn"
else:
    overall = "pass"

payload = {
    "generated_at": generated_at,
    "layer": layer,
    "dry_run": dry_run == "1",
    "overall": overall,
    "steps": steps,
}
payload.update(extras)
with open(out, "w", encoding="utf-8", newline="\n") as fh:
    json.dump(payload, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
print(overall)
PY
}

# 读汇总报告里的 overall
layer_overall() {
  "$PY" -c "
import json,sys
try:
    print(json.load(open(sys.argv[1],encoding='utf-8')).get('overall','fail'))
except Exception:
    print('fail')
" "$1" 2>/dev/null || echo fail
}
