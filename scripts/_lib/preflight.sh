#!/usr/bin/env bash
# ============================================================
# 00 层预检脚本共用的日志、计数与 JSON 片段输出
# 由 scripts/00/*.sh source，不单独执行。
# ============================================================

PF_OK=0
PF_WARN=0
PF_FAIL=0

[[ -n "${PY:-}" ]] || PY="$(pick_python)"

pf_sec()   { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
pf_line()  { printf '     %s\n' "$*"; }
pf_ok()    { printf '  \033[1;32m✔\033[0m %s\n' "$*"; PF_OK=$((PF_OK + 1)); }
pf_warn()  { printf '  \033[1;33m!\033[0m %s\n' "$*"; PF_WARN=$((PF_WARN + 1)); }
pf_fail()  { printf '  \033[1;31m✘\033[0m %s\n' "$*"; PF_FAIL=$((PF_FAIL + 1)); }

pf_status() {
  if [[ "$PF_FAIL" -gt 0 ]]; then echo "fail"; elif [[ "$PF_WARN" -gt 0 ]]; then echo "warn"; else echo "pass"; fi
}

pf_summary() {
  local label="${1:-预检}"
  printf '\n  [%s] 通过 %d · 提醒 %d · 失败 %d\n' "$label" "$PF_OK" "$PF_WARN" "$PF_FAIL"
  [[ "$PF_FAIL" -eq 0 ]]
}

pf_write_fragment() {
  local path="$1" name="$2" status
  status="$(pf_status)"
  mkdir -p "$(dirname "$path")"
  "$PY" - "$path" "$name" "$status" "$PF_OK" "$PF_WARN" "$PF_FAIL" <<'PY'
import json, sys
path, name, status, ok, warn, fail = sys.argv[1:]
with open(path, "w", encoding="utf-8", newline="\n") as fh:
    json.dump({
        "step": name,
        "status": status,
        "ok": int(ok),
        "warn": int(warn),
        "fail": int(fail),
    }, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
}
