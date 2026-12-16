#!/usr/bin/env bash
# ============================================================
# 给「已存在的」GPU 实例配上可 SSH 的入口（EIP + 安全组放行 + 绑定本项目密钥对）
#
# 背景：实例是在控制台/其他途径建的，没公网 IP、用的是别的密钥对（gpu-test），
#       而我们手上只有 qwen4-20261212 的私钥（~/.ssh/aliyun_qwen4）。
#       云助手这条路的 CreateCommand 在本机 CLI（3.0.20，Windows）上会把
#       CommandContent 编码搞坏（存进去是乱码 → Exec format error），所以改走 SSH。
#
# 用法：
#   bash scripts/local/aliyun/20_gpu_access.sh            # 建 EIP + 放行 + 绑密钥
#   bash scripts/local/aliyun/20_gpu_access.sh status
#   bash scripts/local/aliyun/20_gpu_access.sh down       # 解绑释放 EIP（实例保留）
#
# 幂等：已存在的 EIP / 已有放行规则 / 已绑定密钥对都会跳过。
# ============================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=../../_lib/common.sh
source "$ROOT/scripts/_lib/common.sh"

STATE="$ROOT/secrets/gpu.env"
KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"
KEY_PATH="${KEY_PATH/#\~/$HOME}"
KEYPAIR="${ALIYUN_KEY_PAIR_NAME:-}"

log()  { printf '\033[1;36m[gpu]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[gpu] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

load_aliyun_credentials >/dev/null 2>&1 || die "没读到 AccessKey"
ALIYUN_BIN="$(resolve_cli)" || die "没找到 aliyun CLI"
ensure_cli_profile || die "生成 CLI profile 失败"
REGION="${ALIYUN_REGION:-cn-hangzhou}"

get_state() { [[ -f "$STATE" ]] && grep -E "^$1=" "$STATE" | tail -1 | cut -d= -f2- || true; }
set_state() {
  touch "$STATE"; chmod 600 "$STATE"
  if grep -qE "^$1=" "$STATE"; then
    sed -i "s|^$1=.*|$1=$2|" "$STATE"
  else
    printf '%s=%s\n' "$1" "$2" >> "$STATE"
  fi
}
jget() { grep -o "\"$2\": *\"[^\"]*\"" <<<"$1" | head -1 | sed 's/.*: *"\(.*\)"$/\1/'; }

IID="${1:-$(get_state GPU_INSTANCE_ID)}"
CMD="${2:-up}"
[[ "$CMD" == "status" || "$CMD" == "down" ]] || true
if [[ "${1:-}" == "status" || "${1:-}" == "down" ]]; then CMD="$1"; IID="$(get_state GPU_INSTANCE_ID)"; fi
[[ -n "$IID" ]] || die "不知道实例 ID，先 export 或写进 $STATE：GPU_INSTANCE_ID=i-xxx"

# ---------------------------------------------------------------- 实例信息
inst_json() {
  ali ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$IID\"]" 2>&1
}
J="$(inst_json)"
[[ "$(jget "$J" InstanceId)" == "$IID" ]] || { echo "$J" >&2; die "查不到实例 $IID"; }
INST_NAME="$(jget "$J" InstanceName)"
INST_TYPE="$(jget "$J" InstanceType)"
ZONE="$(jget "$J" ZoneId)"
VSW="$(grep -o '"VSwitchId": *"[^"]*"' <<<"$J" | head -1 | sed 's/.*"\(vsw-[^"]*\)"/\1/')"
SGS="$(grep -o '"sg-[a-z0-9]*"' <<<"$J" | sort -u | tr '\n' ' ')"
set_state GPU_INSTANCE_ID "$IID"; set_state GPU_INSTANCE_NAME "$INST_NAME"
set_state GPU_INSTANCE_TYPE "$INST_TYPE"; set_state GPU_ZONE "$ZONE"
set_state GPU_VSWITCH_ID "$VSW"; set_state GPU_SECURITY_GROUPS "$SGS"

case "$CMD" in
status)
  step "实例 $IID"
  echo "  名称 : $INST_NAME"
  echo "  规格 : $INST_TYPE @ $ZONE"
  echo "  状态 : $(jget "$J" Status)"
  echo "  私网 : $(grep -o '"PrimaryIpAddress": *"[0-9.]*"' <<<"$J" | head -1 | sed 's/.*"\([0-9.]*\)"/\1/')"
  echo "  安全组: $SGS"
  AID="$(get_state GPU_EIP_ALLOC)"; ADDR="$(get_state GPU_EIP_ADDR)"
  if [[ -n "$AID" ]]; then echo "  EIP  : ${ADDR:-?}（$AID）"; else echo "  EIP  : 无"; fi
  echo "  状态文件: $STATE"
  exit 0 ;;

down)
  step "解绑并释放 EIP"
  AID="$(get_state GPU_EIP_ALLOC)"
  if [[ -z "$AID" ]]; then ok "没有待释放的 EIP"; exit 0; fi
  ali vpc UnassociateEipAddress --RegionId "$REGION" --AllocationId "$AID" \
      --InstanceId "$IID" --InstanceType EcsInstance >/dev/null 2>&1 || true
  if E="$(ali vpc ReleaseEipAddress --RegionId "$REGION" --AllocationId "$AID" 2>&1)"; then
    ok "EIP 已释放"
  else
    warn "释放失败：$(printf '%s' "$E" | tr '\n' ' ' | cut -c1-140)"
  fi
  set_state GPU_EIP_ALLOC ""; set_state GPU_EIP_ADDR ""
  exit 0 ;;
esac

# ---------------------------------------------------------------- 1. 公网入口
step "1. 公网入口"
# 注意：控制台勾了「分配公网 IPv4」的实例拿到的是 NAT 公网 IP（不是 EIP），
# 这种实例**不能再绑 EIP**（报 EIP_CAN_NOT_ASSOCIATE_WITH_PUBLIC_IP），
# 所以先看实例自己有没有公网 IP。
PUB="$(ali ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$IID\"]" 2>/dev/null \
       | python -c 'import sys,json
d=json.load(sys.stdin);i=d["Instances"]["Instance"][0]
pub=i.get("PublicIpAddress",{}).get("IpAddress") or []
print(pub[0] if pub else "")' 2>/dev/null)"
AID="$(get_state GPU_EIP_ALLOC)"; ADDR="$(get_state GPU_EIP_ADDR)"
if [[ -n "$PUB" ]]; then
  ADDR="$PUB"
  ok "实例自带公网 IP（NAT 公网 IP，不占 EIP）：$ADDR"
  if [[ -n "$AID" ]]; then
    ali vpc ReleaseEipAddress --RegionId "$REGION" --AllocationId "$AID" >/dev/null 2>&1 || true
    set_state GPU_EIP_ALLOC ""; set_state GPU_EIP_ADDR ""
    ok "顺手释放了之前多申请的 EIP"
  fi
  set_state GPU_PUBLIC_ADDR "$ADDR"
elif [[ -z "$AID" ]]; then
  log "  实例没有公网 IP，申请 EIP（按流量计费，200Mbps）"
  R="$(ali vpc AllocateEipAddress --RegionId "$REGION" --InternetChargeType PayByTraffic \
        --Bandwidth 200 --ISP BGP 2>&1)" || { echo "$R" >&2; die "AllocateEipAddress 失败（缺 vpc:AllocateEipAddress？）"; }
  AID="$(jget "$R" AllocationId)"; ADDR="$(jget "$R" EipAddress)"
  [[ -n "$AID" ]] || { echo "$R" >&2; die "拿不到 AllocationId"; }
  set_state GPU_EIP_ALLOC "$AID"; set_state GPU_EIP_ADDR "$ADDR"
  ok "EIP $ADDR（$AID）"
  R="$(ali vpc AssociateEipAddress --RegionId "$REGION" --AllocationId "$AID" \
        --InstanceId "$IID" --InstanceType EcsInstance 2>&1)" \
    || { echo "$R" >&2; die "AssociateEipAddress 失败"; }
  ok "已绑定 $ADDR → $IID"
  set_state GPU_PUBLIC_ADDR "$ADDR"
else
  ok "复用已有 EIP ${ADDR}（$AID）"
  set_state GPU_PUBLIC_ADDR "$ADDR"
fi

# ---------------------------------------------------------------- 3. 安全组放行 22
step "3. 安全组放行 22（只放当前出口 IP）"
MYIP="$(curl -s --max-time 8 https://api.ipify.org || true)"
if [[ -z "$MYIP" ]]; then
  warn "拿不到自己的出口 IP，放行 0.0.0.0/0（不安全，建议之后收紧）"; MYIP="0.0.0.0/0"
fi
[[ "$MYIP" == *"/"* ]] || MYIP="$MYIP/32"
ok "出口 IP：$MYIP"
for sg in $SGS; do
  R="$(ali ecs AuthorizeSecurityGroup --RegionId "$REGION" --SecurityGroupId "$sg" \
        --IpProtocol tcp --PortRange 22/22 --SourceCidrIp "$MYIP" 2>&1)" || true
  if grep -q "RequestId" <<<"$R"; then
    ok "$sg 已放行 22 ← $MYIP"
  elif grep -qi "InvalidPermission.Duplicate" <<<"$R"; then
    ok "$sg 规则已存在"
  else
    warn "$sg 放行失败：$(printf '%s' "$R" | tr '\n' ' ' | cut -c1-120)"
  fi
done

# ---------------------------------------------------------------- 4. 绑定本项目密钥对
step "4. 绑定密钥对"
KP="${KEYPAIR:-qwen4-20261212}"
if [[ ! -f "$KEY_PATH" ]]; then
  warn "本地私钥不存在：$KEY_PATH —— 跳过绑定（之后无法 SSH）"
else
  R="$(ali ecs AttachKeyPair --RegionId "$REGION" --KeyPairName "$KP" \
        --InstanceIds "[\"$IID\"]" 2>&1)" || true
  if grep -q "RequestId" <<<"$R"; then
    ok "已绑定 $KP（生效可能需要重启实例）"
  else
    warn "绑定失败：$(printf '%s' "$R" | tr '\n' ' ' | cut -c1-160)"
  fi
fi

# ---------------------------------------------------------------- 5. 连通性
step "5. SSH 连通性"
for i in 1 2 3; do
  if ssh -i "$KEY_PATH" -o BatchMode=yes -o StrictHostKeyChecking=no \
         -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 root@"$ADDR" 'echo ok' 2>/dev/null | grep -q ok; then
    ok "SSH 通了：root@$ADDR"
    set_state GPU_EIP_ADDR "$ADDR"
    exit 0
  fi
  sleep 3
done
warn "暂时连不上（密钥对可能要重启才生效）"
echo "  下一步："
echo "    ali ecs RebootInstance  或  bash scripts/local/aliyun/20_gpu_access.sh 再跑一次"
echo "    ssh -i $KEY_PATH root@$ADDR"