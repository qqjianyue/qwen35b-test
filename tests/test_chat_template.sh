#!/usr/bin/env bash
# ============================================================
# 单元测试 · Qwen4 载体 chat template
#
# 覆盖：
#   1. 模板文件存在
#   2. 是合法 Jinja（能编译）
#   3. 引用了 tools / messages / add_generation_prompt
#      （transformers 的 get_chat_template(chat_template, tools=...) 在模板
#        不支持 tools 时会报错，所以必须引用）
#   4. 渲染普通对话能出 ChatML 结构
#   5. 渲染带 tools 的对话不报错
#
# 全离线，不花钱。
# ============================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/.." && pwd)"
TEST_NAME="载体 chat template"
# shellcheck source=./_testlib.sh
source "$TESTS_DIR/_testlib.sh"

trap t_cleanup EXIT
TEST_TMP="$(mktemp -d 2>/dev/null || mktemp -d -t qwen4tpl)"

TPL="$ROOT/scripts/server/chat_template_qwen4.jinja"
PY_BIN="$(t_pick_python)"

t_head "文件与语法"
if [[ -f "$TPL" ]]; then
  t_ok "模板文件存在"
else
  t_fail "找不到 $TPL"; t_summary; exit 1
fi

t_assert_contains "$TPL" "tools"       "模板引用了 tools"
t_assert_contains "$TPL" "messages"    "模板引用了 messages"
t_assert_contains "$TPL" "add_generation_prompt" "模板引用了 add_generation_prompt"
t_assert_contains "$TPL" "im_start"    "模板输出 ChatML 的 <|im_start|>"

if [[ -z "$PY_BIN" ]]; then
  t_skip "没有 python，跳过渲染测试"
  t_summary; exit $?
fi
if ! "$PY_BIN" -c "import jinja2" >/dev/null 2>&1; then
  t_skip "本机没装 jinja2，跳过渲染测试"
  t_summary; exit $?
fi

t_head "Jinja 编译与渲染"
"$PY_BIN" - "$TPL" > "$TEST_TMP/render.txt" 2>&1 <<'PYEOF'
import sys, json
from jinja2 import Environment, StrictUndefined
src = open(sys.argv[1], encoding="utf-8").read()
env = Environment(undefined=StrictUndefined)
tpl = env.from_string(src)          # 编译失败会直接抛
msgs = [
    {"role": "system", "content": "你是一个助手"},
    {"role": "user", "content": "你好"},
    {"role": "assistant", "content": "在的"},
    {"role": "user", "content": "再说一次"},
]
out = tpl.render(messages=msgs, add_generation_prompt=True, tools=None)
print("RENDER_OK")
print("---RENDER---")
print(out)
print("---END---")
tools = [{"type": "function", "function": {"name": "get_weather",
           "description": "查天气", "parameters": {"type": "object", "properties": {}}}}]
out2 = tpl.render(messages=[{"role": "user", "content": "北京天气"}],
                  add_generation_prompt=True, tools=tools)
print("TOOLS_OK")
print("---TOOLS---")
print(out2)
print("---END---")
PYEOF
rc=$?
if [[ "$rc" -eq 0 ]]; then
  t_ok "模板编译 + 渲染全部通过"
else
  t_fail "模板渲染失败"; cat "$TEST_TMP/render.txt"
fi
t_assert_contains "$TEST_TMP/render.txt" "RENDER_OK" "普通对话渲染成功"
t_assert_contains "$TEST_TMP/render.txt" "TOOLS_OK"  "带 tools 渲染成功"
t_assert_contains "$TEST_TMP/render.txt" "<|im_start|>assistant" "结尾是 assistant 生成提示"

t_summary
