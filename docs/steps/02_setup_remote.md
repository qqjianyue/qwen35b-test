# 02 · 在实例上装环境、备权重、起服务

入口：`scripts/02_setup_remote.sh`

## 目标

在 01 层创建/接入的 GPU 实例上，完成登录检验、项目同步、前提校验、环境安装、体检、HTTPS 证书，并按需准备权重、起 vLLM 服务、做本地基本验证。

**当前状态：已在真实实例上完整跑通（2026-12-14）。** 实例 `i-bp1cu57ndomatuaiy33q`（`ecs.gn8ia.4xlarge @ cn-hangzhou-k`，EIP `120.27.207.163`）已装好 vLLM 0.31、从 OSS 内网拉下 42.64GiB AWQ 权重、起好 HTTPS 服务，本地 smoke **4/4 通过**。真跑汇总 `overall=warn`，只有两条非致命提醒。

## 输入

| 输入 | 作用 |
|---|---|
| `results/01-plan.env` | 主输入。`PLAN_PUBLIC_IP` / `PLAN_NEED_CREATE` / `PLAN_INSTANCE_ID` 决定目标 |
| `results/01-create-latest.json` | 门禁。`overall=fail` 时真跑拒绝继续 |
| `secrets/aliyun.env` | 私钥路径、地域、API 端口等配置 |
| `secrets/gpu.env` | 01 层回填的实例 IP / 规格；`21_pull_model.sh` 从这里读 `GPU_PUBLIC_ADDR` |
| `secrets/endpoints.env` | `SELF_API_KEY` / `SELF_BASE_URL` / `SELF_MODEL` |

### 目标 IP 的解析规则（重要）

以 **01 层决策为准**，避免误用 `secrets/` 里残留的旧 IP：

1. `--ip` 显式指定 → 采用（用于手工接入已有实例）
2. 01 层 plan 确认「实例已存在」且 `PLAN_PUBLIC_IP` 非空 → 采用
3. 01 层 plan 存在但判定**没有可用实例** → 目标视为空，**绝不 fallback 到 secrets 残留 IP**
4. 仅当 01 层 plan 文件不存在时，才允许从 secrets 兜底，并标注「未验证」

真跑时若目标未经上述第 1/2 条确认，入口直接拒绝并提示先跑 01 层或用 `--ip`。这条门禁是为了防止把证书、API key、vLLM 服务弄到一台不存在的机器上。

> 当前 `results/01-plan.env` 已回填 `PLAN_NEED_CREATE=0`、`PLAN_INSTANCE_ID=i-bp1cu57ndomatuaiy33q`、`PLAN_PUBLIC_IP=120.27.207.163`；`secrets/aliyun.env` 与 `secrets/gpu.env` 也已同步到同一 EIP。

## 运行

```bash
# 真跑推荐顺序（01 层已确认实例）
bash scripts/02_setup_remote.sh --check-only          # 只验 SSH + 前提，不装东西
bash scripts/02_setup_remote.sh                       # 装环境 + 证书
bash scripts/02_setup_remote.sh --with-model          # 权重 + 起服务 + 本地验证

# 手工接入一台非 01 层管理的实例
bash scripts/02_setup_remote.sh --with-model --ip <公网IP>

# 没有机器时的完整演练（不 SSH、不写文件、不装环境、不下载、不起服务）
bash scripts/02_setup_remote.sh --dry-run
bash scripts/02_setup_remote.sh --dry-run --with-model
bash scripts/02_setup_remote.sh --dry-run --check-only
```

## 参数

| 参数 | 说明 |
|---|---|
| `--dry-run` | 演练：所有有副作用的动作降级为打印「将执行什么」 |
| `--with-model` | 启用 02/05~07（权重 + 起服务 + 本地验证）；默认关闭，省 GPU 计费 |
| `--check-only` | 只到前提校验，**不装环境也不生成/上传证书**（02/02、02/03、02/04 均跳过副作用） |
| `--no-bootstrap` | 跳过装环境，连带跳过环境体检 |
| `--skip-certs` | 跳过 HTTPS 证书 |
| `--skip-verify` | 跳过环境体检 |
| `--skip-service` | 跳过起服务 |
| `--skip-smoke` | 跳过本地验证 |
| `--serve-config` | 传给 `03_serve.sh` 的配置，默认 `awq` |
| `--model-source` | `oss`（默认，内网中转拉取）或 `download`（ModelScope/hf-mirror 直下） |
| `--ip` | 显式覆盖目标公网 IP，跳过 01 层目标确认 |

环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `ROOT` | 自动推断 | Git Bash fork 异常时可显式传项目绝对路径 |
| `SERVICE_WAIT_S` | `900` | 02/06 轮询 vLLM 就绪的最长秒数 |
| `MODEL_DEST` | `/data/models/Qwen4-35B-A3B-AWQ-INT4` | 02/05 权重落地目录 |
| `OSS_BUCKET` / `OSS_PREFIX` | `qwen4-stage-ppj1mjuh` / `models/Qwen4-35B-A3B-AWQ-INT4` | OSS 内网来源 |

## 子步骤

| 子脚本 | 做什么 | 对应旧脚本 |
|---|---|---|
| `02/01_sync_repo.sh` | 登录检验（等 SSH 免密）+ 同步项目（rsync 优先，tar over ssh 降级） | 旧 `02_setup_remote.sh` 阶段 1、2 |
| `02/02_trigger_dependency_resolve.sh` | 远端前提校验（只读）+ 装 uv/venv/vLLM | 旧阶段 3、4，`server/00_preflight.sh`、`00_bootstrap.sh` |
| `02/03_verify_env.sh` | 环境体检，产硬件指纹报告 | 旧阶段 5，`server/01_verify_env.sh` |
| `02/04_make_upload_certs.sh` | 本地生成自签 CA/服务证书（SAN 含实例 IP）→ 上传 → 核对 | 旧阶段 6，`04_make_certs.sh`、`05_upload_certs.sh` |
| `02/05_prepare_model.sh` | 权重准备：**OSS 内网中转拉取、幂等** | `21_pull_model.sh` + `server/07_pull_from_oss.sh` |
| `02/06_start_service.sh` | 同步 `SELF_BASE_URL`、生成/复用 API key + 起 HTTPS vLLM 服务（**幂等**） | 旧阶段 7b，`server/03_serve.sh` |
| `02/07_local_smoke.sh` | 本地基本验证（TLS 验签 / models / 非流式 / 流式），**自动绕过本机代理** | 旧阶段 8，`local/smoke_api.py` |

公共库 `scripts/_lib/remote.sh` 提供 `remote_init`、`rssh`、`rssh_capture`、`rscp`、`rsync_project`、`run_local`、`state_write`、`step_finish`。**所有有副作用的动作都走这些函数**，`DRY_RUN=1` 时统一降级为打印，返回 0，因此没有机器也能把流程完整演练一遍。SSH 连接带 `ServerAliveInterval=30 / ServerAliveCountMax=20` 保活。

## 权重与「不浪费计费时间」

按之前定下的约定：

1. **上传到 OSS 的中转动作属于 01 层**（`01/05_model_to_oss.sh`，默认不调用，显式 `--with-model-to-oss` 才触发），在服务器启动前完成。
2. **02/05 只负责实例上从 OSS 内网拉取**（`oss-cn-hangzhou-internal`，不计公网流量），走 `21_pull_model.sh` 驱动，按 `stage-manifest.json` 校验 sha256（本地清单缺失时退化为只比个数和总大小）。
3. **幂等跳过**：先查远端 `/data/models/Qwen4-35B-A3B-AWQ-INT4` 是否已有 `config.json` 和权重分片，有就直接跳过，不重复下载，不浪费实例启动后的计费时间。
4. 默认不做权重/服务（`--with-model` 才开），与此前"服务器启动后再触发会浪费计费"的顾虑一致。
5. `--model-source download` 可回退到 `server/02_download_model.sh` 直下，但默认不推荐。

## 真跑实测记录（2026-12-14）

| 阶段 | 命令 | 耗时 | 结果 |
|---|---|---|---|
| 只读体检 | `--check-only` | ~1min | 退出 0；项目已同步；磁盘 66GiB 低于 120GiB 阈值 |
| 装环境 | 默认真跑 | 6m06s | uv 0.13.15、vllm 0.31.0、torch 2.13.0+cu130、Qwen4 架构已注册、GPU 可见 |
| 全套 | `--with-model` | 5m54s | 权重 35 文件 / 42.64GiB 拉取成功；首次 flashinfer JIT 后服务就绪 |
| 复跑验证 | `--with-model` | 1m04s | 05 幂等跳过、06 检测到服务已运行跳过、07 smoke 4/4 通过 |

服务参数：`--max-model-len 262144`、`--kv-cache-dtype fp8`、`--gpu-memory-utilization 0.93`、`--max-num-seqs 8`、MTP-1、`--reasoning-parser qwen3`、HTTPS 自签证书。

smoke 实测：非流式 2.1s / 正文 145 字符 + 思考 607 字符；流式 TTFT≈0.24s / 39 分片。

### 真跑暴露并修掉的 5 个问题

1. **Git Bash `cygheap read copy failed`**：`dirname` fork 失败使 `ROOT` 为空、路径变成 `//results` 并触发沙箱拦截。对策：显式传 `ROOT="D:/workspace/git/qwen35b-test"`，且该环境变量会由入口传给所有子步骤。
2. **SSH 长连接被 RST 误判服务失败**：`03_serve.sh` 在一条 SSH 会话里等 3~10 分钟，`Connection reset by peer` 让 02/06 报「vLLM 起不来」，但远端进程其实还在正常 JIT。对策：`03_serve.sh` 加默认关闭的 `SERVE_NO_WAIT=1`（只拉起服务就返回），02/06 改用**多次短 SSH 轮询** `/health`；公共库补 keepalive。
3. **`SELF_BASE_URL` 占位地址**：`endpoints.env` 里是 `https://203.0.113.10:8000/v1`，而 02/06 复用已有 key 时不会更新它。对策：02/06 真跑时总是把 `SELF_BASE_URL` 同步成 `https://<当前EIP>:8000/v1`。
4. **本机 HTTP 代理 502**：`HTTPS_PROXY=127.0.0.1:10610` 且 `NO_PROXY` 不含实例 EIP，smoke 的 Python 请求被代理以 `502 Bad Gateway` 拒绝。对策：02/07 调 smoke 前把 `TARGET_IP` 追加进 `NO_PROXY` / `no_proxy`。
5. **smoke 流式假失败**：思考型模型先输出 reasoning，`max_tokens=128` 时正文为空；且 vLLM 0.31 的思考分片字段是 `delta.reasoning` 而非 `reasoning_content`。对策：`smoke_api.py` 兼容 `reasoning` / `reasoning_content`、把思考分片计为有效 SSE 分片，并把预算提到 512。

另有非阻塞噪音：`07_pull_from_oss.sh` 里 `ossutil ls` 的总字节解析拿到 0 GiB（新版输出列位置变化），只影响"总字节一致"这条提醒；`curl -v` 走 Windows Schannel 时会报自签 CA 吊销状态未知，Python ssl 不受影响。

## dry-run 的行为约定

演练时：

- 不发起任何 SSH / scp / rsync 连接，不等 30×10s 重试
- 不生成证书、不写 `secrets/endpoints.env`、不生成 API key
- 不下载权重、不启动 vLLM、不发 HTTPS 请求
- 每个子步骤照常写 JSON 片段、照常汇总，`results/02-setup-latest.json` 里 `dry_run=true`

**唯一写入**是 `results/02-setup-latest.json`（报告）；`secrets/` 下文件不会改动（已核对时间戳）。

无实例演练时目标显示为 `root@<未创建实例>` 是预期行为；`overall=warn` 来自「没有可用目标」和「没有目标公网 IP」两条提醒。真跑的 `overall=warn` 则来自「本机无 rsync（tar 降级）」和「磁盘低于两套权重阈值」两条非致命提醒。

## 输出

| 文件 | 内容 |
|---|---|
| `results/02-setup-latest.json` | 汇总报告：`layer`、`dry_run`、`with_model`、`overall`、`steps[]` |
| `results/02-setup-live.log` | 默认真跑（装环境 + 证书）完整日志 |
| `results/02-setup-with-model*.log` | `--with-model` 各次真跑日志（含失败与最终通过） |

真跑产出：远端 `/root/qwen4-test`、`/data/venv`、`/data/certs`、`/data/models/Qwen4-35B-A3B-AWQ-INT4`、`/data/logs/vllm_awq.log`、`/root/.qwen4_api_key`，以及本地 `secrets/certs/`。

## 当前仍需注意

- **磁盘只剩约 15GiB**：99GiB 系统盘扣掉 venv 8GiB + 权重 42.64GiB。够跑单臂 AWQ，但**放不下第二套 FP8 权重**（`00_preflight.sh` 的 120GiB 阈值就是为两轮测评设的）。要跑第二轮需扩容系统盘或改用 OSS 直读。
- **实例在计费**：抢占式 ¥5.474/h，且设了自动释放时间。不用时走 05 层停机。
- `stage-manifest.json` 本地缺失，本轮权重只比了个数和总大小，没做逐文件 sha256。

## 验证结果

| 场景 | 结果 |
|---|---|
| 7 个子步骤 + 顶层 + 公共库 `bash -n` | 通过 |
| `--dry-run` 默认 / `--with-model` / `--check-only` | 退出 0，7 步全演练 |
| 真跑（无实例） | 退出 1，门禁拒绝，未 SSH |
| `--dry-run --ip 1.2.3.4` / 非法 `--model-source` / `--help` | 均符合预期 |
| **真跑 `--check-only`** | 退出 0，SSH 通、项目已同步、前提校验报磁盘阈值 |
| **真跑默认（装环境 + 证书）** | 退出 0，vLLM 0.31 / torch cu130 / Qwen4 架构齐备，证书 SAN 含 EIP |
| **真跑 `--with-model`** | 退出 0，7 步 03~07 全 pass，smoke 4/4 |
| secrets 文件是否改动 | 真跑按设计更新 `endpoints.env` 的 `SELF_BASE_URL`；演练时不改动 |

## 下一步

```bash
bash scripts/03_manual_test.sh                      # 默认只读盘点代理/快照/端点
bash scripts/03_manual_test.sh --snapshot-cmd sync  # 把新 EIP 同步成 active 快照
```

03 层已实现，人工体验可直接用 `app/api_proxy.py` 与本地 harness。配置值见 `secrets/endpoints.env`。
