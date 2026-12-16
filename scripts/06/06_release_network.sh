#!/usr/bin/env bash
# ============================================================
# 06 层子步骤 06：释放网络/账号侧资源（按开关）
#
# --release-eip ：解绑并释放 EIP（闲置也收保有费；释放后下次 IP 会变）
# --cleanup     ：删本项目建的 安全组 / 密钥对
#                 （只删 secrets 里记录的那些，账号原有的 VPC/交换机/密钥对不动）
#
# 默认两个都不做：EIP 很便宜，安全组/密钥对免费，留着下次重建更快。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

pf_sec "6. 网络与账号侧资源"

# ---------------------------------------------------------------- EIP
if [[ "${RELEASE_EIP:-0}" == "1" ]]; then
  if [[ -z "$INST_EIP_ALLOC" ]]; then
    pf_warn "记录里没有 EIP AllocationId —— 跳过（可能是 NAT 公网 IP）"
  elif [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "UnassociateEipAddress + ReleaseEipAddress（$INST_EIP_ALLOC）"
  else
    az vpc UnassociateEipAddress --RegionId "$INST_REGION" --AllocationId "$INST_EIP_ALLOC" >/dev/null 2>&1 \
      && pf_ok "EIP 已解绑" || pf_line "解绑返回非 0（实例已删时通常已自动解绑）"
    if OUT="$(az vpc ReleaseEipAddress --RegionId "$INST_REGION" --AllocationId "$INST_EIP_ALLOC" 2>&1)"; then
      pf_ok "EIP 已释放：${INST_EIP_ADDR:-$INST_EIP_ALLOC}"
      inst_state_set "$INST_GPU_ENV" GPU_EIP_ALLOC ""
      inst_state_set "$INST_GPU_ENV" GPU_EIP_ADDR ""
      inst_state_set "$INST_ENV_FILE" ALIYUN_PUBLIC_IP ""
      inst_state_set "$INST_PLAN_FILE" PLAN_PUBLIC_IP ""
    else
      if printf '%s' "$OUT" | grep -qi "NotFound"; then
        pf_ok "EIP 已不存在（幂等）"
      else
        pf_warn "EIP 释放失败 —— 控制台「弹性公网 IP」手动释放（闲置也收费）"
      fi
    fi
  fi
else
  pf_line "EIP ：保留（未给 --release-eip；闲置保有费很低，下次可直接绑定）"
fi

# ---------------------------------------------------------------- 安全组 / 密钥对
if [[ "${CLEANUP:-0}" == "1" ]]; then
  SG="$(state_get "$INST_ENV_FILE" ALIYUN_SECURITY_GROUP_ID)"
  KP="$(state_get "$INST_ENV_FILE" ALIYUN_KEY_PAIR_NAME)"

  if [[ -z "$SG" ]]; then
    pf_line "安全组：secrets 里没有记录，跳过（不动账号原有安全组）"
  elif [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "DeleteSecurityGroup $SG"
  elif az ecs DeleteSecurityGroup --RegionId "$INST_REGION" --SecurityGroupId "$SG" >/dev/null 2>&1; then
    pf_ok "安全组已删：$SG"
    inst_state_set "$INST_ENV_FILE" ALIYUN_SECURITY_GROUP_ID ""
  else
    pf_warn "安全组 $SG 删除失败（可能还有实例/弹性网卡在用）—— 控制台手动删"
  fi

  if [[ -z "$KP" ]]; then
    pf_line "密钥对：secrets 里没有记录，跳过（本地私钥始终保留在本机）"
  elif [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "DeleteKeyPairs $KP"
  elif az ecs DeleteKeyPairs --RegionId "$INST_REGION" --KeyPairNames "[\"$KP\"]" >/dev/null 2>&1; then
    pf_ok "密钥对已删：$KP（本地私钥仍在 $KEY_PATH）"
    inst_state_set "$INST_ENV_FILE" ALIYUN_KEY_PAIR_NAME ""
  else
    pf_warn "密钥对 $KP 删除失败（可能还被别处引用）—— 控制台手动删"
  fi
else
  pf_line "安全组/密钥对：保留（免费；加 --cleanup 才删）"
fi

pf_line "始终不动：VPC、交换机、OSS 桶里的模型文件（模型是重建时最贵的东西）"
inst_finish 06_06 "06_release_network" "网络与账号侧资源"
