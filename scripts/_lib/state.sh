#!/usr/bin/env bash
# ============================================================
# 简单的 KEY=VALUE 状态文件读写（不打印密钥内容）
# 用于 secrets/aliyun.env、results/01-plan.env 等。
# ============================================================

state_get() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  grep -E "^${key}=" "$file" | tail -1 | cut -d= -f2- || true
}

state_set() {
  local file="$1" key="$2" val="$3" dir base tmp
  dir="$(dirname "$file")"
  mkdir -p "$dir"
  touch "$file"
  chmod 600 "$file"
  base="$(basename "$file")"
  tmp="${dir}/.${base}.tmp.$$"
  if grep -q "^${key}=" "$file"; then
    awk -v k="$key" -v v="$val" '$0 ~ "^"k"=" {$0=k"="v} {print}' "$file" > "$tmp" \
      && mv "$tmp" "$file"
  else
    printf '%s=%s\n' "$key" "$val" >> "$file"
  fi
  rm -f "$tmp"
}

map_set_from_file() {
  local src="$1" dst="$2" key value
  [[ -f "$src" ]] || return 0
  while IFS='=' read -r key value; do
    [[ -n "$key" ]] && state_set "$dst" "$key" "$value"
  done < "$src"
}
