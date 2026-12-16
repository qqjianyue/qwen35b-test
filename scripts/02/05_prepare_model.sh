#!/usr/bin/env bash
# ============================================================
# 02 层子步骤 05：权重准备（默认 OSS 内网中转拉取，幂等）
#
# 按约定：模型获取走 OSS 中转；上传到 OSS 的动作在 01/05（默认不调用，
# 显式 --with-model-to-oss 触发），本步骤只负责「实例上从 OSS 内网拉取」。
# 若远端已有完整权重，直接跳过 —— 不浪费实例启动后的计费时间。
# 受 WITH_MODEL 控制；--model-source download 可回退到 ModelScope/hf-mirror 直下。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/remote.sh"
remote_init

WITH_MODEL="${WITH_MODEL:-0}"
MODEL_SOURCE="${MODEL_SOURCE:-oss}"
SERVE_CONFIG="${SERVE_CONFIG:-awq}"
MODEL_DEST="${MODEL_DEST:-/data/models/Qwen4-35B-A3B-AWQ-INT4}"
OSS_BUCKET="${OSS_BUCKET:-qwen4-stage-ppj1mjuh}"
OSS_PREFIX="${OSS_PREFIX:-models/Qwen4-35B-A3B-AWQ-INT4}"

pf_sec "7. 权重准备（$SERVE_CONFIG）"
if [[ "$WITH_MODEL" != "1" ]]; then
  pf_line "未指定 --with-model，跳过权重准备（默认行为，省计费时间）"
  pf_line "需要时：bash scripts/02_setup_remote.sh --with-model"
  step_finish 05 "05_prepare_model" "权重准备"
  exit 0
fi

pf_line "目标目录：$MODEL_DEST"
pf_line "来源：$MODEL_SOURCE（默认 oss 内网，不计公网流量）"

# ---- 幂等检查：远端已有 config.json 且有权重分片就跳过 ----
CHECK_CMD="test -f '$MODEL_DEST/config.json' && ls '$MODEL_DEST'/*.safetensors >/dev/null 2>&1 && echo READY || echo MISSING"
MODEL_STATE="$(rssh_capture "$CHECK_CMD" | tr -d '\r\n ')"

if [[ "$MODEL_STATE" == "READY" ]]; then
  pf_ok "远端权重已就绪，跳过拉取（幂等，不重复下载）"
  step_finish 05 "05_prepare_model" "权重准备"
  exit 0
fi

if [[ "$DRY_RUN" == "1" ]]; then
  pf_line "演练：查到远端权重缺失，将执行以下动作（不真的下载）"
  if [[ "$MODEL_SOURCE" == "oss" ]]; then
    _dry_note "bash scripts/local/aliyun/21_pull_model.sh $OSS_BUCKET $OSS_PREFIX $MODEL_DEST"
    _dry_note "  内部：scp 07_pull_from_oss.sh + stage-manifest.json + 临时凭据 → 实例"
    _dry_note "  实例上用 ossutil 走内网 endpoint 并发拉取，按清单校验 sha256"
  else
    _dry_note "ssh $SSH_TARGET 'cd $REMOTE_DIR && bash scripts/server/02_download_model.sh $SERVE_CONFIG'"
  fi
  pf_line "演练：不拉取、不写凭据、不产生流量费"
else
  if [[ "$MODEL_SOURCE" == "oss" ]]; then
    pf_line "从 OSS 内网拉取（$OSS_BUCKET/$OSS_PREFIX）"
    if bash "$ROOT/scripts/local/aliyun/21_pull_model.sh" "$OSS_BUCKET" "$OSS_PREFIX" "$MODEL_DEST"; then
      pf_ok "OSS 内网拉取完成并校验"
    else
      pf_fail "OSS 拉取失败 —— 检查 01/05 是否已把权重中转进 OSS、AK 是否有效"
    fi
  else
    pf_line "回退：ModelScope / hf-mirror 直接下载（$SERVE_CONFIG）"
    if rssh "cd '$REMOTE_DIR' && bash scripts/server/02_download_model.sh $SERVE_CONFIG"; then
      pf_ok "权重下载完成"
    else
      pf_fail "权重下载失败"
    fi
  fi
fi

step_finish 05 "05_prepare_model" "权重准备"
