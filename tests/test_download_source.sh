#!/usr/bin/env bash
# ============================================================
# 单元测试 · 权重下载源选择（02_download_model.sh）
#
# 覆盖：
#   1. ModelScope 上有的仓库 → 选 modelscope
#   2. ModelScope 上没有、HF 镜像有的仓库 → 选 huggingface（官方 FP8 在 MS，
#      社区 AWQ 仓实测 404，所以这个分支是主路径，不是边角情况）
#   3. --source modelscope / huggingface 能强制指定
#   4. ModelScope 端点不通 → 退回 huggingface
#   5. check 子命令的可用性表：ModelScope 与 HF 镜像两列分别判定
#
# 用本地桩 HTTP 服务冒充 ModelScope / HF 镜像，全离线，不花钱。
# ============================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/.." && pwd)"
TEST_NAME="下载源选择"
# shellcheck source=./_testlib.sh
source "$TESTS_DIR/_testlib.sh"

trap 't_stop_stub; t_cleanup' EXIT
TEST_TMP="$(mktemp -d 2>/dev/null || mktemp -d -t qwen4dl)"

DOWNLOAD="$ROOT/scripts/server/02_download_model.sh"

REPO_FP8="Qwen/Qwen4-35B-A3B-FP8"
REPO_AWQ="Brian6145/Qwen4-35B-A3B-AWQ-INT4"

PORTFILE="$TEST_TMP/port"
PORT="$(t_start_stub http "$PORTFILE" --ms-known "$REPO_FP8" --hf-known "$REPO_FP8,$REPO_AWQ")"
if [[ -z "$PORT" ]]; then
  t_fail "桩服务没起来"; cat "$PORTFILE.log" 2>/dev/null; t_summary; exit 1
fi
t_ok "桩服务监听 127.0.0.1:$PORT（ModelScope 名单=$REPO_FP8）"

MS="http://127.0.0.1:$PORT"

pick() {  # $1=repo  [$2...=额外参数]
  local repo="$1"; shift
  MODELSCOPE_ENDPOINT="$MS" HF_ENDPOINT="$MS" DATA_DIR="$TEST_TMP/data" \
    bash "$DOWNLOAD" pick "$repo" "$@" 2>/dev/null | tr -d '\r'
}

# ------------------------------------------------------------------ 1/2
t_head "源选择"
t_assert_eq "$(pick "$REPO_FP8")" "modelscope" "ModelScope 上有的仓库 → modelscope"
t_assert_eq "$(pick "$REPO_AWQ")" "huggingface" "ModelScope 上没有的社区仓 → huggingface"

# ------------------------------------------------------------------ 3
t_head "--source 强制指定"
t_assert_eq "$(pick "$REPO_AWQ" --source modelscope)"  "modelscope"  "--source modelscope 生效"
t_assert_eq "$(pick "$REPO_FP8" --source huggingface)" "huggingface" "--source huggingface 生效"

# ------------------------------------------------------------------ 4
t_head "ModelScope 端点不通 → 退回 HF"
# 用一个确定没人监听的端口
DEAD="http://127.0.0.1:1"
out="$(MODELSCOPE_ENDPOINT="$DEAD" HF_ENDPOINT="$DEAD" DATA_DIR="$TEST_TMP/data" \
       bash "$DOWNLOAD" pick "$REPO_FP8" 2>/dev/null | tr -d '\r')"
t_assert_eq "$out" "huggingface" "端点不通时退回 huggingface"

# ------------------------------------------------------------------ 5
t_head "check 子命令的可用性表"
MODELSCOPE_ENDPOINT="$MS" HF_ENDPOINT="$MS" DATA_DIR="$TEST_TMP/data" \
  bash "$DOWNLOAD" check >"$TEST_TMP/check.log" 2>&1
t_assert_contains "$TEST_TMP/check.log" "官方FP8" "check 表里列出了官方 FP8 仓"
t_assert_contains "$TEST_TMP/check.log" "AWQ-INT4" "check 表里列出了 AWQ 仓"

# 官方 FP8：MS ✓ HF ✓
line="$(grep '官方FP8' "$TEST_TMP/check.log" | tr -d '\r')"
if printf '%s' "$line" | grep -q 'ModelScope=✓.*HF镜像=✓'; then
  t_ok "官方 FP8 仓：ModelScope=✓ HF镜像=✓"
else
  t_fail "官方 FP8 仓判定不对：$line"
fi
# AWQ：MS ✗ HF ✓
line="$(grep 'AWQ-INT4' "$TEST_TMP/check.log" | tr -d '\r')"
if printf '%s' "$line" | grep -q 'ModelScope=✗.*HF镜像=✓'; then
  t_ok "AWQ 仓：ModelScope=✗ HF镜像=✓（实测社区仓在 MS 上 404）"
else
  t_fail "AWQ 仓判定不对：$line"
fi

t_summary
