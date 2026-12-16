#!/usr/bin/env bash
# ============================================================
# 05 层子步骤 03：启动实例并等它真正可用
#
# 顺序：StartInstance → 轮询 Running → 复查公网 IP（变了就同步 01 plan / gpu.env，
# 否则 03 层代理会指向旧 IP）→ 等 SSH 通 → 探测 8000 /health。
#
# 只负责「把机器恢复成能连、能看」，不重装环境、不起 vLLM：
# 服务没起来时给命令（02 层 --with-model 或远端 03_serve.sh），把选择权留给人。
# 幂等：已经 Running 只做复查；实例不存在则提示 01 重建。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

SERVICE_PORT="${ALIYUN_API_PORT:-8000}"
SSH_TRIES="${SSH_TRIES:-18}"

pf_sec "3. 启动实例"

if [[ "$CLOUD_READY" != "1" ]]; then
  pf_fail "云侧不可用（aliyun CLI / 凭据 / profile）"
  inst_finish 05_03 "03_start_instance" "启动实例"
  exit 1
fi
if [[ -z "$INST_IID" ]]; then
  pf_fail "没有实例 ID —— 实例可能已销毁，用 01_create_instance.sh 重建"
  inst_finish 05_03 "03_start_instance" "启动实例"
  exit 1
fi

inst_require_not_busy || { inst_finish 05_03 "03_start_instance" "启动实例"; exit 1; }

STATUS="$(inst_status)"
pf_line "目标：$INST_IID（$INST_REGION）当前状态：${STATUS:-查不到}"
if [[ -z "$STATUS" ]]; then
  pf_fail "实例不存在 —— 先 bash scripts/01_create_instance.sh"
  inst_finish 05_03 "03_start_instance" "启动实例"
  exit 1
fi

if [[ "$STATUS" == "Running" ]]; then
  pf_ok "已经是 Running，跳过 StartInstance（只做 IP / SSH / 服务复查）"
else
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "StartInstance $INST_IID"
    _dry_note "轮询状态直到 Running（最多 300s）"
  fi
  inst_confirm "启动实例 $INST_IID（开始按秒计费）" || {
    pf_line "已取消，未做任何变更"
    inst_finish 05_03 "03_start_instance" "启动实例"
    exit 0
  }
  if [[ "$DRY_RUN" != "1" ]]; then
    if az ecs StartInstance --RegionId "$INST_REGION" --InstanceId "$INST_IID" >/dev/null 2>&1; then
      pf_ok "StartInstance 已受理"
    else
      pf_fail "StartInstance 失败（抢占式实例被回收后可能已不存在，走 01 重建）"
      inst_finish 05_03 "03_start_instance" "启动实例"
      exit 1
    fi
    if inst_wait_status Running 60 5; then
      pf_ok "实例已 Running"
    else
      pf_fail "300s 内没到 Running —— 稍后重跑本步骤复查"
      inst_finish 05_03 "03_start_instance" "启动实例"
      exit 1
    fi
  fi
fi

# ---- 公网 IP：停机再启动可能换 IP，必须同步回本地记录 ----
pf_sec "3b. 公网 IP 与本地记录"
CUR_IP="$(inst_public_ip)"
OLD_IP="$(state_get "$INST_PLAN_FILE" PLAN_PUBLIC_IP)"
[[ -n "$OLD_IP" ]] || OLD_IP="$(state_get "$INST_GPU_ENV" GPU_PUBLIC_ADDR)"

if [[ "$DRY_RUN" == "1" ]]; then
  pf_line "演练：复查 IP 并在变化时同步 PLAN_PUBLIC_IP / GPU_PUBLIC_ADDR"
elif [[ -z "$CUR_IP" ]]; then
  pf_warn "启动后仍没有公网 IP —— 需要 EIP 或 NAT 公网 IP"
  pf_line "补公网入口：bash scripts/local/aliyun/20_gpu_access.sh $INST_IID up"
elif [[ "$CUR_IP" == "$OLD_IP" ]]; then
  pf_ok "公网 IP 未变：$CUR_IP"
else
  pf_warn "公网 IP 变了：${OLD_IP:-<空>} → $CUR_IP，同步本地记录"
  inst_state_set "$INST_PLAN_FILE" PLAN_PUBLIC_IP "$CUR_IP"
  inst_state_set "$INST_ENV_FILE" ALIYUN_PUBLIC_IP "$CUR_IP"
  inst_state_set "$INST_GPU_ENV" GPU_PUBLIC_ADDR "$CUR_IP"
  pf_warn "03 层的 API 快照还是旧 IP —— 同步：bash scripts/03_manual_test.sh --snapshot-cmd sync"
fi

# ---- SSH 就绪 ----
pf_sec "3c. SSH 就绪"
if [[ "$DRY_RUN" == "1" ]]; then
  pf_line "演练：不实际 SSH"
else
  SSH_OK=0
  for i in $(seq 1 "$SSH_TRIES"); do
    if rssh_check; then SSH_OK=1; break; fi
    printf '\r  已尝试 %d/%d 次…' "$i" "$SSH_TRIES"
    sleep 10
  done
  echo
  if [[ "$SSH_OK" == "1" ]]; then
    pf_ok "SSH 可登录：$SSH_TARGET"
  else
    pf_warn "SSH 还连不上 —— 常见原因：安全组 22 来源 IP 变了 / 实例刚起 cloud-init 未完成"
    pf_line "重放安全组来源：bash scripts/local/aliyun/20_gpu_access.sh $INST_IID up"
  fi
fi

# ---- 服务探测（只探测，不重启）----
pf_sec "3d. 服务状态"
if [[ "$DRY_RUN" == "1" ]]; then
  pf_line "演练：不探测远端服务"
elif [[ "${SSH_OK:-0}" != "1" ]]; then
  pf_line "SSH 不通，跳过服务探测"
else
  SVC="$(rssh_capture "curl -sf --max-time 5 http://127.0.0.1:${SERVICE_PORT}/health >/dev/null && echo UP || (curl -skf --max-time 5 https://127.0.0.1:${SERVICE_PORT}/health >/dev/null && echo UP || echo DOWN)")" || SVC=""
  if [[ "$SVC" == "UP" ]]; then
    pf_ok "vLLM 已在 $SERVICE_PORT 上响应 /health"
  else
    pf_warn "服务未就绪（重启后不会自动起，除非装了 systemd 自启）"
    pf_line "手工起：ssh 上去 cd $REMOTE_DIR && bash scripts/server/03_serve.sh awq"
    pf_line "或走 02 层：bash scripts/02_setup_remote.sh --with-model"
  fi
fi

inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_ACTION "start"
inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_AT "$(date -Is)"
inst_state_set "$INST_STATE_FILE" MAINTAIN_INSTANCE_ID "$INST_IID"
inst_state_set "$INST_PLAN_FILE" PLAN_EXIST_STATUS "Running"

pf_line "下一步：bash scripts/03_manual_test.sh --proxy-cmd start --snapshot-cmd sync"
inst_finish 05_03 "03_start_instance" "启动实例"
