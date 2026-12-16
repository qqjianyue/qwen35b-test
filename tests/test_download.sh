#!/usr/bin/env bash
# ============================================================
# 单元测试 · 通用直连下载器（_direct_download.py）
#
# 用本地桩服务冒充 ModelScope / HuggingFace 镜像，验证：
#   1. 文件清单解析（ms 与 hf 两种源）
#   2. 文件按清单下载下来，大小正确
#   3. 幂等：再跑一次不会重下（直接跳过）
#   4. 断点续传：文件被截断时能续上
#   5. --list-only 只列不下载
#   6. 内容逐字节正确（大小对但内容错也要能发现）
#   7. 续传回归：正式文件半截 + .part 存在 → 不得产出"大小对内容错"的文件
#   8. 自愈：dest 真前缀 + tmp 错位续传 → 能拼回正确内容
#   9. --verify 只校验不下载，并能检出大小不符
#  10. HF 源的 LFS sha256 校验（--hash-check），含"内容被改过但大小没变"的场景
#
# 全离线，不花钱。
# ============================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/.." && pwd)"
TEST_NAME="通用直连下载器"
# shellcheck source=./_testlib.sh
source "$TESTS_DIR/_testlib.sh"

trap 't_stop_stub; t_cleanup' EXIT
TEST_TMP="$(mktemp -d 2>/dev/null || mktemp -d -t qwen4msdl)"

DL="$ROOT/scripts/server/_direct_download.py"
PY_BIN="$(t_pick_python)"
if [[ -z "$PY_BIN" ]]; then
  t_skip "没有可用的 python"
  t_summary; exit $?
fi

PORTFILE="$TEST_TMP/port"
PORT="$(t_start_stub http "$PORTFILE" --hf-known "test/repo")"
if [[ -z "$PORT" ]]; then
  t_fail "桩服务没起来"; cat "$PORTFILE.log" 2>/dev/null; t_summary; exit 1
fi
API="http://127.0.0.1:$PORT"
t_ok "桩服务监听 $API"

DEST="$TEST_TMP/dl"

# ------------------------------------------------------------------ 1. 清单
t_head "文件清单（ModelScope 源）"
out="$("$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --list-only 2>&1)"
if [[ $? -eq 0 ]]; then
  t_ok "--list-only 退出码 0"
else
  t_fail "--list-only 失败"; echo "$out"
fi
t_assert_contains <(printf '%s' "$out") "model-00001-of-00002.bin" "清单里有第 1 个文件"
t_assert_contains <(printf '%s' "$out") "model-00002-of-00002.bin" "清单里有第 2 个文件"
t_assert_contains <(printf '%s' "$out") "共" "统计了总大小"
if [[ ! -d "$DEST" ]] || [[ -z "$(ls -A "$DEST" 2>/dev/null)" ]]; then
  t_ok "--list-only 没下载任何文件"
else
  t_fail "--list-only 却下载了文件"
fi

# ------------------------------------------------------------------ 1b. 清单（HF 源）
t_head "文件清单（HF 源，带 LFS sha256）"
out="$("$PY_BIN" "$DL" --provider hf --repo test/repo --revision main --local-dir "$DEST" --base-url "$API" --list-only 2>&1)"
if [[ $? -eq 0 ]]; then
  t_ok "--list-only 退出码 0"
else
  t_fail "--list-only 失败"; echo "$out"
fi
t_assert_contains <(printf '%s' "$out") "model-00001-of-00002.bin" "HF 清单里有第 1 个文件"
t_assert_contains <(printf '%s' "$out") "sha256=" "HF 清单给出了 sha256"

# ------------------------------------------------------------------ 2. 下载
t_head "实际下载"
out="$("$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --workers 4 2>&1)"
if [[ $? -eq 0 ]]; then
  t_ok "下载退出码 0"
else
  t_fail "下载失败"; echo "$out"
fi
t_assert_contains <(printf '%s' "$out") "完成" "打印了完成信息"

sz1=$(stat -c %s "$DEST/model-00001-of-00002.bin" 2>/dev/null || echo -1)
sz2=$(stat -c %s "$DEST/model-00002-of-00002.bin" 2>/dev/null || echo -1)
szc=$(stat -c %s "$DEST/config.json" 2>/dev/null || echo -1)
t_assert_eq "$sz1" "4096" "第 1 个文件大小正确"
t_assert_eq "$sz2" "8192" "第 2 个文件大小正确"
t_assert_eq "$szc" "64"   "config.json 大小正确"

# ------------------------------------------------------------------ 3. 幂等
t_head "幂等（已存在的文件直接跳过）"
mtime_before=$(stat -c %Y "$DEST/model-00001-of-00002.bin" 2>/dev/null || echo 0)
sleep 1.2
out="$("$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --workers 4 2>&1)"
mtime_after=$(stat -c %Y "$DEST/model-00001-of-00002.bin" 2>/dev/null || echo 0)
if [[ "$mtime_before" == "$mtime_after" ]]; then
  t_ok "重跑没有重下（修改时间没变）"
else
  t_fail "重跑又把文件重下了一遍"
fi

# ------------------------------------------------------------------ 4. 断点续传
t_head "断点续传"
printf 'xxx' > "$DEST/model-00001-of-00002.bin"   # 截断成 3 字节
out="$("$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --workers 4 2>&1)"
sz1b=$(stat -c %s "$DEST/model-00001-of-00002.bin" 2>/dev/null || echo -1)
t_assert_eq "$sz1b" "4096" "截断的文件被补全到正确大小"

# ------------------------------------------------------------------ 5. 坏文件
t_head "坏文件会被重下"
printf 'garbage-too-long' > "$DEST/model-00002-of-00002.bin"   # 比正确大小大
"$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --workers 4 >/dev/null 2>&1
sz2b=$(stat -c %s "$DEST/model-00002-of-00002.bin" 2>/dev/null || echo -1)
t_assert_eq "$sz2b" "8192" "超长的坏文件被重下成正确大小"

# ------------------------------------------------------------------ 6. 内容正确性
# 旧版 bug：续传偏移错位 -> 文件"大小对、开头缺字节"。
# 所以只查大小是不够的，必须逐字节比对。
t_head "内容逐字节正确（大小对但内容错也要能发现）"
check_payload() {   # $1=文件名 $2=期望大小
  "$PY_BIN" - "$DEST/$1" "$2" <<'PYEOF'
import sys
path, size = sys.argv[1], int(sys.argv[2])
name = path.replace("\\", "/").split("/")[-1]
seed = sum((i + 1) * ord(c) for i, c in enumerate(name)) % 251
want = bytes((seed + i) % 256 for i in range(size))
try:
    got = open(path, "rb").read()
except OSError:
    print("MISSING"); raise SystemExit(0)
print("OK" if got == want else f"MISMATCH(got {len(got)}B, first={got[:8].hex()})")
PYEOF
}
r=$(check_payload "model-00001-of-00002.bin" 4096)
t_assert_eq "$r" "OK" "第 1 个文件内容与源一致"
r=$(check_payload "model-00002-of-00002.bin" 8192)
t_assert_eq "$r" "OK" "第 2 个文件内容与源一致"

# ------------------------------------------------------------------ 7. 续传回归
# 场景还原线上事故：正式文件是"半截"（异常时被改名而来），同时 .part 也在。
# 正确行为：正式文件当垃圾丢掉，从 .part 续传完，内容必须逐字节正确。
t_head "续传回归：正式文件半截 + .part 存在"
rm -f "$DEST/model-00001-of-00002.bin" "$DEST/model-00001-of-00002.bin.part"
"$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --workers 1 >/dev/null 2>&1
# 手工造出事故现场：正式文件=前 100 字节但内容是垃圾，.part=从 100 字节处的正确续传
"$PY_BIN" - "$DEST" <<'PYEOF'
import sys, os
d = sys.argv[1]
name = "model-00001-of-00002.bin"
size = 4096
seed = sum((i + 1) * ord(c) for i, c in enumerate(name)) % 251
full = bytes((seed + i) % 256 for i in range(size))
open(os.path.join(d, name), "wb").write(b"\xde\xad\xbe\xef" * 25)   # 100 字节垃圾
open(os.path.join(d, name + ".part"), "wb").write(full[100:1500])       # 从 100 处续
PYEOF
out="$("$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --workers 1 2>&1)"
sz1c=$(stat -c %s "$DEST/model-00001-of-00002.bin" 2>/dev/null || echo -1)
t_assert_eq "$sz1c" "4096" "重跑后大小正确"
r=$(check_payload "model-00001-of-00002.bin" 4096)
t_assert_eq "$r" "OK" "重跑后内容逐字节正确（没有被续传偏移污染）"
if [[ -f "$DEST/model-00001-of-00002.bin.part" ]]; then
  t_fail "完成后 .part 没有被清理"
else
  t_ok "完成后 .part 被清理"
fi

# ------------------------------------------------------------------ 8. 自愈
# 线上事故的真实现场：正式文件是真前缀 [0,X)，.part 从偏移 X 才开始。
# 正确行为：两段各自向源站核对，对得上就拼起来续传，内容必须逐字节正确。
t_head "自愈：dest 真前缀 + tmp 错位续传"
rm -f "$DEST/model-00002-of-00002.bin" "$DEST/model-00002-of-00002.bin.part"
"$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --workers 1 >/dev/null 2>&1
"$PY_BIN" - "$DEST" <<'PYEOF'
import sys, os
d = sys.argv[1]
name = "model-00002-of-00002.bin"
size = 8192
seed = sum((i + 1) * ord(c) for i, c in enumerate(name)) % 251
full = bytes((seed + i) % 256 for i in range(size))
open(os.path.join(d, name), "wb").write(full[:100])            # 真前缀
open(os.path.join(d, name + ".part"), "wb").write(full[100:2000])  # 从 100 处续
PYEOF
out="$("$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --workers 1 2>&1)"
sz2c=$(stat -c %s "$DEST/model-00002-of-00002.bin" 2>/dev/null || echo -1)
t_assert_eq "$sz2c" "8192" "自愈后大小正确"
r=$(check_payload "model-00002-of-00002.bin" 8192)
t_assert_eq "$r" "OK" "自愈后内容逐字节正确"

# ------------------------------------------------------------------ 9. --verify
t_head "--verify 只校验不下载"
out="$("$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --verify 2>&1)"
rc=$?
if [[ $rc -eq 0 ]]; then
  t_ok "--verify 在文件完整时退出码 0"
else
  t_fail "--verify 在文件完整时退出码非 0"; echo "$out"
fi
t_assert_contains <(printf '%s' "$out") "全部文件校验通过" "报告了完整性结论"
printf 'short' > "$DEST/config.json"      # 故意写小
out="$("$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --verify 2>&1)"
rc=$?
if [[ $rc -ne 0 ]]; then
  t_ok "--verify 检出大小不符的文件（退出码 $rc）"
else
  t_fail "--verify 漏掉了大小不符的文件"
fi
t_assert_contains <(printf '%s' "$out") "config.json" "点名了出问题的文件"
"$PY_BIN" "$DL" --provider ms --repo test/repo --local-dir "$DEST" --base-url "$API" --workers 4 >/dev/null 2>&1

# ------------------------------------------------------------------ 10. HF sha256
t_head "HF 源：LFS sha256 校验"
DEST_HF="$TEST_TMP/dl_hf"
out="$("$PY_BIN" "$DL" --provider hf --repo test/repo --revision main --local-dir "$DEST_HF" --base-url "$API" --workers 4 2>&1)"
if [[ $? -eq 0 ]]; then
  t_ok "HF 源下载退出码 0"
else
  t_fail "HF 源下载失败"; echo "$out"
fi
out="$("$PY_BIN" "$DL" --provider hf --repo test/repo --revision main --local-dir "$DEST_HF" --base-url "$API" --verify --hash-check 2>&1)"
rc=$?
if [[ $rc -eq 0 ]]; then
  t_ok "--verify --hash-check 在内容正确时退出码 0"
else
  t_fail "--verify --hash-check 在内容正确时退出码非 0"; echo "$out"
fi
t_assert_contains <(printf '%s' "$out") "sha256" "报告里体现了哈希校验"

# 改一个字节：大小不变，内容变了 —— 只有哈希校验才能发现
"$PY_BIN" - "$DEST_HF/model-00001-of-00002.bin" <<'PYEOF'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
b[100] = (b[100] + 1) % 256
open(p, "wb").write(bytes(b))
PYEOF
out="$("$PY_BIN" "$DL" --provider hf --repo test/repo --revision main --local-dir "$DEST_HF" --base-url "$API" --verify --hash-check 2>&1)"
rc=$?
if [[ $rc -ne 0 ]]; then
  t_ok "--hash-check 检出'大小对但内容被改过'的文件（退出码 $rc）"
else
  t_fail "--hash-check 漏掉了内容被改过的文件"
fi
t_assert_contains <(printf '%s' "$out") "sha256 不符" "点名了哈希不符的文件"

t_summary
