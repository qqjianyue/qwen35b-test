#!/usr/bin/env bash
# ============================================================
# 00 层子步骤 01：本地 CLI、凭据、账号连通性（只读）
# 由 scripts/00_preflight.sh 调用，也可单独运行。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/common.sh"
source "$ROOT/scripts/_lib/preflight.sh"

ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
[[ -f "$ENV_FILE" ]] && load_env_file "$ENV_FILE"

REGION="${REGION:-${ALIYUN_REGION:-cn-hangzhou}}"
export REGION

pf_sec "1. 本地工具与阿里云凭据"

if [[ -z "${ALIYUN_BIN:-}" ]]; then
  ALIYUN_BIN="$(resolve_cli 2>/dev/null || true)"
fi
if [[ -n "$ALIYUN_BIN" ]]; then
  export ALIYUN_BIN
  pf_ok "aliyun CLI：$ALIYUN_BIN"
else
  pf_fail "未找到 aliyun CLI"
  pf_line "下载 https://aliyuncli.alicdn.com/aliyun-cli-windows-amd64.zip"
  pf_line "解压到 $ROOT/.tools/aliyun/ 即可，脚本会自动发现"
fi

if load_aliyun_credentials; then
  if ensure_cli_profile; then
    pf_ok "凭据已就绪，CLI profile：$CLI_PROFILE_NAME"
    pf_line "配置路径：$CLI_CONFIG_PATH（密钥不打印）"
  else
    pf_fail "生成 CLI profile 失败：$CLI_CONFIG_PATH"
  fi
else
  pf_warn "没读到项目凭据文件，尝试复用 ~/.aliyun/config.json"
fi

pf_sec "2. 账号连通性"
if [[ -n "${ALIYUN_BIN:-}" ]]; then
  REGIONS_JSON="$(ali_compat ecs DescribeRegions 2>&1)" || REGIONS_JSON=""
  if printf '%s' "$REGIONS_JSON" | grep -q '"Regions"'; then
    pf_ok "DescribeRegions 成功，AccessKey 有效"
  else
    pf_fail "DescribeRegions 失败：账号凭据或网络有问题"
    printf '%s\n' "$REGIONS_JSON" | head -5 | sed 's/^/     /'
  fi
  pf_ok "目标地域：$REGION"
else
  pf_fail "CLI 不可用，跳过账号连通性检查"
fi

if [[ -n "${FRAGMENT_DIR:-}" ]]; then
  pf_write_fragment "$FRAGMENT_DIR/00_01.json" "01_check_credentials"
fi

pf_summary "凭据检查"
