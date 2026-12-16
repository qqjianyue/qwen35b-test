# Qwen4-35B-A3B 量化部署测评（L20 · 自建 vs 官方 API）

在阿里云 ECS 上租一台 **NVIDIA L20 48GB**（`ecs.gn8ia.4xlarge`），把 **Qwen4-35B-A3B** 用量化权重跑起来并暴露 OpenAI 兼容 API，
再与 **阿里云百炼官方 API**（model id `qwen4-35b-a3b`）在**同一套 harness、同一批题、同一组采样参数**下做人工体验对比 + 自动化测评对比。

> 模型：Qwen4-35B-A3B，2026-12-04 开源，Apache-2.0。
> 官方仓库：`Qwen/Qwen4-35B-A3B`（BF16）、`Qwen/Qwen4-35B-A3B-FP8`（官方 FP8）。

---

## 一、范围（已锁定）

| 项 | 决定 |
|---|---|
| 硬件 | **只跑 L20 48GB**（Ada SM 8.9），阿里云 `ecs.gn8ia.4xlarge` 抢占式 + 节省停机。**不租 5090** |
| 磁盘 | **单盘方案**：一块 200GB ESSD PL1 系统盘，**取消「随实例释放」**；`/data` 只是系统盘上的目录 |
| 轮次 | **第一轮 FP8 权重**（高精度参照）→ **第二轮 AWQ INT4 权重**（4bit 档） |
| 权重档 | AWQ INT4（`Ar4ikov/...AWQ-INT4-W4A16-ASYM-ngram-FP8`，~25.1 GiB）；MXFP4 作为备选（23.64 GiB，kernel 不支持就退 AWQ） |
| KV cache | **`--kv-cache-dtype fp8`**（L20 = Ada，支持 FP8 KV）。NVFP4 需 Blackwell，不在范围内 |
| 投机解码 | 用模型自带 **MTP**（`--speculative-config '{"method":"mtp","num_speculative_tokens":1}'`），接受率 ~74%–78% |
| 对比臂 | 三臂：**自建-FP8** / **自建-AWQ INT4** / **官方百炼 API** |
| 消费级真值（GGUF + 5090） | **降级为备用，不执行**。脚本已归档到 `scripts/_legacy/server/04_serve_gguf.sh` |

**为什么要分两轮**：同一张卡、同一引擎、同一套启动参数，**只换权重**。
臂1 vs 臂2 的差值就是**纯量化损失**，不会被硬件、驱动、服务栈差异污染。

---

## 二、先看这 7 条结论（决定了下面所有配置）

| # | 结论 | 影响 |
|---|---|---|
| 1 | 名字叫 35B，**落盘约 56.8B 参数**：35B MoE 主干（每 token 激活 ~3B）+ **20.5B 的 n-gram 嵌入表（PLE）** + 2B MTP 头 | 显存和磁盘都要按 56.8B 算，不是 35B |
| 2 | PLE 表（约 20GB）**默认放主机内存**（vLLM，pinned），不占显存；但主机内存必须 ≥ 64GB | 本机 128GB 够用（FP8 版 PLE 约 19–20.5 GiB） |
| 3 | **L20 是 Ada Lovelace（SM 8.9）**：支持 **FP8 KV cache**，**不支持 NVFP4**（NVFP4 需要 Blackwell） | "KV 用 8bit 或 NVFP4"在 L20 上只能落地 FP8 |
| 4 | 官方 FP8 权重在 vLLM 里 **GPU 常驻 36.96 GiB**，L20 只有 48GB → 公平档下 KV 池只剩约 5.6 GiB | FP8 轮必须收窄上下文/并发（16K / 8 seqs / util 0.92–0.95） |
| 5 | 40 层里只有 **10 层**有增长型 KV cache（其余是 Gated DeltaNet 固定状态），KV 约 20KB/token | 1M 上下文 BF16 下约 21.5GB、FP8 约 10.7GB，KV 不是瓶颈 |
| 6 | 本模型 **原生带 MTP 头**，可直接投机解码，社区实测接受率 **~74%–78%** | 投机解码用 MTP，比 n-gram 投机解码强得多 |
| 7 | 你看到的"**19~22GB**"那一档在 **llama.cpp / GGUF** 世界里：IQ4_XS 常驻 19.5GB、Q4_K_M 常驻 21.9GB（PLE 表留磁盘） | 那是**消费级显卡**路线（需 5090），本次**不跑**；见 `docs/reference/08-量化档位与选型.md` |

**一句话方案**：L20 48GB 上跑两轮——**FP8 权重（16K/8/0.92 公平档）** 与 **AWQ INT4 权重（同参数）** → `--kv-cache-dtype fp8` → 开 MTP-1 → 挂 `--reasoning-parser/--tool-call-parser` 暴露 API → 本地加打官方百炼 API → `make_report.py` 出三臂对比报告。

---

## 三、目录结构

文档总索引见 **[`docs/README.md`](docs/README.md)**：`docs/steps/` 是与下面 7 个入口一一对应的现行操作文档，
`docs/reference/` 放查阅资料，`docs/_archive/` 放历史记录与未落地设计稿。

```
.
├── README.md                     # 本文件：总览 + 进度
├── .gitignore / .gitleaks.toml
├── docs/
│   ├── README.md                 # ★ 文档总索引（三层：steps / reference / _archive）
│   ├── steps/                    # ★ 与 scripts 顶层 7 入口一一对应的操作文档
│   ├── reference/                # 选型依据、参数矩阵、实测结论、需求原文、资源图
│   └── _archive/                 # 历史记录与未落地设计稿（只读）
├── app/                          # 本地中间代理 api_proxy.py + active/offline API 快照
├── secrets/                      # 【不入库】凭据与端点配置
├── results/                      # 【不入库】各层状态 env 与 JSON 报告
├── bench/                        # 自建题库与跑分结果
├── tests/                        # 本地验证脚本（_legacy/ 内为归档旧测试）
└── scripts/
    ├── 00_preflight.sh           # ★ 入口 0：只读预检，选规格
    ├── 01_create_instance.sh     # ★ 入口 1：创建/接入实例（默认 EIP）
    ├── 02_setup_remote.sh        # ★ 入口 2：装环境、备权重、起服务
    ├── 03_manual_test.sh         # ★ 入口 3：代理/快照/harness 入口（placeholder）
    ├── 04_benchmark.sh           # ⬜ 入口 4：自动化测评（未实现，仅保留入口位）
    ├── 05_maintain_instance.sh   # ★ 入口 5：停/启/备份/清理/盘点
    ├── 06_destroy_instance.sh    # ★ 入口 6：清理测试环境
    ├── 00/ 01/ 02/ 03/ 05/ 06/  # 各入口的子步骤（顶层只做调度）
    ├── _lib/                     # 公共库：common / preflight / instance / remote / state / manual
    ├── _legacy/                  # 归档旧脚本（tests/run_all.sh 自动跳过）
    ├── local/aliyun/             # 仍被各层委托调用的原子脚本（建实例/证书/OSS/快照）
    ├── server/                   # 【在 ECS 上执行】bootstrap / verify / serve / run_round
    └── bench/ eval/              # 压测与测评工具（04 层未来复用）
```

---

## 四、进度（对照 7 入口）

| 层 | 内容 | 状态 |
|---|---|---|
| 00 | 只读预检：凭据/库存/抢占价/镜像/网络，产出 `results/preflight-selected.env` | ✅ 已跑 |
| 01 | 创建/接入 ECS 实例（`i-bp1cu57ndomatuaiy33q`，`ecs.gn8ia.4xlarge @ cn-hangzhou-k`，EIP `120.27.207.163`） | ✅ 已真跑 |
| 02 | 装环境、OSS 内网拉 42.64GiB AWQ 权重、起 HTTPS 服务，本地 smoke 4/4 | ✅ 已真跑 |
| 03 | 起代理 / 同步 API 快照 / 打印 harness 配置；人工体验本身仍手工 | ✅ 已实现（placeholder 层） |
| 04 | 自动化测评与三臂对比报告 | ⬜ **暂不实现**，见 `docs/steps/04_benchmark.md` |
| 05 | 维护实例（停/启/备份/清理/盘点） | ✅ 已跑（默认只读体检） |
| 06 | 清理测试环境（默认删机器、留盘留 EIP） | ✅ 已真跑 |
| — | 两轮 FP8 + AWQ、三臂对比 | ⬜ 早期设计，未落地；设计稿在 `docs/_archive/`，当前只跑通单臂 AWQ |
| — | `app/api_proxy.py` + OpenAPI 在线文档 | ✅ 已实现，见 `app/README.md`、`docs/reference/14-API快照.md` |
| — | gitleaks 敏感信息扫描 | ✅ 已配置，0 命中 |

---

## 五、开始之前你要手工做的 6 件事

1. **实名认证 + 充值**阿里云账号。
2. **申请 `gn8ia` GPU 配额**（控制台 → 资源配额 → 提工单，默认常为 0）。
3. **安装 aliyun CLI**：<https://github.com/aliyun/aliyun-cli/releases> 下载二进制。
4. **生成 SSH 密钥对**：`ssh-keygen -t ed25519 -f ~/.ssh/aliyun_qwen4 -N ""`。
5. **在 `secrets/aliyun.env` 填好**：AccessKey（建议 RAM 子账号）、公网 IP（`1.2.3.4/32`）、SSH 公钥整行。
   **不要贴在聊天里 —— 写进这个文件就行，它已被 gitignore。**
6. **在 `secrets/endpoints.env` 填好百炼 API Key**（`sk-…`），并确认账号已开通 `qwen4-35b-a3b`（¥0.4/M 输入、¥2.4/M 输出、缓存命中 ¥0.02/M）。

---

## 六、执行顺序

完整参数、输入、门禁与输出见 **[`docs/steps/README.md`](docs/steps/README.md)**，一页对应一个入口。

```bash
# 首次：填凭据
cp secrets/aliyun.env.example secrets/aliyun.env

# 主流程（本地执行）
bash scripts/00_preflight.sh                  # 只读，选规格 → results/preflight-selected.env
bash scripts/01_create_instance.sh --dry-run  # 演练
bash scripts/01_create_instance.sh            # 建/接入实例（新实例默认 EIP）
bash scripts/02_setup_remote.sh               # 装环境、OSS 权重、HTTPS 服务、本地 smoke
bash scripts/03_manual_test.sh                # 起代理 / 同步快照 / 打印 harness 配置

# 维护与清理
bash scripts/05_maintain_instance.sh          # 默认只读体检（变更需 --yes）
bash scripts/06_destroy_instance.sh --dry-run # 销毁前演练
```

人工体验在 harness 里用 `http://127.0.0.1:8001/v1`（经 `app/api_proxy.py`），
在线调用文档 `http://127.0.0.1:8001/docs`；官方臂需在 `secrets/endpoints.env` 补 `BAILIAN_*`。

**验证与扫描**：

```bash
bash tests/run_all.sh
bash scripts/local/gitleaks_scan.sh
```

> 04 层自动化测评暂不实现；`scripts/eval/`、`scripts/bench/` 是留给它的可复用资产，
> 不要按 `docs/_archive/` 里的两轮三臂命令行直接执行。

---

## 七、成本

> 下表是**早期两轮 FP8+AWQ 方案的估算**，与当前实际（单臂 AWQ、权重走 OSS 内网挂载）不符，仅作背景。
> 现行计费盘点请用 `bash scripts/05_maintain_instance.sh`（成本审计子步骤）与
> [`docs/reference/13-OSS直读运行与存储成本.md`](docs/reference/13-OSS直读运行与存储成本.md)。

| 项 | 早期估算 |
|---|---|
| 抢占式 L20（¥4–6/h） | 两轮 × 约 2.5h ≈ **¥25** |
| 系统盘 200GB ESSD PL1（¥0.34/h） | 全程 ≈ ¥3（**实例释放后仍计费**，不用就释放） |
| 权重下载（FP8 52GB + AWQ 45.5GB） | 入方向**免费**，只花时间（30 Mbps 峰值 ≈ 7 小时） |
| 百炼 API（三臂测评 + 人工体验） | < ¥1 |
| **合计** | **约 ¥30–35** |

---

## 八、参考来源

- 模型卡：<https://huggingface.co/Qwen/Qwen4-35B-A3B> ｜ <https://huggingface.co/Qwen/Qwen4-35B-A3B-FP8>
- vLLM 配方：<https://recipes.vllm.ai/Qwen/Qwen4-35B-A3B>
- AWQ INT4（社区，压缩张量格式，vLLM 原生支持）：`Ar4ikov/Qwen4-35B-A3B-AWQ-INT4-W4A16-ASYM-ngram-FP8`
- MXFP4（备选）：`IteraCompute/Qwen4-35B-A3B-MXFP4`
- 百炼模型页：<https://docs.bailian.console.aliyun.com/zh/model-studio/qwen4-35b-a3b>
- 阿里云 GPU 实例：<https://www.aliyun.com/product/egs>

---

## 九、敏感信息扫描（gitleaks）

项目内置 gitleaks 工具（二进制在 `.tools/gitleaks/`，已被 gitignore）和两份配置：

```bash
bash scripts/local/gitleaks_scan.sh           # 扫描工作区，有命中退出 1（适合 CI）
bash scripts/local/gitleaks_scan.sh --staged  # ★ 提交前把关：只扫暂存区，配置更严格
bash scripts/local/gitleaks_scan.sh --no-fail # 只报告，不失败
bash scripts/local/gitleaks_scan.sh --update  # 下载/更新工具
```

两份配置都沿用默认规则，并追加两条针对本项目凭据格式的规则（`ALIYUN_ACCESS_KEY_SECRET=...`、`SELF_API_KEY=...`）：

- `.gitleaks.toml`（工作区）：`secrets/`、`results/`、`.tools/`、`.workbuddy/` 等设计上就存放凭据或运行产物、且已被 gitignore 的目录通过 allowlist 排除。
- `.gitleaks.staged.toml`（暂存区，`gitleaks protect --staged`）：**不按路径排除任何目录**，只排除占位值。这样即使有人用 `git add -f` 把上面那些目录的文件强行加入暂存区，也能被抓到。

脚本只打印文件名/规则/行号，不把命中的明文写进日志，报告用完立即删除。推荐提交顺序：`git add -A` → `--staged` → `commit`。
