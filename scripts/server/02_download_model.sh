#!/usr/bin/env bash
# ============================================================
# Qwen4-35B-A3B 测评 · 模型权重下载
#
# 来源策略（按你的要求：权重优先走阿里云 ModelScope）：
#   1) ModelScope  —— 阿里云自家托管，国内 CDN 快。官方 Qwen 仓库都在上面。
#   2) HF 镜像     —— ModelScope 上没有的社区仓库，退回 hf-mirror.com
#                      （阿里云 ECS 上 huggingface.co 直连是超时的，必须走镜像）
#
# 用法：
#   bash scripts/server/02_download_model.sh awq          # 主配置：AWQ INT4 + FP8 PLE
#   bash scripts/server/02_download_model.sh fp8          # 质量基准：官方 FP8 权重
#   bash scripts/server/02_download_model.sh mxfp4        # 备选：OCP MXFP4
#   bash scripts/server/02_download_model.sh awq-bf16ple  # 对照：AWQ INT4 + BF16 PLE
#   bash scripts/server/02_download_model.sh gguf         # 消费级路线：GGUF
#   bash scripts/server/02_download_model.sh all
#   bash scripts/server/02_download_model.sh pick <repo>   # 只打印「这个仓该走哪个源」
#
# 可选参数：
#   --source modelscope|huggingface|auto   强制下载源（默认 auto = ModelScope 优先）
#   --check                                只查各仓库能不能下，不真下
# ============================================================
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
MODEL_DIR="${MODEL_DIR:-$DATA_DIR/models}"
VENV_DIR="${VENV_DIR:-$DATA_DIR/venv}"
PY="$VENV_DIR/bin/python"

MODELSCOPE_ENDPOINT="${MODELSCOPE_ENDPOINT:-https://www.modelscope.cn}"
HF_ENDPOINT="${HF_ENDPOINT:-https://hf-mirror.com}"
SOURCE_MODE="auto"
SUBCMD=""
REPO_ARG=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source) SOURCE_MODE="$2"; shift 2 ;;
    --check)  SOURCE_MODE="${SOURCE_MODE}-check"; shift ;;
    -h|--help) sed -n '2,27p' "$0"; exit 0 ;;
    *)
      # 第一个非选项参数是子命令，第二个是子命令的仓库名
      if [[ -z "$SUBCMD" ]]; then SUBCMD="$1"; else REPO_ARG="$1"; fi
      shift ;;
  esac
done

export HF_HUB_ENABLE_HF_TRANSFER="${HF_HUB_ENABLE_HF_TRANSFER:-1}"
export MODELSCOPE_CACHE="${MODELSCOPE_CACHE:-$DATA_DIR/.cache/modelscope}"

REPO_QWEN_FP8="Qwen/Qwen4-35B-A3B-FP8"
REPO_AWQ="Brian6145/Qwen4-35B-A3B-AWQ-INT4"
REPO_AWQ_ALT="Ar4ikov/Qwen4-35B-A3B-AWQ-INT4-W4A16-ASYM"
REPO_MXFP4="IteraCompute/Qwen4-35B-A3B-MXFP4"
REPO_GGUF="yasutoshi-lab/Qwen4-35B-A3B-GGUF"

log()  { printf '\033[1;36m[download]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
# 提示信息一律走 stderr —— stdout 只放「结果」，方便脚本/测试直接取用
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[download] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[[ -x "$PY" ]] || warn "venv 还没建好（$PY 不存在）—— 真正下载会失败，先跑 00_bootstrap.sh"
mkdir -p "$MODEL_DIR"

need_venv() {
  [[ -x "$PY" ]] || die "venv 不存在（$PY），先跑 00_bootstrap.sh"
}

need_space() {  # $1=需要的 GiB
  local avail
  avail="$(df -BG "$MODEL_DIR" 2>/dev/null | awk 'NR==2{gsub(/G/,"",$4);print $4}')"
  avail="${avail:-0}"
  if [[ "$avail" -lt "$1" ]]; then
    die "$MODEL_DIR 可用 ${avail}GiB < 需要 ${1}GiB —— 扩容系统盘或挂数据盘"
  fi
}

# ModelScope 上有没有这个仓库
on_modelscope() {
  local repo="$1" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
          "$MODELSCOPE_ENDPOINT/api/v1/models/$repo" 2>/dev/null || echo 000)"
  [[ "$code" == "200" ]]
}

# 决定用哪个源
pick_source() {  # $1=repo  → 打印 modelscope | huggingface
  local repo="$1"
  if [[ "$SOURCE_MODE" == modelscope* ]]; then echo modelscope; return; fi
  if [[ "$SOURCE_MODE" == huggingface* ]]; then echo huggingface; return; fi
  if on_modelscope "$repo"; then echo modelscope; else echo huggingface; fi
}

fetch() {  # $1=repo  $2=local_dir  $3=need_gib  [$4=revision]
  local repo="$1" dest="$2" need="${3:-60}" rev="${4:-}"
  need_venv
  need_space "$need"
  local src; src="$(pick_source "$repo")"
  local start; start=$(date +%s)
  log "拉取 $repo${rev:+(rev=$rev)}"
  log "  来源：$src   →  $dest"
  if [[ "$src" == modelscope ]]; then
    direct_download ms "$repo" "$dest" "${rev:-master}" "$MODELSCOPE_ENDPOINT"
  else
    warn "ModelScope 上没有这个仓库 → 走 HF 镜像（$HF_ENDPOINT）"
    direct_download hf "$repo" "$dest" "${rev:-main}" "$HF_ENDPOINT"
  fi
  patch_config "$dest"
}

# ★ 统一走自写的直连下载器：
#   - ModelScope：modelscope CLI 会把文件请求转给 huggingface_hub，
#     而 HF_ENDPOINT=hf-mirror.com 对没缓存过的大文件会 302 回源 huggingface.co，
#     国内实测只有 2 MB/s；直连 ModelScope CDN 是 11.7 MB/s（快 5 倍多）。
#   - HF 镜像：snapshot_download 同样会回源，直连镜像的 resolve 路径更快；
#     而且镜像的 tree API 带着 LFS sha256，能做逐文件哈希校验。
#   见 scripts/server/_direct_download.py 顶部的说明。
direct_download() {  # $1=provider(ms|hf) $2=repo $3=dest $4=rev $5=base
  local provider="$1" repo="$2" dest="$3" rev="$4" base="$5"
  local dl="$(dirname "${BASH_SOURCE[0]}")/_direct_download.py"
  [[ -f "$dl" ]] || die "找不到直连下载器：$dl"
  # 并发数：实测 hf-mirror 单连接只有 0.2MB/s，16 并发才跑满 ~11.6MB/s
  local workers="${DOWNLOAD_WORKERS:-16}"
  local extra=()
  [[ "$provider" == hf ]] && extra+=(--hash-check)
  if python3 "$dl" --provider "$provider" --base-url "$base" \
        --repo "$repo" --local-dir "$dest" --revision "$rev" \
        --workers "$workers" "${extra[@]}"; then
    ok "下载完成，用时 $(( ($(date +%s)-start)/60 )) 分 $(( ($(date +%s)-start)%60 )) 秒，体积 $(du -sh "$dest" 2>/dev/null | cut -f1)"
    return 0
  fi
  die "直连下载失败：$repo（源 $provider / $base）"
}

# Qwen4 系列的 config.json 里写的是旧架构名（qwen4_moe），
# 而 transformers 5.x / vLLM 0.31+ 只认新名（qwen4_exp）→ 必须改名，否则直接报错。
patch_config() {  # $1=模型目录
  local dir="$1"
  [[ -f "$dir/config.json" ]] || return 0
  local py; py="$(command -v python3 || true)"
  [[ -n "$py" ]] || return 0
  local patcher="$(dirname "${BASH_SOURCE[0]}")/_patch_qwen4_config.py"
  [[ -f "$patcher" ]] || return 0
  log "  修正 config.json 架构名（Qwen4Moe → Qwen4Exp）"
  "$py" "$patcher" "$dir" || warn "config 改名失败 —— vLLM 可能报「架构不支持」"
}

fetch_hf() {  # $1=repo $2=dest [$3=rev] —— 保留给非 safetensors 之类特殊仓库
  local repo="$1" dest="$2" rev="${3:-}"
  need_venv
  local start; start=$(date +%s)
  export HF_ENDPOINT
  "$PY" - <<PYEOF || die "HF 镜像下载失败：$repo"
import os
from huggingface_hub import snapshot_download
kwargs = dict(repo_id="$repo", local_dir="$dest")
if "$rev":
    kwargs["revision"] = "$rev"
print("HF_ENDPOINT =", os.environ.get("HF_ENDPOINT"))
snapshot_download(**kwargs)
PYEOF
  ok "下载完成，用时 $(( ($(date +%s)-start)/60 )) 分 $(( ($(date +%s)-start)%60 )) 秒，体积 $(du -sh "$dest" 2>/dev/null | cut -f1)"
  patch_config "$dest"
}

check_only() {
  log "仓库可用性检查"
  for pair in "官方FP8|$REPO_QWEN_FP8|" "AWQ-INT4|$REPO_AWQ|main" "AWQ-INT4备选|$REPO_AWQ_ALT|main" "MXFP4|$REPO_MXFP4|" "GGUF|$REPO_GGUF|"; do
    local name="${pair%%|*}"
    local rest="${pair#*|}"
    local repo="${rest%%|*}"
    local rev="${rest#*|}"
    local ms="✗" hf="✗"
    on_modelscope "$repo" && ms="✓"
    local code
    if [[ -n "$rev" ]]; then
      code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -L \
              "$HF_ENDPOINT/$repo/resolve/$rev/config.json" 2>/dev/null || echo 000)"
    else
      code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -L \
              "$HF_ENDPOINT/$repo/resolve/main/config.json" 2>/dev/null || echo 000)"
    fi
    [[ "$code" == "200" ]] && hf="✓"
    printf '  %-14s ModelScope=%s  HF镜像=%s  %s%s\n' "$name" "$ms" "$hf" "$repo" "${rev:+@$rev}"
  done
}

case "${SUBCMD:-awq}" in
  pick)
    # 只打印「这个仓库该走哪个源」，不下载 —— 给单元测试和排障用
    repo="${REPO_ARG:-$REPO_AWQ}"
    echo "$(pick_source "$repo")"
    exit 0
    ;;
  awq)
    fetch "$REPO_AWQ" "$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4" 55 "main"
    ;;
  mxfp4)
    fetch "$REPO_MXFP4" "$MODEL_DIR/Qwen4-35B-A3B-MXFP4" 60
    ;;
  fp8)
    fetch "$REPO_QWEN_FP8" "$MODEL_DIR/Qwen4-35B-A3B-FP8" 80
    ;;
  awq-bf16ple)
    fetch "$REPO_AWQ" "$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4-bf16ple" 80 "bf16-ple"
    ;;
  awq-asym)
    fetch "$REPO_AWQ_ALT" "$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4-ASYM" 55 "main"
    ;;
  gguf)
    # 消费级路线：只拉需要的档位，不整仓拉（整仓含所有量化 + BF16）
    export GGUF_DIR="$MODEL_DIR/GGUF"
    mkdir -p "$GGUF_DIR"
    need_space 90
    log "拉取 GGUF（Q4_K_M + IQ4_XS + mmproj + MTP 头）"
    if on_modelscope "$REPO_GGUF"; then
      "$PY" -m modelscope download --model "$REPO_GGUF" --local_dir "$GGUF_DIR" \
        --include "*.gguf" || warn "ModelScope 版 GGUF 取不全"
    else
      export HF_ENDPOINT
      "$PY" - <<'PYEOF' || die "GGUF 下载失败"
import os
from huggingface_hub import snapshot_download
patterns = ["*Q4_K_M*.gguf", "*IQ4_XS*.gguf", "mmproj-*.gguf",
            "mtp-*Q4_K_M*.gguf", "mtp-*Q8_0*.gguf"]
snapshot_download(repo_id="yasutoshi-lab/Qwen4-35B-A3B-GGUF",
                  local_dir=os.environ.get("GGUF_DIR", "/data/models/GGUF"),
                  allow_patterns=patterns)
PYEOF
    fi
    du -sh "$GGUF_DIR"
    ;;
  all)
    fetch "$REPO_QWEN_FP8" "$MODEL_DIR/Qwen4-35B-A3B-FP8" 80
    fetch "$REPO_AWQ" "$MODEL_DIR/Qwen4-35B-A3B-AWQ-INT4" 55 "main"
    ;;
  check)
    check_only
    exit 0
    ;;
  *)
    die "未知参数：$1（可选：awq | fp8 | mxfp4 | awq-bf16ple | awq-asym | gguf | all | check）"
    ;;
esac

log "当前 $MODEL_DIR 内容："
du -sh "$MODEL_DIR"/* 2>/dev/null || true
log "完成。"
