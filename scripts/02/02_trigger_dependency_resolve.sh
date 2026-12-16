#!/usr/bin/env bash
# ============================================================
# 02 层子步骤 02：远端前提校验（只读）+ 装环境与依赖
# 对应旧 02_setup_remote.sh 的阶段 3、4
# 受 CHECK_ONLY / NO_BOOTSTRAP 控制
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/remote.sh"
remote_init

CHECK_ONLY="${CHECK_ONLY:-0}"
NO_BOOTSTRAP="${NO_BOOTSTRAP:-0}"

pf_sec "3. 远端前提校验（只读，不装任何东西）"
if rssh "cd '$REMOTE_DIR' && bash scripts/server/00_preflight.sh"; then
  pf_ok "前提校验通过"
else
  pf_warn "前提校验有失败项 —— 不一定致命，但装环境前最好先解决"
  pf_line "常见原因：镜像没带 GPU 驱动 / 内存不足 / 系统盘太小 / 下载源不通"
fi

if [[ "$CHECK_ONLY" == "1" ]]; then
  pf_line "--check-only：到此为止，不装任何东西"
  step_finish 02 "02_trigger_dependency_resolve" "前提校验与依赖安装"
  exit 0
fi

pf_sec "4. 远端装环境与依赖（uv / venv / vLLM，走阿里云源）"
if [[ "$NO_BOOTSTRAP" == "1" ]]; then
  pf_line "--no-bootstrap：跳过装环境"
else
  pf_line "这一步会下载几个 GB 的 Python 包，耐心等……"
  if rssh "cd '$REMOTE_DIR' && bash scripts/server/00_bootstrap.sh"; then
    pf_ok "bootstrap 完成"
  else
    pf_fail "bootstrap 失败 —— 常见原因：pip 源不通 / 磁盘满"
  fi
fi

step_finish 02 "02_trigger_dependency_resolve" "前提校验与依赖安装"
