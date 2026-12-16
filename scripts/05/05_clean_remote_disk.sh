#!/usr/bin/env bash
# ============================================================
# 05 层子步骤 05：远端磁盘清理（只清缓存和旧日志）
#
# 清什么：pip/uv/torch 缓存、__pycache__、*.pyc、/tmp 里的下载残片、
#         超过 3 份的旧 vllm_*.log；CLEAN_HF_CACHE=1 时额外清 HF 缓存。
# 绝不动：/data/models（权重）、/data/venv（环境）、/data/certs（证书）、
#         正在写的日志。清完打印前后 df 与 /data 占用 Top5，方便人工判断。
#
# 默认不执行，必须显式 --clean-disk。
# 实现：清理逻辑写成临时脚本，经 stdin 交给远端 bash（避免多层引号转义）。
# ============================================================
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ROOT
source "$ROOT/scripts/_lib/instance.sh"
inst_init

CLEAN_HF_CACHE="${CLEAN_HF_CACHE:-0}"

pf_sec "5. 远端磁盘清理"

STATUS="$(inst_status)"
if [[ -z "$STATUS" ]]; then
  pf_fail "实例不存在或查不到 —— 没有可清理的机器"
  inst_finish 05_05 "05_clean_remote_disk" "远端磁盘清理"
  exit 1
fi
if [[ "$STATUS" != "Running" ]]; then
  pf_warn "实例状态 $STATUS：脚本需要 SSH，先用 --start 起机"
  inst_finish 05_05 "05_clean_remote_disk" "远端磁盘清理"
  exit 1
fi

inst_require_not_busy || { inst_finish 05_05 "05_clean_remote_disk" "远端磁盘清理"; exit 1; }

CLEAN_SCRIPT="${FRAGMENT_DIR:-${TMPDIR:-/tmp}}/clean_remote.sh"
cat > "$CLEAN_SCRIPT" <<'EOS'
# 远端清理脚本：只碰缓存与旧日志
set -u
echo '== 清理前 =='
df -h /data 2>/dev/null | tail -1
echo '== 清理 =='
for d in /root/.cache/pip /root/.cache/uv /root/.cache/torch; do
  [ -d "$d" ] || continue
  sz="$(du -sm "$d" 2>/dev/null | awk '{print $1}')"
  if rm -rf "$d"; then echo "  已删 $d（${sz:-?} MB）"; fi
done
if find /data -maxdepth 4 -type d -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null; then
  echo '  已处理 __pycache__'
fi
n="$(find /data -maxdepth 6 -name '*.pyc' 2>/dev/null | wc -l | tr -d ' ')"
find /data -maxdepth 6 -name '*.pyc' -delete 2>/dev/null
echo "  已删 $n 个 .pyc"
old="$(ls -1t /data/logs/vllm_*.log 2>/dev/null | tail -n +4)"
if [ -n "$old" ]; then printf '%s\n' "$old" | xargs -r rm -f; echo '  已删多余 vllm 日志（保留最近 3 份）'; fi
rm -rf /tmp/pip-* /tmp/uv-* 2>/dev/null || true
if [ "${CLEAN_HF:-0}" = "1" ] && [ -d /root/.cache/huggingface ]; then
  rm -rf /root/.cache/huggingface && echo '  已删 HF 缓存'
fi
echo '== 清理后 =='
df -h /data 2>/dev/null | tail -1
echo '== /data 占用 Top5 =='
du -sm /data/* 2>/dev/null | sort -rn | head -5
exit 0
EOS

if [[ "$DRY_RUN" == "1" ]]; then
  _dry_note "清 pip/uv/torch 缓存 + __pycache__ + 旧 vllm 日志（CLEAN_HF=$CLEAN_HF_CACHE）"
fi

inst_confirm "清理远端缓存与旧日志（不动 /data/models、venv、certs）" || {
  pf_line "已取消，未做任何变更"
  inst_finish 05_05 "05_clean_remote_disk" "远端磁盘清理"
  exit 0
}

if [[ "$DRY_RUN" == "1" ]]; then
  inst_run_script "$CLEAN_SCRIPT" "CLEAN_HF=$CLEAN_HF_CACHE"
  pf_line "演练：未实际清理"
else
  if OUT="$(inst_run_script "$CLEAN_SCRIPT" "CLEAN_HF=$CLEAN_HF_CACHE" 2>&1)"; then
    printf '%s\n' "$OUT" | sed 's/^/  /'
    pf_ok "清理完成"
    inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_ACTION "clean-disk"
    inst_state_set "$INST_STATE_FILE" MAINTAIN_LAST_AT "$(date -Is)"
  else
    printf '%s\n' "$OUT" | tail -10 | sed 's/^/  /'
    pf_fail "清理命令执行失败（SSH 断开或权限问题）"
  fi
fi

inst_finish 05_05 "05_clean_remote_disk" "远端磁盘清理"
