#!/usr/bin/env bash
# ============================================================
# 02 层公共库：远端/本地操作的统一封装 + dry-run 演练支持
#
# 设计要点：
#   - 所有「有副作用」的动作（ssh / scp / 本地脚本 / 写文件）都走这里的函数。
#   - DRY_RUN=1 时函数只打印「将执行什么」，返回 0，不产生任何实际改动。
#     这样没有真实机器时也能把 8 个子步骤完整演练一遍，检查流程编排是否正确。
#   - 真跑（DRY_RUN=0）时才实际调用 ssh/scp/本地命令。
#
# 依赖：common.sh（load_env_file/pick_python）、preflight.sh（pf_* 日志）、state.sh
# 调用方需先 export：ROOT ENV_FILE GPU_ENV ENDPOINTS_FILE PLAN_FILE FRAGMENT_DIR DRY_RUN
# ============================================================

source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"
source "$ROOT/scripts/_lib/state.sh"

ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
GPU_ENV="${GPU_ENV:-$ROOT/secrets/gpu.env}"
PLAN_FILE="${PLAN_FILE:-$ROOT/results/01-plan.env}"
ENDPOINTS_FILE="${ENDPOINTS_FILE:-$ROOT/secrets/endpoints.env}"
DRY_RUN="${DRY_RUN:-0}"
REMOTE_DIR="${REMOTE_DIR:-/root/qwen4-test}"
REMOTE_CERT_DIR="${REMOTE_CERT_DIR:-/data/certs}"
CERT_DIR="${CERT_DIR:-$ROOT/secrets/certs}"

# ---------------------------------------------------------------- 目标解析
# 以 01 层决策为准，避免误用 secrets 里残留的旧 IP：
#   1) --ip 显式覆盖（手工接入已有实例）
#   2) 01 层 plan 确认「实例已存在」时的 PLAN_PUBLIC_IP
#   3) 仅当 01 层 plan 不存在时，才允许从 secrets 兜底（标注「未验证」）
#   4) 01 层明确判定没有可用实例时，目标视为空，绝不 fallback 到残留 IP
remote_init() {
  load_env_file "$ENV_FILE"
  [[ -f "$GPU_ENV" ]] && load_env_file "$GPU_ENV"
  [[ -f "$ENDPOINTS_FILE" ]] && load_env_file "$ENDPOINTS_FILE"

  PLAN_NEED_CREATE="$(state_get "$PLAN_FILE" PLAN_NEED_CREATE)"
  PLAN_IID="$(state_get "$PLAN_FILE" PLAN_INSTANCE_ID)"
  PLAN_IP="$(state_get "$PLAN_FILE" PLAN_PUBLIC_IP)"
  STALE_IP="${ALIYUN_PUBLIC_IP:-}"
  [[ -n "$STALE_IP" ]] || STALE_IP="$(state_get "$GPU_ENV" GPU_PUBLIC_ADDR)"

  TARGET_IP=""; TARGET_IP_SOURCE="无"; TARGET_CONFIRMED=0
  if [[ -n "${IP_OVERRIDE:-}" ]]; then
    TARGET_IP="$IP_OVERRIDE"
    TARGET_IP_SOURCE="--ip 显式指定"
    TARGET_CONFIRMED=1
  elif [[ -f "$PLAN_FILE" && -n "$PLAN_IP" && ( "$PLAN_NEED_CREATE" != "1" || -n "$PLAN_IID" ) ]]; then
    TARGET_IP="$PLAN_IP"
    TARGET_IP_SOURCE="01 层 plan（实例已存在）"
    TARGET_CONFIRMED=1
  elif [[ -f "$PLAN_FILE" ]]; then
    TARGET_IP_SOURCE="01 层判定没有可用实例（不使用 secrets 残留 IP）"
  elif [[ -n "$STALE_IP" ]]; then
    TARGET_IP="$STALE_IP"
    TARGET_IP_SOURCE="secrets 兜底（未跑 01 层，未验证实例是否存在）"
    TARGET_CONFIRMED=0
  fi

  KEY_PATH="${ALIYUN_SSH_KEY_PATH:-$HOME/.ssh/aliyun_qwen4}"
  KEY_PATH="${KEY_PATH/#\~/$HOME}"
  SSH_TARGET="root@${TARGET_IP:-<未创建实例>}"

  # ServerAlive*：装环境 / 拉 42.6GB 权重会长时间占用单条 SSH 连接，
  # 中间 NAT 设备可能在静默期把它掐掉；每 30s 探一次，最多容忍 20 次。
  SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes
            -o ServerAliveInterval=30 -o ServerAliveCountMax=20)
  [[ -f "$KEY_PATH" ]] && SSH_OPTS+=(-i "$KEY_PATH")

  export TARGET_IP TARGET_IP_SOURCE TARGET_CONFIRMED STALE_IP PLAN_NEED_CREATE PLAN_IID
  export KEY_PATH SSH_TARGET REMOTE_DIR REMOTE_CERT_DIR CERT_DIR
  export ENV_FILE GPU_ENV PLAN_FILE ENDPOINTS_FILE DRY_RUN
}

# 演练模式下打印「将执行的命令」，不真的执行
_dry_note() {
  pf_line "演练：$1"
}

# 远端执行任意命令（字符串），返回 ssh 的退出码；演练时返回 0
rssh() {
  local cmd="$1"
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "ssh $SSH_TARGET '$cmd'"
    return 0
  fi
  MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$cmd"
}

# 远端执行并捕获输出（用于读取远端状态判断幂等）；演练时返回空
rssh_capture() {
  local cmd="$1"
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "读取远端：ssh $SSH_TARGET '$cmd'"
    printf ''
    return 0
  fi
  MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$cmd" 2>/dev/null
}

# 远端是否可连（演练时恒为「不可连」，避免假装成功）
rssh_check() {
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "等待 SSH 免密登录就绪（最多 30 次 × 10s）"
    return 1
  fi
  MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 \
    ssh "${SSH_OPTS[@]}" "$SSH_TARGET" 'echo __ok__' >/dev/null 2>&1
}

# 上传本地文件到远端
rscp() {
  local src="$1" dst="$2"
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "scp $src → $SSH_TARGET:$dst"
    return 0
  fi
  MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 \
    scp -q "${SSH_OPTS[@]}" "$src" "$SSH_TARGET:$dst"
}

# 同步整个项目到远端（rsync 优先，缺失时 tar over ssh）
rsync_project() {
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "同步项目 → $SSH_TARGET:$REMOTE_DIR/"
    _dry_note "  rsync -avz（排除 secrets/.git/results/runs/__pycache__/*.pyc/.tools）"
    _dry_note "  本机无 rsync 时降级为 tar over ssh"
    return 0
  fi
  local excludes=(--exclude=secrets --exclude=.git --exclude=results --exclude=runs
                  --exclude=__pycache__ --exclude='*.pyc' --exclude=.tools)
  if command -v rsync >/dev/null 2>&1; then
    MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 \
      rsync -avz "${excludes[@]}" "$ROOT/" "$SSH_TARGET:$REMOTE_DIR/"
  else
    pf_warn "本机没有 rsync，改用 tar over ssh"
    ( cd "$ROOT" && tar -cf - "${excludes[@]/--exclude=/--exclude=}" . ) \
      | MSYS2_ARG_CONV_EXCL="*" MSYS_NO_PATHCONV=1 \
        ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "mkdir -p '$REMOTE_DIR' && tar -xf - -C '$REMOTE_DIR'"
  fi
}

# 执行本地命令/脚本（参数数组），演练时只打印
run_local() {
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "本地执行：$*"
    return 0
  fi
  "$@"
}

# 写状态文件（演练时不写）
state_write() {
  local file="$1" key="$2" val="$3"
  if [[ "$DRY_RUN" == "1" ]]; then
    _dry_note "写状态：$file 中 $key=<值已隐藏>"
    return 0
  fi
  state_set "$file" "$key" "$val"
}

# 子步骤统一收尾：写 JSON 片段 + 打印小节汇总
step_finish() {
  local num="$1" name="$2" label="$3"
  if [[ -n "${FRAGMENT_DIR:-}" ]]; then
    pf_write_fragment "$FRAGMENT_DIR/02_${num}.json" "$name"
  fi
  pf_summary "$label"
}
