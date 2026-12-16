#!/usr/bin/env bash
# ============================================================
# 公共函数库（新分层入口 + 旧底层实现统一使用）
#
# 2026-12-15 整合：原 scripts/local/aliyun/_common.sh 的实现已并入本文件。
# 调用方统一 source "$ROOT/scripts/_lib/common.sh"。
# 两个 Python 辅助脚本（_aliyun_profile.py / _find_image.py）仍留在
# scripts/local/aliyun/，本库通过 $ROOT 定位它们。
# ============================================================
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT

# 解析式加载 env 文件（不用 `set -a; . file`）
# 为什么：SSH 公钥本身是 "ssh-ed25519 AAAA... user@host"（含空格），
# 用 source 加载会把公钥当成命令执行而直接失败。
load_env_file() {
  local f="$1" line key val
  [[ -f "$f" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"                                  # 去 Windows 换行
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    [[ "$line" != *=* ]] && continue
    key="${line%%=*}"; val="${line#*=}"
    key="${key//[[:space:]]/}"
    val="${val%"${val##*[![:space:]]}"}"                  # 去尾部空白
    val="${val#"${val%%[![:space:]]*}"}"                  # 去头部空白
    val="${val%\"}"; val="${val#\"}"                      # 去可选引号
    val="${val%\'}"; val="${val#\'}"
    export "$key=$val"
  done < "$f"
}

# ---------------------------------------------------------------- 阿里云 CLI
CLI_PROFILE_NAME="qwen4"
CLI_CONFIG_PATH="$ROOT/secrets/.aliyun/config.json"
# Windows 下 python 默认用 GBK 输出，JSON 里有中文时会炸
export PYTHONIOENCODING=utf-8

# 定位 aliyun CLI 可执行文件。
# 优先级：$ALIYUN_CLI → 项目内 .tools/aliyun/aliyun(.exe) → PATH
# 项目内自带一份就不用装到系统里，也不用污染 ~/.aliyun/config.json。
resolve_cli() {
  if [[ -n "${ALIYUN_CLI:-}" && -f "${ALIYUN_CLI}" ]]; then printf '%s' "${ALIYUN_CLI//\\//}"; return 0; fi
  local root cand p
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  for cand in "$root/.tools/aliyun/aliyun.exe" "$root/.tools/aliyun/aliyun"; do
    if [[ -f "$cand" ]]; then printf '%s' "${cand//\\//}"; return 0; fi
  done
  p="$(command -v aliyun 2>/dev/null || true)"
  [[ -n "$p" ]] && { printf '%s' "$p"; return 0; }
  return 1
}

# AccessKey 还是不是模板占位符（"替换成你的AccessKeyId" 这类）
aliyun_ak_looks_valid() {
  local id="${1:-}" sec="${2:-}"
  [[ -n "$id" && -n "$sec" ]] || return 1
  case "$id" in *你的*|*替换*|填你的*|your_*|YOUR_*|xxx*|XXX*) return 1 ;; esac
  case "$sec" in *你的*|*替换*|填你的*|your_*|YOUR_*|xxx*|XXX*) return 1 ;; esac
  return 0
}

# 载入阿里云凭据。
#   secrets/aliyun.env       —— 实例参数（也可能带凭据）
#   secrets/access-token.env —— 单独的凭据文件，后读 → 优先级更高
# 密钥全程不打印。
load_aliyun_credentials() {
  local f
  for f in "$ROOT/secrets/aliyun.env" "$ROOT/secrets/access-token.env"; do
    [[ -f "$f" ]] || continue
    load_env_file "$f"
  done
  if aliyun_ak_looks_valid "${ALIYUN_ACCESS_KEY_ID:-}" "${ALIYUN_ACCESS_KEY_SECRET:-}"; then
    export ALIBABA_CLOUD_ACCESS_KEY_ID="$ALIYUN_ACCESS_KEY_ID"
    export ALIBABA_CLOUD_ACCESS_KEY_SECRET="$ALIYUN_ACCESS_KEY_SECRET"
    return 0
  fi
  # 文件里直接用 ALIBABA_CLOUD_* 命名的情况
  if aliyun_ak_looks_valid "${ALIBABA_CLOUD_ACCESS_KEY_ID:-}" "${ALIBABA_CLOUD_ACCESS_KEY_SECRET:-}"; then
    return 0
  fi
  return 1
}

# 生成/刷新「项目内」的 CLI profile。
# aliyun CLI v3 不认 ALIBABA_CLOUD_ACCESS_KEY_ID 环境变量，必须有 profile 配置文件；
# 默认位置是 ~/.aliyun/config.json（项目外），所以我们自己写到 secrets/.aliyun/config.json。
# 密钥从 access-token.env 读进来，脚本输出里不含密钥内容。
ensure_cli_profile() {
  local py
  py="$(pick_python)" || return 1
  "$py" "$ROOT/scripts/local/aliyun/_aliyun_profile.py" \
      --root "$ROOT" --out "$CLI_CONFIG_PATH" --profile "$CLI_PROFILE_NAME" >/dev/null 2>&1
}

# 调用 aliyun CLI：自动带上项目内 profile（--profile + --config-path）
ali() {
  if [[ -z "${ALIYUN_BIN:-}" ]]; then echo "aliyun CLI 未就绪" >&2; return 127; fi
  "$ALIYUN_BIN" --profile "$CLI_PROFILE_NAME" --config-path "$CLI_CONFIG_PATH" "$@"
}

# 兼容层：有些 ECS 接口的 CLI 元数据里没有 --RegionId
#（例如 DescribeRegions / ModifyDiskAttribute / CreateSnapshot），
# 传了会被 CLI 本地校验直接拒掉。这里做一次自动降级：
# 报 "is not a valid parameter or flag" 就去掉 --RegionId 再试一次。
ali_compat() {
  local out rc args=() skip=0 a
  out="$(ali "$@" 2>&1)"; rc=$?
  if [[ $rc -ne 0 ]] && printf '%s' "$out" | grep -q "is not a valid parameter or flag"; then
    for a in "$@"; do
      if [[ $skip -eq 1 ]]; then skip=0; continue; fi
      if [[ "$a" == "--RegionId" ]]; then skip=1; continue; fi
      args+=("$a")
    done
    out="$(ali "${args[@]}" 2>&1)"; rc=$?
  fi
  printf '%s' "$out"
  return $rc
}

# 找一个真正能用的 python
# 注意：Windows 上 `python3` 常常是微软商店的占位程序（command -v 能找到，
# 一跑就报 "Python was not found"），所以必须实际执行一次来验证。
pick_python() {
  for c in python3 python py; do
    if command -v "$c" >/dev/null 2>&1 && "$c" -c "import sys" >/dev/null 2>&1; then
      echo "$c"; return 0
    fi
  done
  return 1
}

PY="$(pick_python)" || { echo "✘ 需要 python3 或 python（用于解析 JSON）"; exit 2; }

# 查询公共镜像，返回 "ImageId|ImageName|Size|CreationTime"，找不到返回空。
# 参数: region, pattern, exclude, [family], [image_id]
#   pattern  —— 镜像名 glob（本地再过滤一次，兜底 API 模糊匹配不生效的情况）
#   family   —— 镜像族系名（与 pattern 二选一）
#   image_id —— 按 ImageId 精确查（用来拿用户手填镜像的体积，做系统盘容量校验）
query_image() {
  local region="$1" pattern="$2" exclude="${3:-}" family="${4:-}" image_id="${5:-}"
  local py out
  py="$(pick_python)" || return 1
  local a=(--region "$region" --exclude "$exclude")
  local cli; cli="$(resolve_cli)" && a+=(--cli "$cli")
  a+=(--profile "$CLI_PROFILE_NAME" --config-path "$CLI_CONFIG_PATH")
  if [[ -n "$image_id" ]]; then
    a+=(--image-id "$image_id")
  elif [[ -n "$family" ]]; then
    a+=(--family "$family")
  else
    a+=(--pattern "$pattern")
  fi
  out="$("$py" "$ROOT/scripts/local/aliyun/_find_image.py" "${a[@]}" 2>/dev/null)" || out=""
  printf '%s' "$out" | "$py" -c "
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print(''); raise SystemExit
if not d.get('found'):
    print(''); raise SystemExit
print('|'.join([str(d.get('image_id') or ''), str(d.get('image_name') or ''),
                str(d.get('size') or ''), str(d.get('creation_time') or '')]))
" 2>/dev/null
}
