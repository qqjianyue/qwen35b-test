# 12 · 新一代 GPU 实例（AMD gn8ia + L20）重建与接入

上一台 Intel L20 实例被回收后，新开的是 **AMD 平台**：

| 项 | 值 |
|---|---|
| 实例 | `i-bp14tpg115agiz7r41hh`（launch-advisor-20261213） |
| 规格 | `ecs.gn8ia.4xlarge`：16 vCPU / 123 GiB / **L20 46 GB** |
| CPU | AMD EPYC 9T34（单 NUMA node） |
| 区域 | cn-hangzhou-k，VPC `vpc-bp1rh3vzws8s2vq08brbo` |
| 磁盘 | 单盘 512 GiB（`/` 504G，可用 404G），**没有** i2 那种本地盘 |
| 公网 | 自带 NAT 公网 IP `47.114.58.176`（**不是 EIP**，这种实例再绑 EIP 会报 `EIP_CAN_NOT_ASSOCIATE_WITH_PUBLIC_IP`） |
| 镜像 | `ubuntu_22_04_x64_100G_with_gpu_driver_and_cuda_alibase_20260909`，驱动 580.126.09，自带 `/usr/local/cuda-12.8` 与 `/usr/local/cuda-13.0` |
| 计费 | 抢占（SpotAsPriceGo） |

## 结论：现有脚本能重建，但要多打三个补丁（已修在仓库里）

`scripts/server/00_bootstrap.sh` 本身与 CPU 架构无关（x86_64 + Ubuntu 22.04），AMD 上直接能跑。
实际踩到的是**新镜像/新版本组合**带来的问题：

1. **Python 3.11 拉不下来** —— `python-build-standalone` 的 USTC/NJU 镜像 404（uv 拼出的 URL 里多了一层
   `releases/download`）。脚本已按设计回退系统 Python **3.10.12**，vLLM 0.31 在 3.10 上正常。
2. **`FileNotFoundError: 'ninja'`** —— vLLM 的 AWQ/marlin 与 flashinfer 要 JIT，会 subprocess 调 `ninja`。
   非登录 shell 的 PATH 里没有 `/data/venv/bin`。已在 `03_serve.sh` 里 `export PATH="$VENV_DIR/bin:$PATH"`，
   并把 `ninja` 加进 `00_bootstrap.sh` 的补充依赖。
3. **`CUDA compiler and CUDA toolkit headers are incompatible`** —— 镜像里 `/usr/local/cuda` 指向 **12.8**，
   而 pip 装的 torch 是 **cu130**；flashinfer 的 JIT 用的是 12.8 的 nvcc 配 13.0 的头文件。
   已在 `03_serve.sh` 里自动对齐：当 `torch.version.cuda == 13.0` 且存在 `/usr/local/cuda-13.0` 时，
   设 `CUDA_HOME=/usr/local/cuda-13.0`（可用同名环境变量覆盖）。

另外顺手修的两处：

- `03_serve.sh` 后台分支里 `local waited=0` 写在函数外 → `local: can only be used in a function`，
  服务其实起来了但脚本提前退出（没人轮询健康检查）。已改成普通赋值。
- `04_health_check.py` 只认 `reasoning_content`，vLLM 0.31 的字段叫 **`reasoning`**。两个都认了。

## 实测结果

```
vLLM 0.31.0  |  torch 2.13.0+cu130  |  Qwen4 架构已注册：
  Qwen4ExpForCausalLM / Qwen4ExpForConditionalGeneration / Qwen4ExpMTP
服务加载约 170 秒，显存占用 39.9 GB / 46 GB
健康检查 5/5 全过：
  /v1/models ✓   非流式 1.7s ✓   流式 TTFT≈0.05s ✓   reasoning ✓   tool_calls ✓
```

## 权重怎么来的：OSS 内网，1 GB/s

42.6 GB 从 `oss://qwen4-stage-ppj1mjuh/models/Qwen4-35B-A3B-AWQ-INT4/` 走
`oss-cn-hangzhou-internal.aliyuncs.com` 拉，**44 秒**下完（平均 1.03 GB/s，内网不限速），
全程不花公网流量。

```bash
# 本机驱动（自己读 AK，凭据只在 600 文件的 .pull.env 里存在，结束即 shred）
bash scripts/local/aliyun/21_pull_model.sh
```

## 一键流程图

```bash
# 1) 打通入口：识别公网 IP(或建 EIP) + 安全组放行 22 + 绑本项目密钥对
bash scripts/local/aliyun/20_gpu_access.sh

# 2) 重建依赖（在实例上）
bash scripts/server/00_bootstrap.sh
bash scripts/server/01_verify_env.sh

# 3) 拉权重（本机驱动，内网 1GB/s）
bash scripts/local/aliyun/21_pull_model.sh

# 4) 起服务（工具调用要显式挂 parser）
TOOL_PARSER=qwen3_coder bash scripts/server/03_serve.sh awq
python3 scripts/server/04_health_check.py --base-url http://127.0.0.1:8000/v1
```

## 注意

- **安全组 22 现在只放行本机出口 IP**（`191.40.2.217/32`）。换网络后要先补规则，否则连不上。
- 控制台给实例挂的密钥对是 `gpu-test`，我们手上没有它的私钥；已额外绑定 `qwen4-20261212`
  （私钥 `~/.ssh/aliyun_qwen4`），**绑定后必须重启一次实例才生效**。
- 这台实例没有自动释放时间，跑完记得停/释放；模型在 OSS 里可以随时再拉。
- `TOOL_PARSER` 可选项：`qwen3_coder`（默认推荐）/ `qwen3_xml`。不挂时带 `tools` 的请求会 400。