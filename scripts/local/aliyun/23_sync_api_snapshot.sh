#!/usr/bin/env bash
# ============================================================
# GPU 实例上 vLLM API 的快照同步
#
# 产物（固定命名，给 app 直接读）：
#   app/config/active-api-{ip}.json    实例 Running（服务在跑就带上完整信息）
#   app/config/offline-api-{ip}.json   实例已停机 / 已销毁（改名的同时记下时间和原因）
#
# 用法：
#   bash scripts/local/aliyun/23_sync_api_snapshot.sh          # sync：按实例实际状态自动处理
#   bash scripts/local/aliyun/23_sync_api_snapshot.sh fetch    # 强制抓一次（不查云状态）
#   bash scripts/local/aliyun/23_sync_api_snapshot.sh offline  # 强制改名 offline（不查云）
#   bash scripts/local/aliyun/23_sync_api_snapshot.sh status   # 看本地快照 + 云端实例状态
#   bash scripts/local/aliyun/23_sync_api_snapshot.sh sweep    # 只把失效的 active 快照转 offline
#
# 可选环境变量：
#   GPU_INSTANCE_ID / GPU_PUBLIC_ADDR   见 secrets/gpu.env（脚本会自动读写）
#   API_CONFIG_DIR                      快照目录，默认 <repo>/app/config
#   API_PORT                            服务端口，默认 8000
#   ALIYUN_REGION                       默认 cn-hangzhou
#   ALIYUN_SSH_KEY_PATH                 默认 ~/.ssh/aliyun_qwen4
#
# 为什么要走 SSH：8000 端口通常没对公网放行（安全组只开 22），
# 所以默认在实例内 curl 127.0.0.1:8000；直连能通时优先直连。
# ============================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=../../_lib/common.sh
source "$ROOT/scripts/_lib/common.sh"

STATE="$ROOT/secrets/gpu.env"
CONFIG_DIR="${API_CONFIG_DIR:-$ROOT/app/config}"
PORT="${API_PORT:-8000}"
KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"; KEY_PATH="${KEY_PATH/#\~/$HOME}"
REGION="${ALIYUN_REGION:-cn-hangzhou}"
PYHELPER="$HERE/_api_snapshot.py"
CMD="${1:-sync}"

log()  { printf '\033[1;36m[api]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[api] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

get_state() { [[ -f "$STATE" ]] && grep -E "^$1=" "$STATE" 2>/dev/null | tail -1 | cut -d= -f2- || true; }
set_state() {
  touch "$STATE"; chmod 600 "$STATE" 2>/dev/null || true
  if grep -qE "^$1=" "$STATE" 2>/dev/null; then
    sed -i "s|^$1=.*|$1=$2|" "$STATE"
  else
    printf '%s=%s\n' "$1" "$2" >> "$STATE"
  fi
}

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
          -o ConnectTimeout=8 -o ServerAliveInterval=15)
ssh_do() { ssh -i "$KEY_PATH" "${SSH_OPTS[@]}" "root@$1" "${@:2}"; }

mkdir -p "$CONFIG_DIR"

# ---------------------------------------------------------------- 云侧查询
# 输出实例 JSON 到 $1；实例不存在（已销毁）时返回非 0
describe_instance() {
  local iid="$1" out="$2" j
  j="$(ali ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$iid\"]" 2>&1)"
  printf '%s' "$j" > "$out"
  printf '%s' "$j" | grep -q "\"InstanceId\": *\"$iid\"" || return 1
  return 0
}

inst_field() {  # 从 describe 的裸 JSON 里取字段（不依赖 jq）
  grep -o "\"$1\": *\"[^\"]*\"" "$2" 2>/dev/null | head -1 | sed 's/.*: *"\(.*\)"$/\1/'
}

# ---------------------------------------------------------------- 探测服务
probe_direct() {  # $1=ip  $2=输出文件；服务不通返回非 0（拿不到 GPU/KV，只能拿 HTTP 层）
  local ip="$1" out="$2" code ver
  code="$(curl -sS -m 6 -o /tmp/api_models.$$ -w '%{http_code}' "http://$ip:$PORT/v1/models" 2>/dev/null)" || code=000
  [[ "$code" == "200" ]] || { rm -f /tmp/api_models.$$; return 1; }
  ver="$(curl -sS -m 5 "http://$ip:$PORT/version" 2>/dev/null || true)"
  {
    printf '@@MODELS@@\n'; cat /tmp/api_models.$$; printf '\n'
    printf '@@VERSION@@\n%s\n' "$ver"
    printf '@@HEALTH@@\n200\n'
    printf '@@END@@\n'
  } > "$out"
  rm -f /tmp/api_models.$$
  return 0
}

probe_ssh() {  # $1=ip  $2=输出文件
  local ip="$1" out="$2" remote
  remote="$(cat <<EOF
B=http://127.0.0.1:$PORT
echo '@@MODELS@@'
curl -sS -m 10 "\$B/v1/models" 2>/dev/null || echo '{}'
echo
echo '@@VERSION@@'
curl -sS -m 5 "\$B/version" 2>/dev/null || true
echo
echo '@@HEALTH@@'
curl -s -o /dev/null -w '%{http_code}' -m 5 "\$B/health" 2>/dev/null || echo 000
echo
echo '@@GPU@@'
nvidia-smi --query-gpu=name,memory.total,memory.used --format=csv,noheader 2>/dev/null | head -1 || true
echo '@@KV@@'
grep -ho 'GPU KV cache size: [0-9,]* tokens' /data/logs/*.log 2>/dev/null | tail -1 || true
echo '@@SERVED@@'
grep -ho 'Starting vLLM [0-9.]*' /data/logs/*.log /root/*.log 2>/dev/null | tail -1 || true
echo '@@END@@'
EOF
)"
  printf '%s\n' "$remote" | ssh -i "$KEY_PATH" "${SSH_OPTS[@]}" "root@$ip" 'bash -s' > "$out" 2>/dev/null || return 1
  grep -q '@@END@@' "$out" || return 1
  # 服务没起来时 MODELS 段会是 {}
  grep -q '"data"' "$out" || return 1
  return 0
}

# 先走 SSH（能额外拿到 GPU 显存、KV 池 token 数、vLLM 版本），不通再退回直连 HTTP
probe_any() {  # $1=ip  $2=out；成功时把方式打到 stdout
  if probe_ssh "$1" "$2"; then printf 'ssh'; return 0; fi
  if probe_direct "$1" "$2"; then printf 'direct'; return 0; fi
  return 1
}

write_snapshot() {  # $1=ip  $2=probe 文件  $3=instance json（可空）  $4=status
  local ip="$1" probe="$2" instf="$3" status="$4" auth="none" keyenv=""
  [[ -n "${VLLM_API_KEY:-}" ]] && { auth="bearer"; keyenv="VLLM_API_KEY"; }
  # 从 secrets/gpu.env 里读不到 VLLM_API_KEY 时，等价于服务端未开鉴权
  "$PY" "$PYHELPER" write \
      --config-dir "$CONFIG_DIR" --ip "$ip" --port "$PORT" \
      --probe "$probe" --instance "$instf" \
      --instance-id "$IID" --status "$status" --region "$REGION" \
      --auth "$auth" --api-key-env "$keyenv"
}

mark_offline() {  # $1=ip  $2=reason  [$3=note]
  "$PY" "$PYHELPER" offline --config-dir "$CONFIG_DIR" --ip "$1" --reason "$2" ${3:+--note "$3"}
}

# ------------------------------------------------------------------ 命令
case "$CMD" in
  status)  MODE=list ;;
  sync)    MODE=sync ;;
  fetch)   MODE=fetch ;;
  offline) MODE=offline ;;
  sweep)   MODE=sweep ;;
  *) die "未知命令：$CMD（sync | fetch | offline | sweep | status）" ;;
esac

IID="${GPU_INSTANCE_ID:-$(get_state GPU_INSTANCE_ID)}"
IP_HINT="${GPU_PUBLIC_ADDR:-$(get_state GPU_PUBLIC_ADDR)}"

# offline / status 不需要云权限
if [[ "$MODE" == "offline" ]]; then
  [[ -n "${2:-}" ]] && IP_HINT="${2:-}"
  [[ -n "$IP_HINT" ]] || die "不知道 IP（用 GPU_PUBLIC_ADDR 或第二个参数指定）"
  if R="$(mark_offline "$IP_HINT" manual "手工执行 offline")"; then
    [[ -n "$R" ]] && ok "已改名：$(basename "$R")" || warn "已是 offline，无需处理"
  else
    die "改名失败（$IP_HINT 下没有 active 快照？）"
  fi
  exit 0
fi

load_aliyun_credentials >/dev/null 2>&1 || true
ALIYUN_BIN="$(resolve_cli)" || ALIYUN_BIN=""
[[ -n "$ALIYUN_BIN" ]] && { ensure_cli_profile || warn "生成 CLI profile 失败"; }

TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
INST="$TMPD/instance.json"; PROBE="$TMPD/probe.txt"

# status：只看，不动任何文件
if [[ "$MODE" == "list" ]]; then
  step "本地快照（$CONFIG_DIR）"
  "$PY" "$PYHELPER" list --config-dir "$CONFIG_DIR"
  if [[ -n "$IID" && -n "$ALIYUN_BIN" ]]; then
    step "云端实例 $IID"
    if describe_instance "$IID" "$INST"; then
      echo "  状态 : $(inst_field Status "$INST")"
      echo "  规格 : $(inst_field InstanceType "$INST") @ $(inst_field ZoneId "$INST")"
      echo "  名称 : $(inst_field InstanceName "$INST")"
    else
      echo "  状态 : 实例已不存在（已销毁）"
    fi
  else
    warn "没有 GPU_INSTANCE_ID 或没有 CLI，跳过云端查询"
  fi
  exit 0
fi

[[ -n "$ALIYUN_BIN" ]] || die "没找到 aliyun CLI（.tools/aliyun/aliyun.exe）"
[[ -n "${ALIBABA_CLOUD_ACCESS_KEY_ID:-}" ]] || die "没读到 AccessKey（secrets/access-token.env）"

if [[ "$MODE" == "fetch" ]]; then
  DEST_IP="${IP_HINT:-}"
  [[ -n "$DEST_IP" ]] || die "不知道 IP（secrets/gpu.env 里没有 GPU_PUBLIC_ADDR）"
  step "抓取 http://$DEST_IP:$PORT"
  if HOW="$(probe_any "$DEST_IP" "$PROBE")"; then
    ok "抓取成功（$HOW）"
  else
    die "两种方式都抓不到（服务没起 / SSH 不通）"
  fi
  R="$(write_snapshot "$DEST_IP" "$PROBE" "" "")" || die "写快照失败"
  ok "已写入 $(basename "$R")"
  exit 0
fi

[[ -n "$IID" ]] || die "不知道实例 ID（secrets/gpu.env 里没有 GPU_INSTANCE_ID）"

if describe_instance "$IID" "$INST"; then
  STATUS="$(inst_field Status "$INST")"
  CLOUD_IP="$(grep -o '"IpAddress": *\[[^]]*\]' "$INST" | grep -o '[0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}' | head -1)"
  IP="${CLOUD_IP:-$IP_HINT}"
else
  STATUS="Destroyed"
  IP="$IP_HINT"
fi

step "实例 $IID：$STATUS"
[[ -n "$IP" ]] && echo "  公网 : $IP" || warn "拿不到公网 IP"

case "$STATUS" in
  Running)
    if [[ -z "$IP" ]]; then
      warn "实例在跑但没有公网 IP，跳过抓取"
    else
      set_state GPU_PUBLIC_ADDR "$IP"
      if HOW="$(probe_any "$IP" "$PROBE")"; then
        ok "抓取成功（$HOW）"
      else
        warn "实例 Running 但服务抓不到（vLLM 没起？）—— 仍按 active 记录，reachable=false"
        : > "$PROBE"
      fi
      R="$(write_snapshot "$IP" "$PROBE" "$INST" "$STATUS")" || die "写快照失败"
      ok "已写入 $(basename "$R")"
    fi
    ;;
  Stopped|Stopping|Destroyed|"")
    if [[ -n "$IP" ]]; then
      reason="stopped"; [[ "$STATUS" == "Destroyed" ]] && reason="destroyed"
      if R="$(mark_offline "$IP" "$reason" "实例状态=$STATUS")"; then
        [[ -n "$R" ]] && ok "已改名 $(basename "$R")" || warn "$IP 已是 offline"
      else
        warn "没有 $IP 对应的 active 快照，跳过"
      fi
    else
      warn "不知道 IP，跳过改名"
    fi
    ;;
  *)
    warn "实例状态 $STATUS（中间态），本次不改名，稍后重跑 sync"
    ;;
esac

# 收尾：把目录里其它已失效的 active 快照也转 offline
if [[ "$MODE" == "sync" || "$MODE" == "sweep" ]]; then
  step "清扫其它 active 快照"
  while IFS=$'\t' read -r sip siid; do
    [[ -n "$sip" ]] || continue
    [[ "$sip" == "$IP" && "$STATUS" == "Running" ]] && continue
    if [[ -z "$siid" ]]; then
      R="$(mark_offline "$sip" manual "快照里没有实例 ID")" && [[ -n "$R" ]] && ok "$sip → offline（无实例 ID）"
      continue
    fi
    if describe_instance "$siid" "$TMPD/other.json"; then
      ost="$(inst_field Status "$TMPD/other.json")"
      if [[ "$ost" != "Running" ]]; then
        R="$(mark_offline "$sip" stopped "实例状态=$ost")" && [[ -n "$R" ]] && ok "$sip → offline（$siid $ost）"
      fi
    else
      R="$(mark_offline "$sip" destroyed "实例 $siid 已不存在")" && [[ -n "$R" ]] && ok "$sip → offline（$siid 已销毁）"
    fi
  done < <("$PY" "$PYHELPER" ips --config-dir "$CONFIG_DIR")
fi

step "当前快照"
"$PY" "$PYHELPER" list --config-dir "$CONFIG_DIR"