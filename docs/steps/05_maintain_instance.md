# 05 · 维护实例（停 / 启 / 备份 / 清理 / 盘点）

入口：`scripts/05_maintain_instance.sh`

## 定位

对应原始请求第 6 条「维护环境，停止实例或者重启实例的操作」。这一层是**唯一**会碰已有实例生命周期的层，所以设计上把「看」和「动」严格分开：

| 模式 | 触发 | 是否改变云资源 |
|---|---|---|
| 体检（默认） | 不带参数 / 只带 `--audit` | 只读：`Describe*` + SSH 只读命令 |
| 演练 | `--dry-run` + 任意动作 | 不改变，只打印「将执行什么」 |
| 变更 | `--stop` / `--start` / `--snapshot` / `--clean-disk` | 需要一次确认（`--yes` 或终端输入 `yes`） |

## 运行

```bash
# 1) 只读体检（默认，什么都不改）
bash scripts/05_maintain_instance.sh

# 2) 盘点计费资源（只读，含跨地域找遗留）
bash scripts/05_maintain_instance.sh --audit --all-regions

# 3) 演练所有动作：不停不启不打快照不清理
bash scripts/05_maintain_instance.sh --dry-run \
    --stop --start --snapshot --clean-disk --audit

# 4) 停止实例（停机不收费优先；抢占式会提示停它省不了钱）
bash scripts/05_maintain_instance.sh --stop --yes

# 5) 启动 + 复查 IP / SSH / 服务
bash scripts/05_maintain_instance.sh --start --yes

# 6) 停完再启（重启）
bash scripts/05_maintain_instance.sh --restart --yes

# 7) 改动前打一份系统盘快照
bash scripts/05_maintain_instance.sh --snapshot --yes

# 8) 清理远端缓存与旧日志（不动 models / venv / certs）
bash scripts/05_maintain_instance.sh --clean-disk --yes

# 9) 停止并顺手把 EIP 也释放（下次 IP 会变）
bash scripts/05_maintain_instance.sh --stop --release-eip --yes
```

## 参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `--dry-run` | 关 | 演练：所有副作用降级为打印，只读查询照常 |
| `--yes` / `-y` | 关 | 跳过确认（无人值守 / 脚本调用） |
| `--force` | 关 | 跳过「02 层正在跑」的并发检查 |
| `--stop` | 关 | 停止实例（`StopCharging` 优先，抢占式退化为 `KeepCharging`） |
| `--start` | 关 | 启动实例 → 等 Running → 复查公网 IP / SSH / `/health` |
| `--restart` | 关 | 等价 `--stop --start` |
| `--snapshot` | 关 | 系统盘快照（按容量计费，每次跑多一份） |
| `--clean-disk` | 关 | 远端清 pip/uv/torch 缓存、`__pycache__`、`.pyc`、旧 vllm 日志 |
| `--clean-hf-cache` | 关 | 在 `--clean-disk` 基础上额外清 `/root/.cache/huggingface` |
| `--audit` | 关 | 计费资源盘点（实例/云盘/快照/EIP/NAT） |
| `--all-regions` | 关 | 盘点时额外扫 6 个常见地域 |
| `--release-eip` | 关 | 停止后解绑并释放 EIP |
| `--instance-id` / `--region` / `--ip` | plan 为准 | 手工指定目标（默认按 01 层 plan 解析） |

## 子步骤

| 子脚本 | 做什么 | 副作用 |
|---|---|---|
| `05/01_status.sh` | 实例状态/计费方式、公网入口（EIP 详情）、服务 `/health`、GPU、`/data` 磁盘、负载 | 无 |
| `05/02_stop_instance.sh` | `StopInstance`（模式按计费方式选）、轮询 Stopped、可选释放 EIP | 停实例 / 释放 EIP |
| `05/03_start_instance.sh` | `StartInstance` → 等 Running → IP 变化则同步 plan/gpu.env → 等 SSH → 探 `/health` | 起实例 |
| `05/04_snapshot_system_disk.sh` | `CreateSnapshot`（名称带时间戳），并轮询到 `accomplished` 才报成功 | 生成快照 |
| `05/05_clean_remote_disk.sh` | 远端清理脚本经 stdin 交给 `bash -s` 执行，打印前后 `df` 与 `/data` Top5 | 删缓存/旧日志 |
| `05/06_cost_audit.sh` | 逐地域列实例/盘/快照/EIP/NAT，标记「在计费但不服务」的项 | 无 |

公共实现都在 `scripts/_lib/instance.sh`：`inst_init`（目标解析 + CLI/凭据）、`az`、`inst_status`、`inst_public_ip`、`inst_wait_status`、`inst_create_snapshot`、`inst_confirm`、`inst_require_not_busy`、`inst_run_script`、`layer_report`。

## 三条安全约定

1. **默认只读**：不带动作参数时只跑 `05/01`，一个 `Stop`/`Create` 都不发。
2. **一次确认**：顶层把本次计划动作列出来，只问一次；非交互环境没有 `--yes` 就不动手。
3. **并发保护**：`results/.setup.*` 或 `02-setup-live.log` 最近 15 分钟内有写入 → 认定 02 层仍在跑，拒绝停机/启机/清盘（`--force` 才放行）。这是为了防止把另一条流程正在跑的实例停掉。

另外 `--start` 会在公网 IP 变化时反写 `results/01-plan.env` 的 `PLAN_PUBLIC_IP` 和 `secrets/gpu.env` 的 `GPU_PUBLIC_ADDR`，否则 03 层代理会一直指向旧 IP。

4. **凭据脱敏**：远端 `pgrep -af` 会把 vLLM 完整命令行带回来，其中含 `--api-key`；`05/01` 打印前统一替换为 `***`，报告 JSON 与日志里不会出现明文 key。

## 输出

| 文件 | 内容 |
|---|---|
| `results/05-maintain-latest.json` | `layer`、`dry_run`、`region`、`instance_id`、`actions`、`overall`、`steps[]` |
| `results/05-maintain.env` | `MAINTAIN_LAST_ACTION` / `MAINTAIN_LAST_AT` / `MAINTAIN_INSTANCE_ID` / `MAINTAIN_STOP_MODE` / `MAINTAIN_LAST_SNAPSHOT` |

## 验证结果（本轮实测，目标 `i-bp1cu57ndomatuaiy33q`）

| 场景 | 结果 |
|---|---|
| 16 个新脚本 `bash -n` + 两个入口 `--help` | 通过 |
| 默认只读体检（02 层还在装 vLLM 时） | 退出 0，如实报出 Running / EIP `120.27.207.163`（200Mbps PayByTraffic）/ 服务未起，`overall=warn` |
| 默认只读体检（02 层跑完、服务已起） | 退出 0：`https:OK`、单进程 `/data/venv/bin/vllm serve …`、GPU 41687/46068 MiB、`/data` 85% 触发清理提醒 |
| 凭据脱敏 | 远端命令行里的 `--api-key` 被替换为 `***`，报告与日志无明文 |
| `--audit` | 退出 0：实例 1、云盘 1（100GiB，已挂载）、快照 0、EIP 1（InUse）、NAT 0，无遗留 |
| `--audit --all-regions` | 退出 0：其余 5 个地域均为 0，扫描未报错 |
| `--dry-run --stop --start --snapshot --clean-disk --release-eip --audit` | 退出 0，`overall=pass`，六个步骤全部降级为打印 |
| `--stop`（02 层在跑，无 `--yes`） | 退出 1，被并发保护拦下：`02 层流程似乎正在运行…拒绝变更` |
| 副作用核对 | 实例仍 Running（未被停）、无新快照、`secrets/` 未被改写 |

体检里「服务没有响应」是如实提醒：那一轮 02 层正在装 vLLM，8000 端口还没起来；`overall=warn` 不代表脚本有问题。

## 与前后层的关系

```
02_setup_remote.sh  装环境、备权重、起服务
03_manual_test.sh   代理 + 快照 + 人工体验
04_benchmark.sh     批量测评（待实现）
05_maintain_instance.sh  ← 本层：停机省钱 / 起机恢复 / 备份 / 清盘 / 盘点
06_destroy_instance.sh   彻底清理（不需要环境时）
```

## 下一步

不需要这套环境时：`bash scripts/06_destroy_instance.sh --dry-run` 先看清要删什么，再 `--yes` 执行。
