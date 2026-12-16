#!/usr/bin/env bash
# ============================================================
# 单元测试总入口
#
#   bash tests/run_all.sh            # 跑全部
#   bash tests/run_all.sh certs      # 只跑名字里含 certs 的
#
# 全部离线：不开实例、不下载模型、不花钱。
# 开实例前必须先跑通这个。
# ============================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/.." && pwd)"

FILTER="${1:-}"
PASS=0
FAIL=0
FAILED=()
SKIPPED=()

printf '\033[1;36m%s\033[0m\n' "═══ Qwen4-35B-A3B 离线单元测试 ═══"
printf '工作区：%s\n\n' "$ROOT"

for t in "$TESTS_DIR"/test_*.sh; do
  name="$(basename "$t" .sh)"
  [[ -n "$FILTER" && "$name" != *"$FILTER"* ]] && continue
  printf '\033[1;35m▌ %s \033[0m\n' "$name"
  if bash "$t"; then
    PASS=$((PASS+1))
  else
    FAIL=$((FAIL+1))
    FAILED+=("$name")
  fi
  echo
done

printf '\033[1;36m═══ 总计 ═══\033[0m\n'
printf '  通过 %d 个测试文件，失败 %d 个\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
  printf '\033[1;31m失败：%s\033[0m\n' "${FAILED[*]}"
  printf '\033[1;31m先修好再开实例 —— 开实例是要花钱的。\033[0m\n'
  exit 1
fi
printf '\033[1;32m全部通过。可以开 4xlarge 实例做实机验证了。\033[0m\n'
