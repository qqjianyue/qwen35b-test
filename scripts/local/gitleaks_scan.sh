#!/usr/bin/env bash
# ============================================================
# 用 gitleaks 扫描项目里的敏感信息泄露（无需 .git 仓库）
#
# 用法：
#   bash scripts/local/gitleaks_scan.sh              # 扫描工作区，有命中则退出 1
#   bash scripts/local/gitleaks_scan.sh --staged     # ★ 扫描暂存区（严格配置，提交前把关）
#   bash scripts/local/gitleaks_scan.sh --no-fail    # 只报告，不因命中失败
#   bash scripts/local/gitleaks_scan.sh --update     # 下载/更新工具到 .tools/gitleaks/
#
# 说明：
#   - 工作区用 .gitleaks.toml（allowlist 排除已被 gitignore 的本地凭据/运行产物目录）；
#     --staged 用 .gitleaks.staged.toml（不按路径排除），防止 git add -f 造成漏报。
#   - 默认用 .tools/gitleaks/gitleaks.exe；找不到时退回 PATH 里的 gitleaks。
#   - 报告含明文命中，默认扫描完立即删除；本脚本只打印文件名/规则/行号，
#     绝不打印 Secret 字段，避免把真凭据写进对话或日志。
#   - 本机是 Windows + Git Bash，gitleaks 是原生 Windows 程序：
#     临时报告路径必须放在项目内（/tmp/... 它认不出来）。
# ============================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CONFIG="$ROOT/.gitleaks.toml"
CONFIG_STAGED="$ROOT/.gitleaks.staged.toml"
TOOL_DIR="$ROOT/.tools/gitleaks"
REPORT="$TOOL_DIR/_report.json"
NO_FAIL=0
DO_UPDATE=0
STAGED=0

for arg in "$@"; do
  case "$arg" in
    --no-fail) NO_FAIL=1 ;;
    --update)  DO_UPDATE=1 ;;
    --staged)  STAGED=1 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "未知参数：$arg" >&2; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m[gitleaks]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[gitleaks] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------ 工具更新
if [[ "$DO_UPDATE" == "1" ]]; then
  mkdir -p "$TOOL_DIR"
  TAG="$(curl -fsSL --max-time 30 https://api.github.com/repos/gitleaks/gitleaks/releases/latest \
         | python -c "import json,sys; print(json.load(sys.stdin).get('tag_name',''))" 2>/dev/null)"
  [[ -n "$TAG" ]] || die "查不到 gitleaks 最新版本（代理/网络问题？）"
  URL="https://github.com/gitleaks/gitleaks/releases/download/$TAG/gitleaks_${TAG#v}_windows_x64.zip"
  log "下载 $URL"
  curl -fsSL --max-time 180 -o "$TOOL_DIR/gitleaks.zip" "$URL" || die "下载失败"
  ( cd "$TOOL_DIR" && unzip -o -q gitleaks.zip ) || die "解压失败（需要 unzip）"
  ok "工具已更新：$("$TOOL_DIR/gitleaks.exe" version)"
fi

BIN="$TOOL_DIR/gitleaks.exe"
[[ -x "$BIN" ]] || BIN="$(command -v gitleaks 2>/dev/null || true)"
[[ -n "$BIN" ]] || die "找不到 gitleaks；先跑 bash scripts/local/gitleaks_scan.sh --update"
if [[ "$STAGED" == "1" ]]; then
  CONFIG="$CONFIG_STAGED"
  git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 || die "当前目录不是 git 仓库，无法扫描暂存区"
fi
[[ -f "$CONFIG" ]] || die "找不到配置 $CONFIG"

# ------------------------------------------------------------------ 扫描
mkdir -p "$TOOL_DIR"
rm -f "$REPORT"
if [[ "$STAGED" == "1" ]]; then
  log "扫描暂存区（严格配置，无路径 allowlist）：$ROOT"
else
  log "扫描工作区：$ROOT"
fi
log "配置：$CONFIG"
if [[ "$STAGED" == "1" ]]; then
  ( cd "$ROOT" && "$BIN" protect --staged --source . \
      --config .gitleaks.staged.toml \
      --report-format json --report-path .tools/gitleaks/_report.json \
      --exit-code 0 ) >/dev/null
else
  ( cd "$ROOT" && "$BIN" detect --source . --no-git \
      --config .gitleaks.toml \
      --report-format json --report-path .tools/gitleaks/_report.json \
      --exit-code 0 ) >/dev/null
fi
RC=$?
if [[ "$RC" -ne 0 || ! -f "$REPORT" ]]; then
  rm -f "$REPORT"
  die "扫描执行失败（rc=$RC）"
fi

python - "$REPORT" <<'PY'
import collections, json, sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
if not data:
    print("  \033[1;32m✔\033[0m 未发现敏感信息泄露")
else:
    print("  \033[1;31m✘\033[0m 发现 %d 处敏感信息（下面只列位置，不打印命中内容）：" % len(data))
    for f in data:
        print("    %-28s %s:%s" % (f.get("RuleID", "?"), f.get("File", "?"), f.get("StartLine", "?")))
    print("  --- 按规则 ---")
    for k, v in collections.Counter(x.get("RuleID") for x in data).most_common():
        print("    %-28s %d" % (k, v))
PY
FOUND="$(python -c "import json,sys; print(len(json.load(open(sys.argv[1],encoding='utf-8'))))" "$REPORT")"

# 报告含明文命中，扫描完立即删除。
rm -f "$REPORT"

if [[ "$FOUND" -gt 0 && "$NO_FAIL" -ne 1 ]]; then
  die "扫描未通过（$FOUND 处命中）"
fi
exit 0
