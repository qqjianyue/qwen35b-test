#!/usr/bin/env bash
# ============================================================
# Qwen4-35B-A3B 测评 · 第 3 步 A：运行前提校验（只读，不装任何东西）
#
# 目的：在动手装环境之前，把「到底能不能跑」的前置条件逐条查清楚，
#       免得装到一半才发现某个源不通、驱动不对、盘不够。
#
# 检查项：
#   1. 主机   CPU 核数/型号、NUMA、内存、swap
#   2. 磁盘   单盘模式下的可用空间（放两套权重 + venv）
#   3. GPU    nvidia-smi、型号、显存、驱动版本、计算能力（FP8 要 SM ≥ 8.9）
#   4. CUDA   nvcc 与 /usr/local/cuda-* 目录
#   5. 工具链 python3 / curl / wget / git / gcc / make / uv
#   6. 下载源 阿里云 pypi、阿里云 apt、hf-mirror、modelscope、github、pytorch
#   7. DNS
#
# 用法：
#   bash scripts/server/00_preflight.sh            # 全查
#   bash scripts/server/00_preflight.sh --net-only # 只查网络与源
#
# 退出码：0 = 没有失败项；1 = 有失败项
# ============================================================
set -uo pipefail

DATA_DIR="${DATA_DIR:-/data}"
MIN_DISK_GIB="${MIN_DISK_GIB:-120}"     # 两套权重 98G + venv 15G + 系统 10G
MIN_MEM_GIB="${MIN_MEM_GIB:-96}"        # PLE n-gram 表 FP8 版约 20G，BF16 版约 41G

NET_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --net-only) NET_ONLY=1; shift ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

OK=0; WARN=0; FAIL=0
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; OK=$((OK+1)); }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; WARN=$((WARN+1)); }
fail() { printf '  \033[1;31m✘\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
sec()  { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

# ---------------------------------------------------------------- 网络与下载源
# 全部优先阿里云自己的源
ALIYUN_PYPI="${ALIYUN_PYPI:-https://mirrors.aliyun.com/pypi/simple/}"
ALIYUN_APT="${ALIYUN_APT:-https://mirrors.aliyun.com/ubuntu}"
HF_ENDPOINT="${HF_ENDPOINT:-https://hf-mirror.com}"
MODELSCOPE="${MODELSCOPE:-https://www.modelscope.cn}"
PYTORCH_INDEX="${PYTORCH_INDEX:-https://download.pytorch.org/whl/cu128}"

http_code() {  # $1=url  打印状态码（超时算 000）
  curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$1" 2>/dev/null || echo 000
}

check_net() {
  sec "网络与下载源（优先阿里云）"
  local name="$1" url="$2" code
  code="$(http_code "$url")"
  if [[ "$code" == "200" || "$code" == "301" || "$code" == "302" ]]; then
    ok "$name —— $url"
  elif [[ "$code" == "000" ]]; then
    fail "$name 超时 —— $url"
  else
    warn "$name 返回 $code —— $url"
  fi
}

check_net "阿里云 pypi 索引"        "$ALIYUN_PYPI"
check_net "阿里云 pypi (vllm)"      "$ALIYUN_PYPI/vllm/"
check_net "阿里云 pypi (torch)"     "$ALIYUN_PYPI/torch/"
check_net "阿里云 ubuntu apt 源"    "$ALIYUN_APT/dists/jammy/Release"
check_net "ModelScope"              "$MODELSCOPE/api/v1/models/Qwen/Qwen4-35B-A3B-FP8"
check_net "HF 镜像 (hf-mirror)"     "$HF_ENDPOINT/Qwen/Qwen4-35B-A3B-FP8/resolve/main/config.json"
check_net "PyTorch cu128 索引"      "$PYTORCH_INDEX"
check_net "GitHub (uv / Python 发行版)" "https://github.com/"

sec "DNS"
for h in mirrors.aliyun.com www.modelscope.cn hf-mirror.com download.pytorch.org; do
  if getent hosts "$h" >/dev/null 2>&1; then
    ok "$h 解析正常"
  else
    fail "$h 解析失败"
  fi
done

if [[ "$NET_ONLY" -eq 1 ]]; then
  sec "汇总"
  echo "  ✔ 通过 $OK　! 提醒 $WARN　✘ 失败 $FAIL"
  [[ "$FAIL" -eq 0 ]] || exit 1
  exit 0
fi

# ---------------------------------------------------------------- 主机
sec "主机"
CPU_MODEL="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | sed 's/.*: //' | head -1)"
NCPU="$(nproc 2>/dev/null || echo 0)"
echo "  CPU   : ${CPU_MODEL:-未知} × ${NCPU} 核"
if [[ "${NCPU:-0}" -ge 8 ]]; then
  ok "vCPU ${NCPU} 核（够跑 35B MoE 的 CPU 侧采样）"
else
  fail "vCPU 只有 ${NCPU} 核"
fi
if command -v numactl >/dev/null 2>&1; then
  NUMA_NODES="$(numactl --hardware 2>/dev/null | grep -c 'available:')"
  if [[ "${NUMA_NODES:-1}" -gt 1 ]]; then
    warn "多 NUMA node（${NUMA_NODES} 个）—— PLE 表跨 node 访问会变慢，考虑绑核"
  else
    ok "单 NUMA node，无需绑核"
  fi
else
  warn "numactl 未安装（bootstrap 会装）"
fi

MEM_TOTAL="$(free -g 2>/dev/null | awk '/^Mem:/{print $2}')"
MEM_AVAIL="$(free -g 2>/dev/null | awk '/^Mem:/{print $7}')"
echo "  内存  : ${MEM_TOTAL:-?} GiB 总量 / ${MEM_AVAIL:-?} GiB 可用"
if [[ "${MEM_TOTAL:-0}" -ge "$MIN_MEM_GIB" ]]; then
  ok "内存 ≥ ${MIN_MEM_GIB} GiB（PLE n-gram 表放得下）"
else
  fail "内存仅 ${MEM_TOTAL:-0} GiB < ${MIN_MEM_GIB} GiB —— FP8 PLE 表可能放不下"
fi
SWAP="$(free -g 2>/dev/null | awk '/^Swap:/{print $2}')"
[[ "${SWAP:-0}" -eq 0 ]] && ok "swap 已关闭" || warn "swap 开启（${SWAP}G），加载模型时可能换页"

# ---------------------------------------------------------------- 磁盘
sec "磁盘"
if mountpoint -q "$DATA_DIR" 2>/dev/null; then
  ok "$DATA_DIR 是独立挂载点"
  DISK_AVAIL="$(df -BG "$DATA_DIR" 2>/dev/null | awk 'NR==2{gsub(/G/,"",$4);print $4}')"
else
  warn "$DATA_DIR 不是独立挂载点 —— 单盘方案（权重/venv 都在系统盘上）"
  DISK_AVAIL="$(df -BG / 2>/dev/null | awk 'NR==2{gsub(/G/,"",$4);print $4}')"
fi
echo "  可用  : ${DISK_AVAIL:-?} GiB"
if [[ "${DISK_AVAIL:-0}" -ge "$MIN_DISK_GIB" ]]; then
  ok "可用 ${DISK_AVAIL} GiB ≥ ${MIN_DISK_GIB} GiB（两套权重 + venv + 报告）"
else
  fail "可用仅 ${DISK_AVAIL:-0} GiB < ${MIN_DISK_GIB} GiB —— 扩容系统盘或挂数据盘"
fi

# ---------------------------------------------------------------- GPU
sec "GPU"
if ! command -v nvidia-smi >/dev/null 2>&1; then
  fail "nvidia-smi 不存在 —— 镜像没带驱动，换「预装 NVIDIA 驱动 + CUDA」的镜像"
else
  GPU_NAME="$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)"
  GPU_MEM="$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1)"
  DRIVER="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)"
  CC="$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -1)"
  echo "  型号  : $GPU_NAME"
  echo "  显存  : ${GPU_MEM} MiB"
  echo "  驱动  : $DRIVER"
  echo "  计算能力: ${CC:-未知}"
  if [[ "$GPU_NAME" == *L20* ]]; then
    ok "L20 / Ada Lovelace —— 支持 FP8 KV cache（不支持 NVFP4）"
  else
    warn "GPU 是 $GPU_NAME —— 本项目按 L20（SM 8.9）标定，其它卡数据不可直接对比"
  fi
  if [[ -n "${CC:-}" ]]; then
    MAJ="${CC%%.*}"
    if [[ "$MAJ" -ge 9 ]]; then
      ok "计算能力 $CC ≥ 9.0 —— 额外支持 NVFP4 KV cache"
    elif [[ "$MAJ" -eq 8 && "${CC##*.}" -ge 9 ]]; then
      ok "计算能力 $CC ≥ 8.9 —— 支持 FP8 KV cache"
    else
      fail "计算能力 $CC < 8.9 —— 不支持 FP8 KV cache，只能退 W8A16"
    fi
  fi
  if [[ "${GPU_MEM:-0}" -ge 45000 ]]; then
    ok "显存 ${GPU_MEM} MiB —— FP8 权重(37G)和 AWQ INT4(25G)都放得下"
  else
    warn "显存只有 ${GPU_MEM} MiB —— FP8 权重放不下，只能跑 INT4 量化档"
  fi
fi

# ---------------------------------------------------------------- CUDA
sec "CUDA"
if command -v nvcc >/dev/null 2>&1; then
  ok "nvcc：$(nvcc --version 2>/dev/null | grep -o 'release [0-9.]*' | head -1)"
else
  warn "nvcc 不在 PATH —— 找 /usr/local/cuda-*/bin/nvcc，或把软链加到 PATH"
fi
for d in /usr/local/cuda-*; do
  [[ -d "$d" ]] && echo "  发现 $d"
done

# ---------------------------------------------------------------- 工具链
sec "工具链"
for c in python3 curl wget git gcc make tar; do
  if command -v "$c" >/dev/null 2>&1; then
    ok "$c：$(command -v "$c")"
  else
    warn "$c 缺失（bootstrap 会用 apt 装）"
  fi
done
PYV="$(python3 -V 2>&1 | awk '{print $2}')"
echo "  python3 : ${PYV:-未知}"
if command -v uv >/dev/null 2>&1; then
  ok "uv：$(uv --version 2>/dev/null)"
else
  warn "uv 未安装（bootstrap 会装）"
fi

# ---------------------------------------------------------------- 汇总
sec "汇总"
echo "  ✔ 通过 $OK　! 提醒 $WARN　✘ 失败 $FAIL"
if [[ "$FAIL" -gt 0 ]]; then
  echo
  echo "  有失败项 —— 先解决再跑 00_bootstrap.sh："
  echo "    · 驱动/显存不对 → 换「预装 NVIDIA 驱动 + CUDA」的镜像"
  echo "    · 内存不够      → 换更大规格（PLE 表放主机内存）"
  echo "    · 盘不够        → 扩容系统盘或挂数据盘"
  echo "    · 源不通        → 跑 00_bootstrap.sh 会自动切阿里云源"
  exit 1
fi
echo
echo "  前提齐全，可以跑：bash scripts/server/00_bootstrap.sh"
exit 0
