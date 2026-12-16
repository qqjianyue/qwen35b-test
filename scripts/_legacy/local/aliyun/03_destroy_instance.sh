#!/usr/bin/env bash
# ============================================================
# 阿里云实例：收尾释放（第 2 步 · 最后一个动作）
#
# 默认行为：只释放实例，**系统盘保留**（创建时已关掉「随实例释放」）。
#          抢占式实例即使被中断回收，磁盘也在，下次能拿它快速起新机器。
#
# 用法：
#   bash scripts/local/aliyun/03_destroy_instance.sh              # 先做快照，再释放实例（保留盘）
#   bash scripts/local/aliyun/03_destroy_instance.sh --no-snapshot
#   bash scripts/local/aliyun/03_destroy_instance.sh --release-disk  # 连盘一起释放（彻底清干净）
#   bash scripts/local/aliyun/03_destroy_instance.sh --release-disk --cleanup --yes
#         # 一次性清干净：实例 + 系统盘 + 本项目建的安全组 + 本项目建的密钥对
#
# ⚠️ --cleanup 只删 secrets/aliyun.env 里记录着的安全组和密钥对，
#    也就是本项目自己创建的那些；账号里原有的 VPC / 交换机 / 密钥对不动。
# ============================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ENV_FILE="$ROOT/secrets/aliyun.env"

MAKE_SNAPSHOT=1
RELEASE_DISK=0
CLEANUP=0
ASSUME_YES=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-snapshot) MAKE_SNAPSHOT=0; shift ;;
    --release-disk) RELEASE_DISK=1; shift ;;
    --cleanup)     CLEANUP=1; shift ;;
    -y|--yes)      ASSUME_YES=1; shift ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m[destroy]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[destroy] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

[[ -f "$ENV_FILE" ]] || die "找不到 $ENV_FILE"
# shellcheck source=./_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
load_env_file "$ENV_FILE"

REGION="${ALIYUN_REGION:-cn-hangzhou}"
INSTANCE_ID="${ALIYUN_INSTANCE_ID:-}"
[[ -n "$INSTANCE_ID" ]] || die "$ENV_FILE 里没有 ALIYUN_INSTANCE_ID"

load_aliyun_credentials \
  || die "没读到可用的 AccessKey（secrets/access-token.env 或 secrets/aliyun.env）"
ALIYUN_BIN="$(resolve_cli)" \
  || die "未找到 aliyun CLI（下载 https://aliyuncli.alicdn.com/aliyun-cli-windows-amd64.zip 解压到 $ROOT/.tools/aliyun/）"

ensure_cli_profile || die "生成 CLI profile 失败（$CLI_CONFIG_PATH）"

PY="$(pick_python)" || die "需要 python3 或 python"

az() {
  local out
  if ! out="$(ali_compat "$@" 2>&1)"; then
    printf '%s\n' "$out" | head -20 >&2 || true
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

# ------------------------------------------------------------------ 现状
log "实例 $INSTANCE_ID（$REGION）"
INFO="$(ali_compat ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$INSTANCE_ID\"]" 2>/dev/null || true)"
if printf '%s' "$INFO" | grep -q '"InstanceId"'; then
  printf '%s' "$INFO" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
for i in d.get('Instances',{}).get('Instance',[]):
    ip=i.get('PublicIpAddress') or {}
    if isinstance(ip, dict): ip=ip.get('IpAddress')
    if isinstance(ip, list): ip=ip[0] if ip else ''
    print('  状态   :', i.get('Status'))
    print('  规格   :', i.get('InstanceType'))
    print('  公网IP :', ip or '')
    print('  到期   :', i.get('ExpiredTime'))
" 2>/dev/null || warn "读不到实例详情"
else
  warn "实例 $INSTANCE_ID 已经不存在了（可能已释放过）"
fi

DISKS="$(ali_compat ecs DescribeDisks --RegionId "$REGION" --InstanceId "$INSTANCE_ID" 2>/dev/null || true)"
printf '%s' "$DISKS" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
for x in d.get('Disks',{}).get('Disk',[]):
    print('  磁盘   : %s  %s  %sGiB  随实例释放=%s' % (
        x.get('DiskId'), x.get('Type'), x.get('Size'), x.get('DeleteWithInstance')))
" 2>/dev/null || true

# ------------------------------------------------------------------ 确认
echo
if [[ "$RELEASE_DISK" -eq 1 ]]; then
  warn "本次会连磁盘一起释放 —— 权重和 venv 都会没，确认你还要继续。"
else
  log "本次只释放实例，系统盘保留（权重/venv 留着，下次能快速恢复）。"
fi
if [[ "$MAKE_SNAPSHOT" -eq 1 ]]; then log "释放前会先给系统盘打快照（多一份保险，费用很小）。"; fi
echo
if [[ "$ASSUME_YES" -eq 1 ]]; then
  log "--yes：跳过确认"
else
  read -r -p "  输入 yes 确认执行: " ANS || { log "已取消"; exit 0; }
  [[ "$ANS" == "yes" ]] || { log "已取消"; exit 0; }
fi
echo

# ------------------------------------------------------------------ 快照
if [[ "$MAKE_SNAPSHOT" -eq 1 ]]; then
  DISK_ID="$(printf '%s' "$DISKS" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
for x in d.get('Disks',{}).get('Disk',[]):
    if x.get('Type')=='system':
        print(x.get('DiskId')); break
")"
  if [[ -n "$DISK_ID" ]]; then
    SNAP="$(az ecs CreateSnapshot --RegionId "$REGION" --DiskId "$DISK_ID" \
            --SnapshotName "qwen4-$(date +%Y%m%d-%H%M)" 2>&1 || true)"
    printf '%s\n' "$SNAP" | grep -q '"SnapshotId"' \
      && ok "快照已创建：$(printf '%s' "$SNAP" | "$PY" -c "import json,sys;print(json.load(sys.stdin).get('SnapshotId',''))" 2>/dev/null)" \
      || warn "快照没成功（继续释放）"
  fi
fi

# ------------------------------------------------------------------ 释放实例
# 注意：API 名是 DeleteInstance（不是 ReleaseInstance —— 后者在当前 CLI 里已不存在）
if az ecs DeleteInstance --RegionId "$REGION" --InstanceId "$INSTANCE_ID" >/dev/null 2>&1; then
  ok "实例已释放"
else
  warn "释放实例返回错误（可能已经释放过了）"
fi

# ------------------------------------------------------------------ 释放磁盘
if [[ "$RELEASE_DISK" -eq 1 ]]; then
  sleep 5
  DISK_ID="$(printf '%s' "$DISKS" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
for x in d.get('Disks',{}).get('Disk',[]):
    if x.get('Type')=='system':
        print(x.get('DiskId')); break
")"
  if [[ -n "$DISK_ID" ]]; then
    az ecs DeleteDisk --RegionId "$REGION" --DiskId "$DISK_ID" >/dev/null 2>&1 \
      && ok "磁盘已释放" \
      || warn "磁盘释放失败 —— 到控制台 云盘 页面手动释放"
  fi
else
  echo
  ok "系统盘已保留（在控制台 云盘 里能看到，状态为「待挂载」）"
  echo "     下次要用：控制台里用这块盘创建新实例并挂载，或用脚本指定 ALIYUN_SYSTEM_DISK_ID 挂载"
  echo "     ⚠️ 保留的盘会按量付费（200GB ESSD PL1 ≈ ¥0.35/h），不用了就手动释放"
  echo "     💡 如果实例只是被抢占回收停机了（SpotInterruptionBehavior=Stop），"
  echo "        不用重新建：aliyun ecs StartInstance --InstanceId <id> 就能恢复"
fi

# ------------------------------------------------------------------ 清理本项目建的资源
if [[ "$CLEANUP" -eq 1 ]]; then
  step "清理本项目创建的资源"
  # 只删 secrets/aliyun.env 里记录着的那些 —— 也就是本项目建的。
  # 账号里原有的 VPC / 交换机 / 安全组 / 密钥对一律不动。
  SG="${ALIYUN_SECURITY_GROUP_ID:-}"
  if [[ -n "$SG" ]]; then
    if az ecs DeleteSecurityGroup --RegionId "$REGION" --SecurityGroupId "$SG" >/dev/null 2>&1; then
      ok "安全组已删：$SG"
      set_env ALIYUN_SECURITY_GROUP_ID ""
    else
      warn "安全组 $SG 删除失败 —— 去控制台手动删（可能还有实例在用）"
    fi
  fi
  KP="${ALIYUN_KEY_PAIR_NAME:-}"
  if [[ -n "$KP" ]]; then
    if az ecs DeleteKeyPairs --RegionId "$REGION" --KeyPairNames "[\"$KP\"]" >/dev/null 2>&1; then
      ok "密钥对已删：$KP"
      set_env ALIYUN_KEY_PAIR_NAME ""
    else
      warn "密钥对 $KP 删除失败 —— 去控制台手动删"
    fi
  fi
  set_env ALIYUN_INSTANCE_ID ""
  set_env ALIYUN_PUBLIC_IP ""
  set_env ALIYUN_SYSTEM_DISK_ID ""
  echo
  echo "  保留未动（账号原有资源）：VPC / 交换机 / 原密钥对"
  echo "  本地私钥仍在：${ALIYUN_SSH_KEY_PATH:-~/.ssh/aliyun_qwen4}（下次创建会复用同一对）"
fi
