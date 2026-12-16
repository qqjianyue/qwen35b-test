#!/usr/bin/env bash
# ============================================================
# 单元测试 · Qwen4 config.json 架构名改名（Qwen4Moe → Qwen4Exp）
#
# 覆盖：
#   1. 旧名会被改成新名（architectures / model_type / text_config.model_type）
#   2. ple_layer_ids、num_experts 等关键超参一个不动
#   3. 原始 config.json 备份成 config.json.orig
#   4. 幂等：再跑一次不再改
#   5. --dry-run 不写文件
#   6. 已经是新名时不报错
#
# 全离线，不花钱。
# ============================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/.." && pwd)"
TEST_NAME="Qwen4 config 改名"
# shellcheck source=./_testlib.sh
source "$TESTS_DIR/_testlib.sh"

trap t_cleanup EXIT
TEST_TMP="$(mktemp -d 2>/dev/null || mktemp -d -t qwen4patch)"

PATCHER="$ROOT/scripts/server/_patch_qwen4_config.py"
PY_BIN="$(t_pick_python)"

if [[ -z "$PY_BIN" ]]; then
  t_skip "没有可用的 python"
  t_summary; exit $?
fi

# ------------------------------------------------------------------ 造一个旧名 config
t_head "准备旧架构名的 config.json"
MDIR="$TEST_TMP/model"
mkdir -p "$MDIR"
cat > "$MDIR/config.json" <<'EOF'
{
  "architectures": ["Qwen4MoeForConditionalGeneration"],
  "model_type": "qwen4_moe",
  "image_token_id": 248056,
  "language_model_only": false,
  "tie_word_embeddings": true,
  "quantization_config": {"quant_method": "fp8", "fmt": "e4m3"},
  "text_config": {
    "model_type": "qwen4_moe_text",
    "architectures": ["Qwen4MoeForCausalLM"],
    "ple_layer_ids": [2],
    "num_experts": 256,
    "num_hidden_layers": 40,
    "hidden_size": 2048,
    "ngram_size": 2048
  },
  "vision_config": {"model_type": "qwen4_moe_vision", "depth": 27}
}
EOF
cp "$MDIR/config.json" "$TEST_TMP/config.before.json"
t_ok "造好了旧名 config"

# ------------------------------------------------------------------ 1~3
t_head "改名"
out="$("$PY_BIN" "$PATCHER" "$MDIR" 2>&1)"
if [[ $? -eq 0 ]]; then
  t_ok "补丁脚本退出码 0"
else
  t_fail "补丁脚本失败"; echo "$out"
fi
t_assert_contains <(printf '%s' "$out") "Qwen4MoeForConditionalGeneration" "报告里列出了旧名"
t_assert_contains <(printf '%s' "$out") "Qwen4ExpForConditionalGeneration" "报告里列出了新名"

if [[ -f "$MDIR/config.json.orig" ]]; then
  t_ok "原始 config 备份成 config.json.orig"
  if cmp -s "$MDIR/config.json.orig" "$TEST_TMP/config.before.json"; then
    t_ok "备份内容与原文件一致"
  else
    t_fail "备份内容不对"
  fi
else
  t_fail "没有生成 config.json.orig"
fi

# ------------------------------------------------------------------ 2. 关键字段没被动
t_head "关键超参保持不变"
"$PY_BIN" - "$MDIR/config.json" <<'PYEOF' > "$TEST_TMP/after.json"
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
tc = d.get("text_config", {})
out = {
    "arch": d.get("architectures"),
    "mt": d.get("model_type"),
    "tc_mt": tc.get("model_type"),
    "tc_arch": tc.get("architectures"),
    "vis_mt": (d.get("vision_config") or {}).get("model_type"),
    "ple": tc.get("ple_layer_ids"),
    "num_experts": tc.get("num_experts"),
    "num_hidden_layers": tc.get("num_hidden_layers"),
    "hidden_size": tc.get("hidden_size"),
    "ngram_size": tc.get("ngram_size"),
    "quant": (d.get("quantization_config") or {}).get("quant_method"),
    "image_token_id": d.get("image_token_id"),
}
print(json.dumps(out, ensure_ascii=False))
PYEOF
t_assert_contains "$TEST_TMP/after.json" '"arch": ["Qwen4ExpForConditionalGeneration"]' "顶层 architectures 已改名"
t_assert_contains "$TEST_TMP/after.json" '"mt": "qwen4_exp"'                 "顶层 model_type 已改名"
t_assert_contains "$TEST_TMP/after.json" '"tc_mt": "qwen4_exp_text"'         "text_config.model_type 已改名"
t_assert_contains "$TEST_TMP/after.json" '"tc_arch": ["Qwen4ExpForCausalLM"]' "text_config.architectures 已改名"
t_assert_contains "$TEST_TMP/after.json" '"vis_mt": "qwen4_exp_vision"'      "vision_config.model_type 已改名"
t_assert_contains "$TEST_TMP/after.json" '"ple": [2]'                        "ple_layer_ids 保持 [2]"
t_assert_contains "$TEST_TMP/after.json" '"num_experts": 256'                "num_experts 保持 256"
t_assert_contains "$TEST_TMP/after.json" '"num_hidden_layers": 40'           "num_hidden_layers 保持 40"
t_assert_contains "$TEST_TMP/after.json" '"hidden_size": 2048'               "hidden_size 保持 2048"
t_assert_contains "$TEST_TMP/after.json" '"ngram_size": 2048'                "ngram_size 保持 2048"
t_assert_contains "$TEST_TMP/after.json" '"quant": "fp8"'                    "量化配置没动"
t_assert_contains "$TEST_TMP/after.json" '"image_token_id": 248056'          "image_token_id 没动"

# ------------------------------------------------------------------ 4. 幂等
t_head "幂等"
cp "$MDIR/config.json" "$TEST_TMP/after1.json"
out2="$("$PY_BIN" "$PATCHER" "$MDIR" 2>&1)"
if [[ $? -eq 0 ]]; then
  t_ok "第二次跑退出码 0"
else
  t_fail "第二次跑失败"; echo "$out2"
fi
t_assert_contains <(printf '%s' "$out2") "已是新架构名" "第二次报告「已是新架构名」"
if cmp -s "$MDIR/config.json" "$TEST_TMP/after1.json"; then
  t_ok "第二次没再改文件"
else
  t_fail "第二次又改了文件"
fi

# ------------------------------------------------------------------ 5. dry-run
t_head "--dry-run"
DRY="$TEST_TMP/dry"
mkdir -p "$DRY"
cp "$TEST_TMP/config.before.json" "$DRY/config.json"
"$PY_BIN" "$PATCHER" "$DRY" --dry-run >/dev/null 2>&1
if cmp -s "$DRY/config.json" "$TEST_TMP/config.before.json"; then
  t_ok "--dry-run 没写文件"
else
  t_fail "--dry-run 竟然改了文件"
fi

# ------------------------------------------------------------------ 6. 缺文件
t_head "异常处理"
if "$PY_BIN" "$PATCHER" "$TEST_TMP/nonexistent" >/dev/null 2>&1; then
  t_fail "目录不存在时竟然返回 0"
else
  t_ok "目录不存在时退出码非 0"
fi

t_summary
