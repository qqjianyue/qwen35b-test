#!/usr/bin/env bash
# ============================================================
# Qwen4-35B-A3B 测评 · 第 3 步 B：环境与依赖安装（阿里云源优先）
#
# 目标机：阿里云 ECS ecs.gn8is.4xlarge（L20 48GB / 16 vCPU / 128GiB）
# 特点：全部依赖优先从阿里云自己的镜像站拉，国内速度快、不依赖境外网络。
#
#   apt      → mirrors.aliyun.com（云内还有 mirrors.cloud.aliyuncs.com 更快）
#   pip/uv   → mirrors.aliyun.com/pypi/simple
#   torch    → 同一个阿里云 pypi 索引（PyPI 的 torch 自带 CUDA 构建）
#   权重     → ModelScope（见 02_download_model.sh）
#
# 幂等：重复跑安全。已有 venv / 已装 vllm 会跳过。
#
# 用法：
#   bash scripts/server/00_bootstrap.sh
#   bash scripts/server/00_bootstrap.sh --skip-apt     # 跳过 apt（源已配好时）
#   bash scripts/server/00_bootstrap.sh --python 3.10  # 指定 Python 版本
# ============================================================
set -euo pipefail

DATA_DIR="${DATA_DIR:-/data}"
VENV_DIR="${VENV_DIR:-$DATA_DIR/venv}"
MODEL_DIR="${MODEL_DIR:-$DATA_DIR/models}"
REPORT_DIR="${REPORT_DIR:-$DATA_DIR/reports}"
LOG_DIR="${LOG_DIR:-$DATA_DIR/logs}"

# ---------------- 可调项（都指向阿里云）----------------
ALIYUN_APT_MIRROR="${ALIYUN_APT_MIRROR:-https://mirrors.aliyun.com/ubuntu}"
ALIYUN_APT_INTERNAL="${ALIYUN_APT_INTERNAL:-http://mirrors.cloud.aliyuncs.com/ubuntu}"
ALIYUN_PYPI="${ALIYUN_PYPI:-https://mirrors.aliyun.com/pypi/simple/}"
PYPI_OFFICIAL="${PYPI_OFFICIAL:-https://pypi.org/simple/}"
PYTORCH_INDEX="${PYTORCH_INDEX:-https://download.pytorch.org/whl/cu128}"
HF_ENDPOINT="${HF_ENDPOINT:-https://hf-mirror.com}"
TORCH_BACKEND="${TORCH_BACKEND:-cu128}"
PYTHON_VERSION="${PYTHON_VERSION:-3.11}"
# python-build-standalone 镜像（uv 拉解释器用）。
# 实测（2026-12-12）：nju / tuna / aliyun 的 github-release 路径都是 404，
#                     USTC 的能用（302）；github.com 本身在这台机器上连不通。
PY_MIRRORS=(
  "https://mirrors.ustc.edu.cn/github-release/astral-sh/python-build-standalone/releases/download"
  "https://mirror.nju.edu.cn/github-release/astral-sh/python-build-standalone/releases/download"
)
SKIP_APT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-apt) SKIP_APT=1; shift ;;
    --python)   PYTHON_VERSION="$2"; shift 2 ;;
    -h|--help)  sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m[bootstrap]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[bootstrap] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

[[ "${EUID:-$(id -u)}" -eq 0 ]] || die "请用 root 运行（sudo bash scripts/server/00_bootstrap.sh）"

# ---------------------------------------------------------------- 1. 目录与磁盘
step "1/8 目录与磁盘"
if mountpoint -q "$DATA_DIR" 2>/dev/null; then
  ok "$DATA_DIR 是独立挂载点"
else
  # 单盘方案：系统盘取消「随实例释放」，$DATA_DIR 只是系统盘上的普通目录
  FREE_GIB="$(df -BG / 2>/dev/null | awk 'NR==2{gsub(/G/,"",$4);print $4}')"
  ok "单盘模式：$DATA_DIR 是系统盘上的目录，可用 ${FREE_GIB} GiB"
  if [[ "${FREE_GIB:-0}" -lt 120 ]]; then
    warn "可用 ${FREE_GIB} GiB < 120 GiB，不够放两套权重（98G）+ venv（15G）"
    warn "  处理：a) 扩容系统盘到 200GiB  b) 挂独立数据盘到 $DATA_DIR"
  fi
fi
mkdir -p "$MODEL_DIR" "$REPORT_DIR" "$LOG_DIR" "$VENV_DIR"
ok "目录就绪：$MODEL_DIR / $REPORT_DIR / $LOG_DIR / $VENV_DIR"

# ---------------------------------------------------------------- 2. 环境变量（持久化）
step "2/8 写全局环境变量 /etc/profile.d/qwen4-env.sh"
cat > /etc/profile.d/qwen4-env.sh <<EOF
# Qwen4-35B-A3B 测评环境变量（由 00_bootstrap.sh 生成）
export PIP_INDEX_URL=$ALIYUN_PYPI
export UV_INDEX_URL=$ALIYUN_PYPI
export UV_PYTHON_INSTALL_MIRROR=${PY_MIRRORS[0]}
export HF_ENDPOINT=$HF_ENDPOINT
export HF_HUB_ENABLE_HF_TRANSFER=1
export MODELSCOPE_CACHE=/data/.cache/modelscope
export MODELSCOPE_DOMAIN=www.modelscope.cn

# --- CUDA 选择（镜像里 /etc/profile.d/cuda.sh 默认指向 12.8，早于本文件加载）---
# torch 是 cu13x 的 wheel，自带 CUDA 运行时；只需要把 **JIT 用的 nvcc / 头文件**对齐到 13.0，
# 否则 AWQ/Marlin、flashinfer 编译时报
#   "CUDA compiler and CUDA toolkit headers are incompatible"
if [ -d /usr/local/cuda-13.0 ]; then
  export CUDA_HOME=/usr/local/cuda-13.0
fi
# 镜像的 cuda.sh 会往 LD_LIBRARY_PATH 塞 /usr/local/cuda/lib64（12.8 的 libcudart），
# 那会盖在 torch 自带的 cu13 运行时前面 → 摘掉它。
if [ -n "\${LD_LIBRARY_PATH:-}" ]; then
  export LD_LIBRARY_PATH="\$(printf '%s' "\$LD_LIBRARY_PATH" | tr ':' '\n' \
    | grep -v '^/usr/local/cuda/lib64$' | paste -sd: -)"
fi
# PATH：CUDA 13.0 的 bin 放在 venv 之前 —— 否则 venv 里 pip 装的 nvcc(13.5) 会抢到 bare nvcc，
# 而它的头文件不是 CUDA_HOME 布局，JIT 仍会报版本不一致。python 只存在于 venv/bin，不受影响。
export PATH=\${CUDA_HOME:+\$CUDA_HOME/bin}:/data/venv/bin:/usr/local/cuda/bin:\$HOME/.local/bin:\$PATH
EOF
chmod +x /etc/profile.d/qwen4-env.sh
ok "已写入 /etc/profile.d/qwen4-env.sh"
# shellcheck disable=SC1091
source /etc/profile.d/qwen4-env.sh
ok "PIP/UV 索引 → $ALIYUN_PYPI"
ok "Python 解释器镜像 → ${PY_MIRRORS[0]}"
ok "HF 端点    → $HF_ENDPOINT"
ok "权重走 ModelScope（见 02_download_model.sh）"

# ---------------------------------------------------------------- 3. apt 源
if [[ "$SKIP_APT" -eq 0 ]]; then
  step "3/8 apt 源 → 阿里云"
  if grep -rqs "mirrors.aliyun.com/ubuntu\|mirrors.cloud.aliyuncs.com/ubuntu" /etc/apt/ 2>/dev/null; then
    ok "当前 apt 源已指向阿里云"
  else
    warn "把 apt 源切到阿里云"
    cp /etc/apt/sources.list "/etc/apt/sources.list.bak.$(date +%s)" 2>/dev/null || true
    {
      echo "deb $ALIYUN_APT_MIRROR jammy main restricted universe multiverse"
      echo "deb $ALIYUN_APT_MIRROR jammy-updates main restricted universe multiverse"
      echo "deb $ALIYUN_APT_MIRROR jammy-backports main restricted universe multiverse"
      echo "deb $ALIYUN_APT_MIRROR jammy-security main restricted universe multiverse"
    } > /etc/apt/sources.list
    # 阿里云 ECS 内网镜像更快，能通就用它
    if curl -s -o /dev/null --max-time 5 "$ALIYUN_APT_INTERNAL/dists/jammy/Release" 2>/dev/null; then
      ok "内网镜像可达 → 用 $ALIYUN_APT_INTERNAL"
      sed -i "s|$ALIYUN_APT_MIRROR|$ALIYUN_APT_INTERNAL|g" /etc/apt/sources.list
    else
      warn "内网镜像不通，用公网 $ALIYUN_APT_MIRROR"
    fi
  fi
  log "  apt-get update ..."
  DEBIAN_FRONTEND=noninteractive apt-get update -qq 2>&1 | tail -3 || warn "apt update 有告警"
  ok "apt 源就绪"
else
  step "3/8 apt 源 —— 跳过（--skip-apt）"
fi

# ---------------------------------------------------------------- 4. 内核参数 / ulimit
step "4/8 内核参数与 ulimit"
cat > /etc/sysctl.d/99-qwen4.conf <<'EOF'
# Qwen4-35B-A3B 推理调优
# overcommit_memory: vLLM 需要超量申请内存（PLE/n-gram 表 pinned 到主机内存）
vm.overcommit_memory=1
# swappiness: 尽量不换页，PLE 表常驻内存
vm.swappiness=1
# max_map_count: 大规模 mmap 需求
vm.max_map_count=262144
EOF
sysctl -p /etc/sysctl.d/99-qwen4.conf >/dev/null 2>&1 || warn "sysctl 应用失败（容器里可能受限）"
ok "sysctl 已写入（overcommit_memory=1 / swappiness=1 / max_map_count=262144）"
if ! grep -q '^\* soft nofile 65535' /etc/security/limits.conf 2>/dev/null; then
  cat >> /etc/security/limits.conf <<'EOF'

* soft nofile 65535
* hard nofile 65535
EOF
fi
ulimit -n 65535 2>/dev/null || warn "当前 shell 的 nofile 没提上去，重新登录后生效"
ok "nofile 65535"

# ---------------------------------------------------------------- 5. 基础包
if [[ "$SKIP_APT" -eq 0 ]]; then
  step "5/8 基础工具（apt）"
  NEED=(ca-certificates curl wget git gcc g++ make numactl lsb-release aria2 unzip python3-dev python3-pip)
  MISSING=()
  for p in "${NEED[@]}"; do
    dpkg -s "$p" >/dev/null 2>&1 || MISSING+=("$p")
  done
  if [[ ${#MISSING[@]} -gt 0 ]]; then
    log "  安装：${MISSING[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${MISSING[@]}" >/dev/null 2>&1 \
      || warn "部分包装不上（不阻塞，缺的用 pip 补）"
  fi
  ok "基础工具就绪：$(command -v numactl >/dev/null && echo 'numactl ✓' || echo 'numactl ✗') aria2c=$(command -v aria2c >/dev/null && echo ✓ || echo ✗)"
else
  step "5/8 基础工具 —— 跳过（--skip-apt）"
fi

# ---------------------------------------------------------------- 6. uv + venv
step "6/8 uv 与 venv（Python $PYTHON_VERSION）"
export PATH="$HOME/.local/bin:$PATH"
if ! command -v uv >/dev/null 2>&1; then
  log "  装 uv ..."
  if curl -LsSf https://astral.sh/uv/install.sh | sh >/tmp/uv-install.log 2>&1; then
    ok "uv 安装完成：$(uv --version 2>/dev/null)"
  else
    warn "astral.sh 安装脚本失败，改用阿里云 pypi 装"
    python3 -m pip install -q --index-url "$ALIYUN_PYPI" uv && ok "uv 通过阿里云 pypi 装好了"
  fi
  export PATH="$HOME/.local/bin:$PATH"
fi
command -v uv >/dev/null 2>&1 || die "uv 安装失败 —— 检查 https://astral.sh/uv/install.sh 或 https://mirrors.aliyun.com/pypi/simple/uv/"
ok "uv：$(uv --version 2>/dev/null)"

if [[ ! -x "$VENV_DIR/bin/python" ]]; then
  log "  创建 venv（Python $PYTHON_VERSION）..."
  VENV_OK=0
  for m in "${PY_MIRRORS[@]}"; do
    export UV_PYTHON_INSTALL_MIRROR="$m"
    log "    试镜像 $m"
    if uv venv --python "$PYTHON_VERSION" "$VENV_DIR" >/tmp/uvvenv.log 2>&1; then
      VENV_OK=1; break
    fi
    tail -2 /tmp/uvvenv.log | sed 's/^/      /'
    rm -rf "$VENV_DIR"          # 失败会留下半个 venv，清掉再试下一个
  done
  if [[ "$VENV_OK" -eq 0 ]]; then
    warn "所有镜像都拉不到 Python $PYTHON_VERSION，回退系统 Python 3.10"
    rm -rf "$VENV_DIR"
    uv venv --python 3.10 "$VENV_DIR" 2>&1 | tail -2 || die "venv 创建失败"
  fi
else
  ok "venv 已存在，跳过创建"
fi
VENV_PY="$VENV_DIR/bin/python"
[[ -x "$VENV_PY" ]] || die "venv python 不存在：$VENV_PY"
ok "Python：$("$VENV_PY" -V 2>&1)"

# ---------------------------------------------------------------- 7. vLLM
step "7/8 vLLM"
VLLM_OK=0
if "$VENV_PY" -c "import vllm" >/dev/null 2>&1; then
  ok "vLLM 已安装，跳过"
  VLLM_OK=1
else
  # ★ 索引策略（2026-12-12 实测踩坑）：
  #   环境里同时挂着 UV_EXTRA_INDEX_URL(PyTorch cu128) 或 UV_DEFAULT_INDEX 时，
  #   uv 解析 vllm 会报 "there are no versions of vllm"，
  #   而阿里云 pypi 明明有（实测能解析出 vllm==0.31.0）。
  #   → 每次安装都显式 --index-url，并把这两个变量从环境里摘掉。
  uv_install() {   # $1=index  其余=uv 参数
    local idx="$1"; shift
    env -u UV_EXTRA_INDEX_URL -u UV_DEFAULT_INDEX \
        uv pip install --python "$VENV_PY" --index-url "$idx" "$@"
  }
  try_install() {  # $1=说明  $2=index  其余=uv 参数
    local label="$1" idx="$2"; shift 2
    log "  → $label"
    local out="" rc=0
    out="$(uv_install "$idx" "$@" 2>&1)" || rc=$?
    printf '%s\n' "$out" | tail -6
    return $rc
  }

  # 阶梯 1：阿里云 pypi（主）
  if try_install "阿里云 pypi（主）" "$ALIYUN_PYPI" vllm; then
    VLLM_OK=1
  else
    # 阶梯 2：阿里云 + pypi.org 双索引 + unsafe-best-match
    warn "阿里云单索引失败，试双索引（阿里云 + pypi.org）"
    if try_install "阿里云 + pypi.org" "$ALIYUN_PYPI" \
         --extra-index-url "$PYPI_OFFICIAL" --index-strategy unsafe-best-match vllm; then
      VLLM_OK=1
    else
      # 阶梯 3：pypi.org 直连
      warn "双索引还失败，试 pypi.org 直连"
      if try_install "pypi.org 直连" "$PYPI_OFFICIAL" vllm; then
        VLLM_OK=1
      else
        # 阶梯 4：nightly（Qwen4 可能还没进 release）
        warn "稳定版全失败，试 nightly（wheels.vllm.ai）"
        if try_install "nightly" "$ALIYUN_PYPI" \
             --pre --extra-index-url https://wheels.vllm.ai/nightly \
             --index-strategy unsafe-best-match vllm; then
          VLLM_OK=1
        fi
      fi
    fi
  fi
fi
[[ "$VLLM_OK" -eq 1 ]] || die "vLLM 安装失败 —— 手动查：
  env -u UV_EXTRA_INDEX_URL -u UV_DEFAULT_INDEX uv pip install --python $VENV_PY --index-url $ALIYUN_PYPI vllm"

# ---- torch / CUDA 自检与修复（PyPI 默认 torch 自带 CUDA 构建，不一定匹配镜像里的 CUDA）
log "  检查 torch 能不能看到 GPU ..."
if ! "$VENV_PY" -c "import torch,sys; sys.exit(0 if torch.cuda.is_available() else 1)" 2>/dev/null; then
  warn "torch 看不到 GPU —— 从 PyTorch $TORCH_BACKEND 索引重装 torch"
  env -u UV_EXTRA_INDEX_URL -u UV_DEFAULT_INDEX \
    uv pip install --python "$VENV_PY" --index-url "$PYTORCH_INDEX" --reinstall torch 2>&1 | tail -4 \
    || warn "torch 重装失败（后面能力自检会再报）"
fi

log "  补充依赖（modelscope / huggingface_hub / hf_transfer / openai / requests / ninja）"
# ninja 必须装：vLLM 的 AWQ/marlin 与 flashinfer 的 JIT 会 subprocess 调 `ninja`，
# 缺了直接 FileNotFoundError: 'ninja'，引擎起不来。
env -u UV_EXTRA_INDEX_URL -u UV_DEFAULT_INDEX \
  uv pip install --python "$VENV_PY" --index-url "$ALIYUN_PYPI" \
  modelscope "huggingface_hub[hf_transfer]" openai requests ninja 2>&1 | tail -3 \
  || warn "补充依赖部分失败，下载阶段再单独装"

# ---------------------------------------------------------------- 8. 能力自检
step "8/8 运行时能力自检"
"$VENV_PY" - <<'PY' || warn "能力自检脚本执行异常（不阻塞）"
import sys
try:
    import vllm
    print("  vllm version :", vllm.__version__)
except Exception as e:
    print("  vllm import  : FAILED ->", e)

# 关键：Qwen4 架构有没有注册
try:
    from vllm.model_executor.models.registry import ModelRegistry
    archs = ModelRegistry.get_supported_archs()
    hit = [a for a in archs if "qwen4" in a.lower() or "qwen3_5" in a.lower()]
    print("  Qwen4 架构   :", hit if hit else "未找到 —— 需要 nightly 或更新版本")
except Exception as e:
    print("  架构注册检查失败:", e)

try:
    import torch
    print("  torch        :", torch.__version__, "| cuda:", torch.version.cuda,
          "| available:", torch.cuda.is_available())
    if torch.cuda.is_available():
        p = torch.cuda.get_device_properties(0)
        print(f"  GPU          : {p.name} | {p.total_memory/1024**3:.1f} GiB | SM {p.major}.{p.minor}")
        print("  FP8 KV 支持  :", "是" if (p.major > 8 or (p.major == 8 and p.minor >= 9)) else "否")
except Exception as e:
    print("  torch 检查失败:", e)

try:
    import modelscope
    print("  modelscope   :", modelscope.__version__)
except Exception as e:
    print("  modelscope   : 未安装", e)
PY

echo
log "parser 名称（记下来，报告里要写）："
"$VENV_DIR/bin/vllm" serve --help 2>/dev/null | grep -E -A2 -- '--reasoning-parser|--tool-call-parser' | head -24 \
  || warn "没能列出 parser，手动执行：$VENV_DIR/bin/vllm serve --help | grep parser"

echo
log "完成。下一步："
log "  bash scripts/server/01_verify_env.sh              # 环境体检 + 硬件指纹"
log "  bash scripts/server/02_download_model.sh fp8      # 第一轮：官方 FP8 权重"
log "  bash scripts/server/02_download_model.sh awq      # 第二轮：AWQ INT4 权重"
log "  bash scripts/server/run_round.sh fp8 fair         # 第一轮跑测"
log "  bash scripts/server/run_round.sh awq fair         # 第二轮跑测"
