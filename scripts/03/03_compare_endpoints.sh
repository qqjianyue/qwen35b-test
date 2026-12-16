#!/usr/bin/env bash
# ============================================================
# 03 层子步骤 03：人工体验入口指引 + 可选端点并排对比
#
# 定位：人工体验本身是手工动作（在 deepseek harness / 浏览器里做），
# 脚本只负责把可用的入口、配置值、对比工具命令摆出来，不代替人去体验。
#
# 默认只打印指引；--compare 才真正调用 compare_endpoints.py 发请求。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/manual.sh"

ENABLE_COMPARE="${ENABLE_COMPARE:-0}"
COMPARE_ARGS_FILE="${COMPARE_ARGS_FILE:-}"
COMPARE_ARGS_SUMMARY="${COMPARE_ARGS_SUMMARY:-}"
COMPARE_SCRIPT="$ROOT/scripts/local/compare_endpoints.py"

pf_sec "3. 人工体验（harness 配置与入口）"
pf_line "人工体验是手工动作：下面给出可直接粘贴的配置与入口，脚本不代替体验。"

printf '\n'
pf_line "【自建 API（经中间代理，IP 漂移不用改配置）】"
pf_line "  API 格式 : OpenAI Chat Completions"
pf_line "  Base URL : ${PROXY_BASE}/v1"
pf_line "  API Key  : unused（任意非空字符串，代理注入后端 key）"
pf_line "  Model    : qwen4-35b-a3b"
pf_line "  max_tokens: 1024（模型先输出 reasoning，预算太小会只有空正文）"
pf_line "  完整端点 : ${PROXY_BASE}/v1/chat/completions"
pf_line "  模型列表 : ${PROXY_BASE}/v1/models"
pf_line "  在线文档 : ${PROXY_BASE}/docs（含在线调用调试台）"

printf '\n'
pf_line "【端点配置盘点】"
endpoints_status || true

printf '\n'
pf_line "【官方平台 API 臂】"
if [[ -n "${BAILIAN_BASE_URL:-}" ]]; then
  pf_line "  百炼 Base URL：$BAILIAN_BASE_URL"
  pf_line "  在 harness 里另建一个 OpenAI Chat Completions 端点，与自建端点并排体验"
else
  pf_line "  官方臂尚未配置：需要在 $ENDPOINTS_FILE 补 BAILIAN_BASE_URL /"
  pf_line "                   BAILIAN_API_KEY / BAILIAN_MODEL（或用同名环境变量）"
fi

printf '\n'
pf_line "【并排对比助手（可选，非人工体验替代品）】"
pf_line "  python scripts/local/compare_endpoints.py --config secrets/endpoints.env --interactive"
pf_line "  python scripts/local/compare_endpoints.py --config secrets/endpoints.env --prompt \"解释一下 MoE\""
pf_line "  python scripts/local/compare_endpoints.py --config secrets/endpoints.env --suite scripts/eval/prompts/quick_suite.jsonl"

if [[ "$ENABLE_COMPARE" != "1" ]]; then
  pf_line "默认只打印指引；要真正发对比请求用 --compare（可配 --prompt/--interactive/--suite/--self-label）"
else
  pf_sec "3b. 执行端点对比"
  if [[ "$DRY_RUN" == "1" ]]; then
    m_note "python scripts/local/compare_endpoints.py --config $ENDPOINTS_FILE ${COMPARE_ARGS_SUMMARY:-<无参数>}"
    pf_line "演练：不发任何模型请求"
  elif [[ ! -f "$COMPARE_SCRIPT" ]]; then
    pf_fail "找不到 $COMPARE_SCRIPT"
  elif [[ -z "${BAILIAN_BASE_URL:-}" ]]; then
    pf_warn "没有 BAILIAN_BASE_URL，compare_endpoints.py 会提示缺配置并退出 2；跳过调用"
  else
    CARGS=()
    [[ -f "$COMPARE_ARGS_FILE" ]] && mapfile -t CARGS < "$COMPARE_ARGS_FILE"
    if [[ ${#CARGS[@]} -eq 0 ]]; then
      pf_warn "没有给对比参数（--interactive/--prompt/--suite），compare_endpoints.py 会只打印帮助并返回 2"
    fi
    if "$PY" "$COMPARE_SCRIPT" --config "$ENDPOINTS_FILE" "${CARGS[@]}"; then
      pf_ok "端点对比完成"
    else
      pf_fail "端点对比返回非零"
    fi
  fi
fi

step_finish 03 "03_compare_endpoints" "人工体验指引"
