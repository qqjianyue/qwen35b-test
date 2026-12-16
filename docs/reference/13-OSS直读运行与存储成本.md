# 13 · 让 vLLM 从 OSS 读权重（不占本地盘）+ 存储成本账

> 实测时间：2026-12-13 19:20~19:30，实例 `i-bp14tpg115agiz7r41hh`（ecs.gn8ia.4xlarge / L20 48G / cn-hangzhou-k）

## 一、结论先说

| 路线 | 结果 | 权重加载耗时 | 本机占盘 |
|---|---|---|---|
| 本地盘（基线） | ✅ 可用 | 冷盘 123s / 热页缓存 18~19s | 43 GiB |
| `s3://` + vLLM `runai_streamer` | ❌ 不通 | — | 0 |
| **ossfs 2.0 只读挂载** | ✅ **可用，5/5 健康检查通过** | **94.65s** | **0** |

**从 OSS 挂载加载比冷盘还快一点（94.65s vs 123s）**，因为内网顺序读能到 1.5 GB/s，而 512G 系统盘冷读受单盘带宽限制。所以「模型不落盘」这件事在性能上不吃亏。

## 二、为什么 `s3://` 那条路不通

vLLM 原生支持 `vllm serve s3://bucket/prefix --load-format runai_streamer`，配置/分词器由 `vllm/transformers_utils/s3_utils.py` 用 boto3 拉，权重由 Run:ai 的 C++ libstreamer 流式读。

踩到两个坑：

1. **Python 侧寻址方式**：`runai_model_streamer_s3/files/files.py` 只在 `RUNAI_STREAMER_S3_USE_VIRTUAL_ADDRESSING=0` 时显式设 path 风格，其余交给 botocore 的 `auto`；而 botocore 对**自定义 endpoint** 的 `auto` 解析结果是 **path 风格**，OSS 直接回 `SecondLevelDomainForbidden: Please use virtual hosted style to access`。补一个 `else: addressing_style=virtual` 就过了（`08_serve_from_oss.sh` 里有幂等补丁）。
2. **C++ 侧读不动**：补丁后能列出对象、能拉 config.json，但进到权重流式读时 libstreamer 报
   `ValueError: Could not receive response from libstreamer due to: b'File access error'`
   —— OSS 的 S3 兼容接口和 libstreamer 的请求形态不匹配（大概率是 Range/SigV4 细节）。这条路放弃。

顺便记一个 OSS 的接口事实：S3 兼容接口**只认虚拟主机风格**（`bucket.s3.oss-cn-hangzhou.aliyuncs.com`），path 风格一律 `SecondLevelDomainForbidden`。

## 三、ossfs 2.0 挂载（可用方案）

> 命令中的 `09_mount_oss.sh` 已归档到 `scripts/_legacy/server/09_mount_oss.sh`；
> 现行权重准备由 `scripts/02/05_prepare_model.sh`（委托 `scripts/server/07_pull_from_oss.sh`）完成。
> 以下保留为实测记录，不要直接照抄执行。

```bash
# 1) 装（2.0.11，x86_64 deb）
wget https://gosspublic.alicdn.com/ossfs/ossfs2_2.0.11_linux_x86_64.deb
dpkg -i ossfs2_2.0.11_linux_x86_64.deb      # 可执行文件在 /usr/local/bin/ossfs2

# 2) 挂载（09_mount_oss.sh 会把 AK 写进 /etc/ossfs2.conf，600，只读挂载）
OSS_BUCKET=qwen4-stage-ppj1mjuh OSS_PREFIX=models/Qwen4-35B-A3B-AWQ-INT4/ \
AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... \
bash scripts/_legacy/server/09_mount_oss.sh /mnt/oss

# 3) 从挂载点起服务
MODEL_URI=/mnt/oss TOOL_PARSER=qwen3_coder bash scripts/server/03_serve.sh awq
```

要点：
- endpoint 必须用**内网** `https://oss-cn-hangzhou-internal.aliyuncs.com`（同 region VPC 内），外网 endpoint 会又慢又不稳。
- `--ro` 只读挂载；`03_serve.sh` 里 `MODEL_URI` 支持「本地路径覆盖」，s3:// 才走 runai，普通路径只替换模型目录。
- chat template 不用额外传：挂载点里 `tokenizer-compat/chat_template.jinja` 在，脚本自动探测到。
- ossfs2 默认最多吃约 8 GB 内存做缓存，内存紧时加 `--total_mem_limit=<字节>`。
- 卸载：`fusermount -u /mnt/oss`。

实测：`dd` 顺序读 2 GB 用 1.43 s（≈1.5 GB/s）；vLLM 加载 14 个 shard、`Loading weights took 94.65s`（MTP speculator 另 3.39s）；`04_health_check.py` **5/5**：非流式 2.3s、流式 TTFT 0.05s、reasoning 正常、`tool_calls` 解析出 `get_weather({"city":"北京"})`。

## 四、成本账（这才是重点）

华东1（杭州）按量付费单价：ESSD **PL1 0.0021 元/GiB/小时**、**PL0 0.00105 元/GiB/小时**（包月分别是 1.00 / 0.50 元/GiB/月）。

| 配置 | 每天 | 每月 |
|---|---|---|
| **现在：512 GiB ESSD PL1** | **≈25.8 元** | **≈785 元** |
| 512 GiB PL0（在线降性能级别，容量不变） | ≈12.9 元 | ≈392 元 |
| 120 GiB PL1 | ≈6.0 元 | ≈184 元 |
| **120 GiB PL0（推荐）** | **≈3.0 元** | **≈92 元** |

也就是说：**盘是这台机器停机后唯一还在烧钱的东西，512G PL1 一天 26 块**。而用 ossfs 挂载后，盘里只需要系统 + venv（约 20 GiB），**120 GiB 足够，月成本从 785 元降到 92 元**。

要注意的两点：
- **系统盘只能扩不能缩**，所以「512G → 120G」必须**重建实例**（快照/镜像 → 新实例小盘）。重建时模型不用搬，OSS 里有（35 对象 / 42.64 GiB，sha256 已核过）。
- 现在这台的 43 GiB 本地模型（`/data/models/Qwen4-35B-A3B-AWQ-INT4`）可以先留着当兜底；确认 OSS 挂载方案稳定后删掉，空间立刻回到 404 GiB 可用。

## 五、本次改到的文件

> 记录 2026-12-13 当时改动的文件；其中 `08_serve_from_oss.sh`、`09_mount_oss.sh`、
> `22_serve_from_oss.sh` 已归档到 `scripts/_legacy/`，不再是现行入口。

- `scripts/server/03_serve.sh`：新增 `MODEL_URI` 覆盖（s3:// 走 runai_streamer，本地路径直接替换模型目录）、`LOAD_CONCURRENCY`。
- `scripts/server/08_serve_from_oss.sh`：`s3://` 直读入口（含 runai 寻址补丁、chat template 准备）。**实测此路不通，留作档案。**
- `scripts/server/09_mount_oss.sh`：ossfs 2.0 只读挂载 + 顺序读测速。**当时的推荐路线，现已归档。**
- `scripts/local/aliyun/22_serve_from_oss.sh`：本机驱动（下发凭据 → 停旧服务 → 起 OSS 挂载服务），子命令 `oss | local | stop`。
- `scripts/server/04_health_check.py`：非流式用例 `max_tokens` 256→1024，且「正文空但 thinking 有内容」判为通过（思考模型会吃光预算，不代表服务坏）。
- `scripts/local/aliyun/_s3_probe.py`：OSS S3 兼容接口探针（列对象/HEAD/Range 读）。**未采用，2026-12-15 清理时已删除。**
- `scripts/server/00_bootstrap.sh`：`/etc/profile.d/qwen4-env.sh` 生成逻辑重写，见下节。

## 六、CUDA 版本到底怎么对齐（不额外下包）

镜像 `ubuntu_22_04_x64_100G_with_gpu_driver_and_cuda_alibase_20260909.vhd` 的实际构成：

| 层 | 版本 | 体积 | 谁在用 |
|---|---|---|---|
| 驱动 | 580.126.09 | — | 内核态，12.x/13.x 都吃（minor version compatibility） |
| 系统 toolkit | `/usr/local/cuda-12.8`（`/usr/local/cuda` 指向它） | 11 GiB | 只有 nvcc 被借用，且版本不对 |
| 系统 toolkit | `/usr/local/cuda-13.0` | 8.2 GiB | **JIT 编译用这个** |
| venv 运行时 | torch 2.13.0+cu130 自带 `nvidia-*`（cublas 13.1 / cudnn 9.20 / nccl 13 / cudart 13.0） | 3.1 GiB | **推理运行时用这些**，不碰系统 toolkit |
| venv 里的 nvcc | `nvidia-cuda-nvcc 13.5.79` → `/data/venv/bin/nvcc` | 小 | 别用：头文件不是 CUDA_HOME 布局 |

所以「镜像的 CUDA 和 vLLM 的 Python CUDA 包不兼容」这个说法要拆开看：

- **运行时根本不冲突**。torch 的 cu13 运行时是 wheel 里带的 `.so`，和 `/usr/local/cuda-12.8` 是两套并存的库，谁都覆盖不了谁；只要别把 `/usr/local/cuda/lib64` 塞进 `LD_LIBRARY_PATH` 抢在 torch 前面。
- **只在 JIT 那一步冲突**。vLLM 的 AWQ/Marlin kernel、flashinfer 会在启动时现场编 kernel，这时才去读 `CUDA_HOME`。`/usr/local/cuda` 是 12.8 → nvcc 12.8 + torch cu130 的头文件 → 报
  `CUDA compiler and CUDA toolkit headers are incompatible`。

结论：**不需要往 venv 里再下任何 CUDA 包**（13.0 的 toolkit 镜像自带），要做的只是把 `CUDA_HOME` / `PATH` 指对。只有两个包是手动补的：

- `ninja` —— JIT 要 subprocess 调它，非登录 shell 的 PATH 里没有 → `FileNotFoundError: 'ninja'`
- `runai-model-streamer[s3]` —— 只为试 `s3://` 直读；走 ossfs 方案后可以卸掉

镜像原有 `/etc/profile.d/cuda.sh` 是三连坑：`CUDA_HOME=/usr/local/cuda`(12.8)、`LD_LIBRARY_PATH=/usr/local/cuda/lib64`、`PATH` 里 `/usr/local/cuda/bin` 还排在 venv 前面。`00_bootstrap.sh` 生成的 `/etc/profile.d/qwen4-env.sh` 现在会在其后覆盖：

```bash
export CUDA_HOME=/usr/local/cuda-13.0          # 与 torch.version.cuda 对齐
# 摘掉镜像塞进来的 12.8 库路径
export LD_LIBRARY_PATH="$(printf '%s' "$LD_LIBRARY_PATH" | tr ':' '\n' | grep -v '^/usr/local/cuda/lib64$' | paste -sd: -)"
export PATH=$CUDA_HOME/bin:/data/venv/bin:/usr/local/cuda/bin:$HOME/.local/bin:$PATH
```

`PATH` 里 CUDA 13.0 的 bin 要压在 venv 之前，否则 venv 那个 pip nvcc(13.5) 会抢到 bare `nvcc`，JIT 又对不上头文件。实测登录 shell：`CUDA_HOME=/usr/local/cuda-13.0`、`nvcc 13.0`、`python=/data/venv/bin/python`、`LD_LIBRARY_PATH` 干净、`torch 2.13.0+cu130 / 13.0 / True`。

如果换到只有 12.8 的镜像，三选一：① apt 装 `cuda-toolkit-13-0`（约 8 GiB）；② 整套降到 cu128（torch cu128 + 对应 vLLM）；③ 用 pip 的 `cuda-toolkit` 拼一个 `CUDA_HOME`（软链 `include`/`lib64`，能跑但脆）。

顺带一个省盘技巧：`/usr/local/cuda-12.8` 现在没有任何东西在用，删掉能省 **11 GiB**——做 120G 小盘重建时很值。

## 七、要不要把 venv（或权重）放内存盘？——实测：不值得

这台机器 123 GiB 内存，很容易想到「venv 8.1 GiB 塞 tmpfs 就快了」。实测下来收益 ≈ 1.5 秒，原因很简单：**Linux 页缓存本身就是一个自动的、免费的、带淘汰策略的内存盘**，第二次启动起文件就在 RAM 里了。

| 项目 | 页缓存冷 | 页缓存热 | tmpfs 还能省 |
|---|---|---|---|
| `import torch, vllm` | 4.41 s | 2.89 s | ≈1.5 s |
| venv 8.1 GiB 顺序读 | 6 s（O_DIRECT 实测 1.3 GB/s） | 0.5 s | ≈3 s |
| 权重 43 GiB 加载（OSS 挂载） | ≈85 s | **19.42 s** | 0 |
| **到 `/health` 就绪总耗时** | **187 s** | **104 s** | — |

（冷/热两次都是同一份从 `/mnt/oss` 加载的配置，中间只差一次 `echo 3 > /proc/sys/vm/drop_caches`；热启动后 `buff/cache` 从 32 GiB 涨到 76 GiB，那 43 GiB 权重就躺在里面。）

- 「下载」不会因为 tmpfs 变快：pip 装 8.1 GiB 是**网络**瓶颈，写盘 8 GiB 只占 6 秒。
- 权重放 tmpfs 更不划算：`/dev/shm` 已经被 vLLM 拿走 32 GiB，加上 PLE 的主机内存约 19 GiB，再塞 43 GiB tmpfs 就是 94/123 GiB，贴着 OOM 走；而且重启即丢，还得从 OSS 重拉一遍。
- 真正影响启动的是**页缓存冷热**（187 s → 104 s，省 83 秒）和 **JIT 缓存**（`/root/.cache/flashinfer` 5.6 M、`/root/.cache/vllm` 41 M，重建实例时别丢）。

要更快只有两条：① 保住 JIT 缓存 + 让第二次启动吃页缓存（免费）；② 想要「冷启动也 18 秒」就得把 43 GiB 权重落到本地盘（实测热加载 19.42 s / 本地盘全热 18.19 s），代价是 43 GiB 盘位。若只想省盘，更有效的是给 venv 瘦身（删 `*.a` 静态库、`tests/`、用不到的 cu12 组件），而不是搬内存盘。

## 八、显存账目与上下文长度（实测）

两个最容易被误解的数字：**「48GB 卡为什么只剩 40GiB 可用」** 和 **「10 多 GiB 的 KV 池为什么只够 32K」**。

### 8.1 39.95 GiB 预算怎么来的

| 环节 | 数值 | 说明 |
|---|---|---|
| 标称显存 | 48 GB | 十进制 |
| nvidia-smi total | 46068 MiB = **44.99 GiB** | 差 3.0 GiB 纯粹是 GB/GiB 单位换算 |
| 驱动 reserved | 611 MiB | ECC/驱动自身 |
| CUDA 可见 | **44.39 GiB** | torch 报的数 |
| × `--gpu-memory-utilization 0.90` | **39.95 GiB** | vLLM 预算上限 |

39.95 GiB 的去向（vLLM 日志原文）：

```
Model loading took 24.92 GiB memory
Actual usage is 26.02 GiB for consumed memory (weights + non-torch),
2.34 GiB for peak activation, and 0.28 GiB for CUDAGraph memory
Available KV cache memory: 11.59 GiB
```

即 **权重 24.92 + 非 torch 1.10 + 激活峰值 2.34 + CUDA graph 0.28 + KV 11.59 ≈ 40.2 GiB**，与 `nvidia-smi` 的 39877 MiB 对得上。

- checkpoint 42.60 GiB ≠ 显存 24.92 GiB，差的约 17 GiB 是 **FP8 的 PLE/ngram 表**：`EngramConfig(cpu_offload=True)`、`weight_device=cpu, pinned=True`，走主机 pinned 内存，不占显存。
- 利用率写 0.90 而不是 1.0：vLLM 用剩余 10% 兜住激活峰值抖动和 graph 估算误差（它估算 0.96 GiB，实际只用了 0.28 GiB）。日志提示「0.9000 等价于无图估算的 0.8784；要维持同等 KV 需要 0.9216」。

### 8.2 KV 精度与每 token 成本

`--kv-cache-dtype fp8` 已生效（日志 `Using fp8 data type to store kv cache`）。

```
GPU KV cache size: 555,926 tokens, Maximum concurrency for 32,768 tokens per request: 16.97x
```

- 每 token ≈ 11.59 GiB ÷ 555,926 ≈ **21.9 KiB**（bf16 会翻到 ~44 KiB，池子直接减半）。
- 一条 32K 请求只占 ≈0.68 GiB，**池子能同时跑 17 条 32K**（或 34 条 16K / 68 条 8K）——「11.6 GiB 才 32K」是把整个池子当成单条请求的误读。
- 之所以这么便宜，是架构红利：40 层里 `full_attention_interval=4`，**只有 10 层 full attention 存 KV**，其余 30 层是 linear attention（Gated DeltaNet 类，只有 per-sequence 循环状态，不随 token 线性增长）。同规模纯全注意力模型 32K 单条要 4 GiB 以上。
- 压缩到此为止：fp8 是 Ada(sm89) 主线下限；int4/nvfp4 KV 需要 Blackwell；`--calculate-kv-scales` 只提升 fp8 精度、不省空间（长上下文掉点时可开）。

### 8.3 `--max-model-len` 是引擎构建期参数

改它**必须重启**，vLLM 没有运行时接口。它不改模型权重和 `max_position_embeddings`（1,048,576），只是运行时上限截断；调大不多占显存（池子由 `--gpu-memory-utilization` 决定），但单条能吃更多 → 并发条数下降。

当前 `scripts/server/03_serve.sh` 的默认值已从 32K 改为 **256K（262144）**：

| max-model-len | 单条跑满占用 | 池子可容纳并发（实测 13.3 KiB/token，池 13.64 GiB） |
|---|---|---|
| 32K | 0.42 GiB | 33 条（实际被 `max_num_seqs=8` 兜住） |
| 64K | 0.83 GiB | 16 条 |
| 128K | 1.66 GiB | 8 条 |
| **256K** | **3.3 GiB** | **4 条** |

启动前 vLLM 会校验「池子至少能装下 1 条 max_model_len」，3.3 GiB 远小于池子，能正常起。

### 8.4 `--gpu-memory-utilization` 的默认值：0.90 → 0.93

同样是引擎构建期参数，需要重启。预算按 `44.39 GiB × util` 算，权重/激活/图基本不变，所以每加 0.01 约多 0.44 GiB KV：

| util | 预算 | KV 池 | 池容量 | 剩余给驱动 |
|---|---|---|---|---|
| 0.90 | 39.95 GiB | 11.59 GiB | 555,926 token | 4.44 GiB |
| **0.93（现用）** | **41.28 GiB** | **13.64 GiB（实测）** | **1,099,865 token** | **≈3.1 GiB** |

- 0.93 这一档 vLLM 自己报：「等价于无图估算的 0.9239，要维持同等 KV 需 0.9361」；实测激活峰值从 2.34 GiB 降到 1.66 GiB、图从 0.28 降到 0.14 GiB（capture 256 → 16 的副作用），所以实际 KV 比线性外推还多给了 0.7 GiB。
- 再往上（0.95+）就开始吃驱动和 jitter 的缓冲，长上下文大批量 prefill 容易 OOM。

### 8.5 `--max-num-seqs 8` 与 `--max-cudagraph-capture-size 16`

这两个是给**编程智能体**场景定的（1 个主会话 + 3~5 个并行子代理/工具调用，上下文 128K~256K）。

`--max-num-seqs` 是**上限护栏**，真正的并发由 KV 池反推：

| max-model-len | KV 反推并发（0.93，13.3 KiB/token） | max-num-seqs=8 是否成为瓶颈 |
|---|---|---|
| 32K | 33 条 | 是（锁到 8；批量短请求压测时才需要放开） |
| 128K | 8 条 | 正好吃满，不卡 |
| 256K | 4 条 | 否 |

- 不设更大：智能体一个会话同时只有 1~2 条在跑，8 已经覆盖 3~5 个并行子代理；设 16 只在批量跑短请求时有意义。
- 纯短请求吞吐压测时临时覆盖：`MAX_NUM_SEQS=19`（capture 会自动变 38）。

`--max-cudagraph-capture-size` 的单位是 **token**，不是序列。开了 MTP-1，每序列每步喂 1+1=2 个 token，所以 `8 × 2 = 16` 才刚好整覆盖；设 24 这类「够大但不对齐」的值没意义，设 12 会让满并发那档掉出图、回退 eager —— 正好打在最热路径。

- 脚本里写成 `CUDA_GRAPH_SIZE="${CUDA_GRAPH_SIZE:-$((MAX_NUM_SEQS * 2))}"`，跟着 `MAX_NUM_SEQS` 自动对齐，避免两个值手改不同步。
- 图本身只占 0.2 GiB 量级（256 那档实测 0.28 GiB），从 256 降到 16 省的是**启动捕获时间**，不是显存。

### 8.6 智能体场景的两个附带结论

- **128K 以上可考虑关 MTP**（`ENABLE_MTP=0`）：长上下文解码是 KV 带宽瓶颈，投机解码要多读一遍 KV，收益可能转负；<32K 时 MTP 收益明显。按主力场景二选一。
- **`--max-num-batched-tokens 8192` 别抬**：0.93 只剩 3.1 GiB 余量，抬到 16384 会让激活峰值多约 2 GiB，长文 prefill 容易 OOM。要更快只能分块多一点，不能抬预算。
- prefix caching（已开）对智能体最值钱：系统提示 + 文件上下文反复复用，长前缀 prefill 可直接跳过。

### 8.7 256K 上线实测（2026-12-13 22:28 重启）

起因：智能体客户端报 `This model's maximum context length is 32768 tokens … you requested 16000 output tokens and your prompt contains at least 16769 input tokens`。把新默认值部署上去后实测：

| 项目 | 旧（32K） | 新（256K） |
|---|---|---|
| `max_model_len` | 32768 | **262144** |
| `gpu_memory_utilization` | 0.90 | 0.93 |
| `max_num_seqs` / capture | 32 / 256 | 8 / 16 |
| 权重加载 | 24.92 GiB / 47.5 s | 24.92 GiB / 46.0 s |
| 激活峰值 / CUDA graph | 2.34 / 0.28 GiB | 1.66 / 0.14 GiB |
| KV 池 | 11.59 GiB → 555,926 token | **13.64 GiB → 1,099,865 token** |
| 单请求上限并发 | 16.97x @32K | **4.20x @256K**（=16.8x @64K、33.6x @32K） |
| `nvidia-smi` used | 39877 MiB | **41169 MiB** |

冒烟（`scripts/_legacy/server/05_api_smoke.py`，已归档；3 项全过）：

```
[1] max_tokens=16000 小 prompt : HTTP 200  1.2s   PASS   ← 客户端那个 400 不再出现
[2] 长 prompt(>32K)            : HTTP 200 11.0s  prompt_tokens=91495  PASS
[3] tool_calls                 : HTTP 200  0.4s  get_weather({"city":"北京"})  PASS
```

91,495 token 的 prompt prefill 用了 11 秒（≈8.3k token/s），说明 `--max-num-batched-tokens 8192` 的分块没有成为瓶颈。

**一个没完全对账的地方**：每 token 的 KV 占用从上一轮算的 21.9 KiB 降到实测 13.3 KiB（`13.64 GiB ÷ 1,099,865`）。两次的 KV layout（BLNHC）、`kv cache group sizes [2112×5, 8]`、权重显存都一样，只有 `max_model_len`/`util`/`max_num_seqs`/capture 变了，机制上没有完全解释清；但这两个数字都是 vLLM 自己打印的，池容量 1,099,865 token 是可信的，所以并发估算按新值走。理论值侧：10 层 full attention ×（2 head × 256 dim × 2(K+V) × 1 B）= 10 KiB/token，加 MTP 层与 indexer 后 ≈12~13 KiB，与 13.3 KiB 基本吻合 —— 说明**旧的 21.9 KiB 才是偏高的那个**。