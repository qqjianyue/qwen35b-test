#!/usr/bin/env bash
# ============================================================
# Qwen4-35B-A3B 测评 · 环境体检与硬件指纹记录
# 目的：把「可复现」所需的硬件状态固化下来（功耗上限 / PCIe 链路 / NUMA / 内存）
# 用法：bash scripts/server/01_verify_env.sh
# ============================================================
set -uo pipefail

DATA_DIR="${DATA_DIR:-/data}"
REPORT_DIR="${REPORT_DIR:-$DATA_DIR/reports}"
VENV_DIR="${VENV_DIR:-$DATA_DIR/venv}"
TS="$(date +%Y%m%d_%H%M%S)"
REPORT="$REPORT_DIR/env_${TS}.txt"
mkdir -p "$REPORT_DIR"

OK=0; WARN=0; FAIL=0
ok()   { printf '\033[1;32m  ✔\033[0m %s\n' "$*"; OK=$((OK+1)); }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*"; WARN=$((WARN+1)); }
fail() { printf '\033[1;31m  ✘\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
sec()  { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

exec > >(tee -a "$REPORT") 2>&1
echo "环境体检报告  $TS"
echo "主机: $(hostname)"

# ------------------------------------------------------------------ GPU
sec "GPU"
if command -v nvidia-smi >/dev/null 2>&1; then
  nvidia-smi || true
  GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
  GPU_MEM=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1)
  DRIVER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)
  POWER_LIMIT=$(nvidia-smi --query-gpu=power.limit --format=csv,noheader,nounits 2>/dev/null | head -1)
  PCIE_W=$(nvidia-smi -q 2>/dev/null | grep -i 'Link Width' | head -1 | tr -s ' ')

  echo "GPU 名称      : $GPU_NAME"
  echo "显存总量      : ${GPU_MEM} MiB"
  echo "驱动版本      : $DRIVER"
  echo "功耗上限      : ${POWER_LIMIT} W   ← 云上常被限，必须记录"
  echo "PCIe          : $PCIE_W"

  [[ "$GPU_NAME" == *L20* ]] && ok "GPU 为 L20（Ada Lovelace, SM 8.9）：支持 FP8 KV，不支持 NVFP4" \
                            || warn "GPU 非 L20：$GPU_NAME"
  if [[ -n "${POWER_LIMIT:-}" ]] && awk "BEGIN{exit !($POWER_LIMIT < 300)}"; then
    warn "功耗上限 ${POWER_LIMIT}W < 300W（标称 450W），性能数字会偏低，报告中必须注明"
  else
    ok "功耗上限 ${POWER_LIMIT}W 正常"
  fi
  echo "$PCIE_W" | grep -qi 'x16' && ok "PCIe 链路 x16" || warn "PCIe 链路可能不是 x16（部分平台是 x4，会拖慢 PLE 读取）"
else
  fail "nvidia-smi 不存在 —— 镜像可能没装 GPU 驱动，换「预装 NVIDIA 驱动」镜像"
fi

# ------------------------------------------------------------------ CUDA
sec "CUDA / 驱动工具链"
if command -v nvcc >/dev/null 2>&1; then
  nvcc --version | tail -2
  ok "nvcc 可用：$(nvcc --version | grep -o 'release [0-9.]*' | head -1)"
else
  warn "nvcc 不存在（驱动自带 runtime 通常也够用，但要装带编译工具的 cuda-12.8）"
fi

# ------------------------------------------------------------------ 内存
sec "主机内存"
free -g
MEM_TOTAL=$(free -g | awk '/^Mem:/{print $2}')
MEM_AVAIL=$(free -g | awk '/^Mem:/{print $7}')
echo "总内存 ${MEM_TOTAL} GiB / 可用 ${MEM_AVAIL} GiB"
if [[ "${MEM_TOTAL:-0}" -ge 64 ]]; then
  ok "主机内存 ≥ 64GB（PLE/n-gram 表 FP8 版需约 20GB，BF16 版需约 41GB）"
else
  fail "主机内存仅 ${MEM_TOTAL}GB：FP8 PLE 表可能放不下，请升级到 128GB 规格或换 bf16-ple 变体"
fi
SWAP=$(free -g | awk '/^Swap:/{print $2}')
[[ "${SWAP:-0}" -eq 0 ]] && ok "swap 已关闭" || warn "swap 开启（${SWAP}GB），模型加载时可能换页拖慢启动"

# ------------------------------------------------------------------ NUMA
sec "NUMA 拓扑"
if command -v numactl >/dev/null 2>&1; then
  numactl --hardware || true
  NUMA_NODES=$(numactl --hardware 2>/dev/null | grep -c 'available:' || echo 1)
  if [[ "${NUMA_NODES:-1}" -gt 1 ]]; then
    warn "多 NUMA node（${NUMA_NODES} 个）：PLE 表跨 node 访问会变慢，可考虑 numactl --cpunodebind=0 --membind=0（先确认单 node 内存足够）"
  else
    ok "单 NUMA node，无需绑核"
  fi
else
  warn "numactl 未安装（apt install numactl），无法确认 NUMA 拓扑"
fi

# ------------------------------------------------------------------ 磁盘
sec "磁盘"
df -h / 2>/dev/null
if mountpoint -q "$DATA_DIR" 2>/dev/null; then
  echo "  $DATA_DIR 是独立挂载点"
  DATA_AVAIL="$(df -BG "$DATA_DIR" 2>/dev/null | awk 'NR==2{gsub(/G/,"",$4);print $4}')"
else
  echo "  单盘模式：$DATA_DIR 是系统盘上的普通目录（不是独立数据盘）"
  DATA_AVAIL="$(df -BG / 2>/dev/null | awk 'NR==2{gsub(/G/,"",$4);print $4}')"
fi
if [[ "${DATA_AVAIL:-0}" -ge 60 ]]; then
  ok "可用 ${DATA_AVAIL} GiB（够放 45GB AWQ INT4 或 52GB 官方 FP8）"
else
  fail "可用仅 ${DATA_AVAIL:-0} GiB，不够放权重 —— 扩容系统盘或挂数据盘"
fi

# ---------------------------------------------------------------- 下载源
sec "下载源（优先阿里云）"
ALIYUN_PYPI="${ALIYUN_PYPI:-https://mirrors.aliyun.com/pypi/simple/}"
HF_ENDPOINT="${HF_ENDPOINT:-https://hf-mirror.com}"
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$1" 2>/dev/null || echo 000; }
for pair in "阿里云 pypi|$ALIYUN_PYPI/vllm/" \
            "ModelScope|https://www.modelscope.cn/api/v1/models/Qwen/Qwen4-35B-A3B-FP8" \
            "HF 镜像|$HF_ENDPOINT/Qwen/Qwen4-35B-A3B-FP8/resolve/main/config.json"; do
  nm="${pair%%|*}"; url="${pair#*|}"; code="$(http_code "$url")"
  case "$code" in
    200|301|302) ok "$nm 可达" ;;
    000)         fail "$nm 超时 —— $url" ;;
    *)           warn "$nm 返回 $code —— $url" ;;
  esac
done
echo "  PIP_INDEX_URL = ${PIP_INDEX_URL:-（未设置）}"
echo "  HF_ENDPOINT   = ${HF_ENDPOINT:-（未设置）}"
echo "  模型来源      = ModelScope 优先（见 02_download_model.sh）"

# ------------------------------------------------------------------ 运行时
sec "vLLM 运行时"
if [[ -x "$VENV_DIR/bin/python" ]]; then
  "$VENV_DIR/bin/python" - <<'PY'
try:
    import vllm, torch
    print("  vllm  :", vllm.__version__)
    print("  torch :", torch.__version__, "| cuda:", torch.version.cuda)
    try:
        from vllm.model_executor.models.registry import ModelRegistry
        archs = ModelRegistry.get_supported_archs()
        hit = [a for a in archs if "qwen4" in a.lower()]
        print("  Qwen4 架构支持:", hit if hit else "未找到（需升级 vLLM）")
    except Exception as e:
        print("  架构检查失败:", e)
    try:
        import modelscope
        print("  modelscope:", modelscope.__version__, "（权重下载用）")
    except Exception:
        print("  modelscope: 未安装")
except Exception as e:
    print("  vllm 未安装或导入失败:", e)
PY
else
  fail "venv 不存在：$VENV_DIR —— 先跑 00_bootstrap.sh"
fi

# ------------------------------------------------------------------ 汇总
sec "汇总"
echo "通过 $OK 项 / 警告 $WARN 项 / 失败 $FAIL 项"
echo "报告已保存：$REPORT"
[[ "$FAIL" -eq 0 ]] || echo "有失败项，请先修复再继续。"
exit 0
