#!/usr/bin/env bash
# ============================================================
# 单元测试 · 语法与编码
#   - 所有 shell 脚本 bash -n
#   - 所有 python 脚本 ast.parse
#   - 所有文本文件必须是合法 UTF-8（中文注释不能被 GBK 写坏）
# 全离线，不花钱。
# ============================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/.." && pwd)"
TEST_NAME="语法与编码"
# shellcheck source=./_testlib.sh
source "$TESTS_DIR/_testlib.sh"

trap t_cleanup EXIT
TEST_TMP="$(mktemp -d 2>/dev/null || mktemp -d -t qwen4test)"

# ------------------------------------------------------------------ shell 语法
t_head "shell 语法（bash -n）"
SH_FILES=0
SH_BAD=0
while IFS= read -r f; do
  SH_FILES=$((SH_FILES+1))
  if ! err="$(bash -n "$f" 2>&1)"; then
    SH_BAD=$((SH_BAD+1))
    t_fail "$(printf '%s' "${f#"$ROOT/"}")"
    [[ -n "$err" ]] && printf '      %s\n' "$err"
  fi
done < <(find "$ROOT/scripts" "$ROOT/tests" -name '*.sh' -type f 2>/dev/null | sort)
if [[ "$SH_BAD" -eq 0 ]]; then
  t_ok "$SH_FILES 个 shell 脚本语法全部正确"
else
  t_fail "$SH_BAD/$SH_FILES 个 shell 脚本有语法错误"
fi

# ------------------------------------------------------------------ python 语法
t_head "python 语法（ast.parse）"
PY_BIN="$(t_pick_python)"
if [[ -z "$PY_BIN" ]]; then
  t_skip "没有可用的 python，跳过 python 语法检查"
else
  PY_FILES=0
  PY_BAD=0
  while IFS= read -r f; do
    PY_FILES=$((PY_FILES+1))
    if ! err="$("$PY_BIN" -c '
import ast, sys
src = open(sys.argv[1], encoding="utf-8").read()
ast.parse(src, filename=sys.argv[1])
' "$f" 2>&1)"; then
      PY_BAD=$((PY_BAD+1))
      t_fail "$(printf '%s' "${f#"$ROOT/"}")"
      [[ -n "$err" ]] && printf '      %s\n' "$err"
    fi
  done < <(find "$ROOT/scripts" "$ROOT/tests" -name '*.py' -type f 2>/dev/null | sort)
  if [[ "$PY_BAD" -eq 0 ]]; then
    t_ok "$PY_FILES 个 python 脚本语法全部正确"
  else
    t_fail "$PY_BAD/$PY_FILES 个 python 脚本有语法错误"
  fi
fi

# ------------------------------------------------------------------ UTF-8
t_head "UTF-8 编码"
UTF_BAD=0
UTF_N=0
while IFS= read -r f; do
  case "$f" in
    # .miora 等 WorkBuddy 二进制媒体 sidecar 不是文本文件
    *.png|*.jpg|*.jpeg|*.gif|*.miora|*.pdf|*.zip|*.exe|*.gz|*.safetensors|*.bin|*.pyc) continue ;;
  esac
  UTF_N=$((UTF_N+1))
  if ! "$PY_BIN" -c '
import sys
open(sys.argv[1], "rb").read().decode("utf-8")
' "$f" >/dev/null 2>&1; then
    UTF_BAD=$((UTF_BAD+1))
    t_fail "非 UTF-8：${f#"$ROOT/"}"
  fi
done < <(find "$ROOT/scripts" "$ROOT/tests" "$ROOT/docs" -type f 2>/dev/null | sort)
if [[ "$UTF_BAD" -eq 0 ]]; then
  t_ok "$UTF_N 个文本文件都是合法 UTF-8"
else
  t_fail "$UTF_BAD 个文件编码坏了（多半是被 PowerShell Set-Content 写成了 GBK）"
fi

# ------------------------------------------------------------------ 关键内容
t_head "关键内容存在性"
t_assert_contains "$ROOT/scripts/server/03_serve.sh" "--ssl-certfile" "03_serve.sh 支持 --ssl-certfile"
t_assert_contains "$ROOT/scripts/server/03_serve.sh" "--ssl-keyfile"  "03_serve.sh 支持 --ssl-keyfile"
t_assert_contains "$ROOT/scripts/local/smoke_api.py"     "cafile="       "smoke_api.py 用 CA 文件建 SSL 上下文"
t_assert_contains "$ROOT/scripts/local/aliyun/04_make_certs.sh" "subjectAltName" "04_make_certs.sh 会写 SAN"
t_assert_contains "$ROOT/.gitignore" "secrets/certs" "证书目录已 gitignore"

t_summary
