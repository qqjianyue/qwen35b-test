#!/usr/bin/env bash
# ============================================================
# 启动已停止的抢占式实例（关机省费 → 需要时再开机续跑）
#
#   bash scripts/local/aliyun/06_start_instance.sh
#   bash scripts/local/aliyun/06_start_instance.sh --check   # 只看状态
#
# 说明：
#   - 实例是抢占式 + 中断模式 Stop，停止后可以再启动，**系统盘和已下载的权重都还在**
#   - 停机用 StopInstance --StoppedMode StopCharging：GPU 计算不计费，只留系统盘存储费
#   - 开机后公网 IP 不变
# ============================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# shellcheck source=./_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

ENV_FILE="$ROOT/secrets/aliyun.env"
[[ -f "$ENV_FILE" ]] || die "缺少 $ENV_FILE（先跑 00_preflight.sh 生成）"

# 只取需要的键，不 source 整个文件（避免把密钥带进环境）
INSTANCE_ID="$(grep -E '^ALIYUN_INSTANCE_ID=' "$ENV_FILE" | cut -d= -f2- | tr -d '\r')"
[[ -n "$INSTANCE_ID" ]] || die "secrets/aliyun.env 里没有 ALIYUN_INSTANCE_ID"

REGION="${ALIYUN_REGION:-cn-hangzhou}"
CHECK_ONLY=0
[[ "${1:-}" == "--check" ]] && CHECK_ONLY=1

ensure_cli_profile >/dev/null 2>&1
resolve_cli >/dev/null 2>&1 || die "找不到 aliyun CLI（放在 .tools/aliyun/ 或 PATH 里）"
ALIYUN_BIN="$(resolve_cli)"

instance_status() {
  ali_compat ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$INSTANCE_ID\"]" 2>&1 \
    | python -c "
import json, sys
try:
    d = json.load(sys.stdin)
    i = d['Instances']['Instance'][0]
    print(i.get('Status', '?'))
except Exception:
    print('?')
"
}

instance_field() {   # $1=字段名
  ali_compat ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$INSTANCE_ID\"]" 2>&1 \
    | python -c "
import json, sys
try:
    d = json.load(sys.stdin)
    print(d['Instances']['Instance'][0].get('$1', ''))
except Exception:
    print('')
"
}

log "实例 $INSTANCE_ID 当前状态：$(instance_status)"
log "计费模式(StoppedMode)：$(instance_field StoppedMode)"
log "公网 IP：$(instance_field PublicIpAddress)"

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  exit 0
fi

if [[ "$(instance_status)" == "Running" ]]; then
  ok "已经在运行，无需启动"
  exit 0
fi

log "启动实例……"
out="$(ali_compat ecs StartInstance --RegionId "$REGION" --InstanceId "$INSTANCE_ID" 2>&1)"
if printf '%s' "$out" | grep -qiE '"RequestId"'; then
  ok "启动请求已接受"
else
  warn "启动返回：$(printf '%s' "$out" | head -c 300)"
fi

log "等待进入 Running……"
for i in $(seq 1 60); do
  sleep 10
  st="$(instance_status)"
  case "$st" in
    Running) ok "已就绪（约 $((i*10)) 秒）"; break ;;
    Stopping|Starting) : ;;
    *) warn "状态=$st" ;;
  esac
done

log "当前状态：$(instance_status)"
log "公网 IP：$(instance_field PublicIpAddress)"
log "下一步：等 ssh 通后跑 scripts/server/02_download_model.sh awq（会跳过已下载的部分续传）"
