#!/usr/bin/env bash
# ============================================================
# 从 OSS 直读权重起 vLLM（本机不落 43G 权重，系统盘可以很小）
#
# 前置（一次性）：
#   uv pip install --python /data/venv/bin/python "runai-model-streamer[s3]"
#
# 用法（AK 只用环境变量传，别写进命令行）：
#   OSS_BUCKET=qwen4-stage-ppj1mjuh \
#   OSS_PREFIX=models/Qwen4-35B-A3B-AWQ-INT4/ \
#   AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... \
#   bash scripts/server/08_serve_from_oss.sh
#
# 由 scripts/local/aliyun/22_serve_from_oss.sh 自动下发凭据并调用。
# ============================================================
set -euo pipefail

VENV_DIR="${VENV_DIR:-/data/venv}"
OSS_BUCKET="${OSS_BUCKET:?需要 OSS_BUCKET}"
OSS_PREFIX="${OSS_PREFIX:?需要 OSS_PREFIX（可以不带结尾斜杠）}"
OSS_PREFIX="${OSS_PREFIX%/}/"
# OSS 的 S3 兼容接口只认虚拟主机风格，且必须显式给 endpoint
export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-https://s3.oss-cn-hangzhou.aliyuncs.com}"
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-cn-hangzhou}"
export AWS_EC2_METADATA_DISABLED=true
export RUNAI_STREAMER_S3_USE_VIRTUAL_ADDRESSING="${RUNAI_STREAMER_S3_USE_VIRTUAL_ADDRESSING:-1}"
export RUNAI_STREAMER_CONCURRENCY="${RUNAI_STREAMER_CONCURRENCY:-16}"
[[ -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" ]] \
  || { echo "缺 AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY（填 OSS 的 AK/SK）" >&2; exit 1; }

log() { printf '\033[1;36m[oss-serve]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[oss-serve] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

"$VENV_DIR/bin/python" - <<'PY' || die "缺 runai_model_streamer / boto3，先 uv pip install \"runai-model-streamer[s3]\""
import importlib, sys
for m in ("runai_model_streamer", "boto3"):
    importlib.import_module(m)
PY

# runai 的 python 侧只在 RUNAI_STREAMER_S3_USE_VIRTUAL_ADDRESSING=0 时显式设 path 风格，
# 其余情况交给 botocore 的 auto —— 而 botocore 对"自定义 endpoint"的 auto 解析结果是 path 风格，
# OSS 会直接回 SecondLevelDomainForbidden。这里补一个 else 分支强制 virtual（幂等）。
patch_runai_virtual_addressing() {
  local f
  f="$(ls -d "$VENV_DIR"/lib/python*/site-packages/runai_model_streamer_s3/files/files.py 2>/dev/null | head -1)"
  [[ -n "$f" ]] || { log "没找到 runai_model_streamer_s3，跳过寻址补丁"; return 0; }
  grep -q "_oss_virtual_addressing_patched" "$f" && { log "寻址补丁已存在"; return 0; }
  "$VENV_DIR/bin/python" - "$f" <<'PY'
import sys
p = sys.argv[1]
src = open(p, encoding="utf-8").read()
needle = ('    if os.getenv("RUNAI_STREAMER_S3_USE_VIRTUAL_ADDRESSING", "1") == "0":\n'
          '        config_kwargs["s3"] = {"addressing_style": "path"}\n')
add = (needle +
       '    else:  # _oss_virtual_addressing_patched\n'
       '        config_kwargs["s3"] = {"addressing_style": "virtual"}\n')
if needle not in src:
    sys.exit("补丁锚点没找到，runai 版本可能变了")
open(p, "w", encoding="utf-8").write(src.replace(needle, add, 1))
print("patched", p)
PY
}
patch_runai_virtual_addressing
log "runai S3 寻址已对齐 OSS（虚拟主机风格）"

# chat template：s3 模式下模型目录里的小文件不会自动就位，单独备一份
TPL="${CHAT_TEMPLATE:-/data/cache/qwen4_chat_template.jinja}"
if [[ ! -f "$TPL" ]]; then
  mkdir -p "$(dirname "$TPL")"
  LOCAL_TPL="/data/models/Qwen4-35B-A3B-AWQ-INT4/tokenizer-compat/chat_template.jinja"
  if [[ -f "$LOCAL_TPL" ]]; then
    cp "$LOCAL_TPL" "$TPL"; log "chat template 取自本地模型目录"
  else
    "$VENV_DIR/bin/python" - "$OSS_BUCKET" "${OSS_PREFIX}tokenizer-compat/chat_template.jinja" "$TPL" <<'PY'
import sys, boto3
bucket, key, out = sys.argv[1:4]
s3 = boto3.client("s3")
s3.download_file(bucket, key, out)
PY
    log "chat template 从 OSS 下载"
  fi
fi

MODEL_URI="s3://${OSS_BUCKET}/${OSS_PREFIX}"
log "模型源：$MODEL_URI"
exec env MODEL_URI="$MODEL_URI" CHAT_TEMPLATE="$TPL" \
  LOAD_CONCURRENCY="$RUNAI_STREAMER_CONCURRENCY" \
  bash "$(dirname "${BASH_SOURCE[0]}")/03_serve.sh" "${1:-awq}" "${@:2}"