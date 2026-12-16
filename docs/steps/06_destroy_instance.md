# 06 · 清理测试环境（销毁实例与相关资源）

入口：`scripts/06_destroy_instance.sh`

## 定位

对应原始请求第 7 条「清理测试环境」。这一层是全流程中**唯一不可逆**的一层，所以它的默认行为不是「删得最干净」，而是**「删机器、留数据」**：

| 资源 | 默认行为 | 想改用什么参数 |
|---|---|---|
| ECS 实例 | 删除（`--Force true`） | 不可选（否则不叫销毁） |
| 系统盘 | **保留**（盘上有权重/venv，下次可挂载复用） | `--release-disk` 一并删除 |
| 销毁前快照 | **不打**（按容量计费；权重在 OSS，重建更便宜） | `--snapshot` 打一份 |
| EIP | 保留（闲置保有费很低） | `--release-eip` 释放 |
| 安全组 / 密钥对 | 保留（免费） | `--cleanup` 删除 |
| 快照（历史） | 全保留（回滚用） | 控制台手动删 |
| VPC / 交换机 / OSS 模型 / AccessKey / 本地私钥 | 永远不动 | — |

保留盘的代价是持续按量计费（100GiB ESSD PL1 ≈ ¥0.35/h），所以脚本每次都会把这句话再提醒一遍。

## 运行

```bash
# 1) 演练：只盘点和打印，一个资源都不删
bash scripts/06_destroy_instance.sh --dry-run

# 2) 只盘点（不带 --yes 时，真跑会在确认环节停下，什么都不删）
bash scripts/06_destroy_instance.sh

# 3) 标准销毁：删实例 → 保留盘/EIP/安全组（不打快照）
bash scripts/06_destroy_instance.sh --yes

# 4) 彻底停费：连系统盘、EIP 一起清
bash scripts/06_destroy_instance.sh --release-disk --release-eip --yes

# 5) 连本项目建的安全组、密钥对一起清（账号原有资源不动）
bash scripts/06_destroy_instance.sh --release-disk --release-eip --cleanup --yes

# 6) 要一份可回滚的盘：先打快照，等它 accomplish 再删
bash scripts/06_destroy_instance.sh --snapshot --yes
bash scripts/06_destroy_instance.sh --snapshot --release-disk --yes   # 打完快照再删盘
```

## 参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `--dry-run` | 关 | 演练：只做只读盘点与打印 |
| `--yes` / `-y` | 关 | 跳过确认；非交互环境不加就只盘点 |
| `--force` | 关 | 跳过「02 层正在跑」的并发检查（危险） |
| `--release-disk` | 关 | 一并删除系统盘 |
| `--release-eip` | 关 | 解绑并释放 EIP |
| `--cleanup` | 关 | 删除 secrets 里记录的、本项目建的安全组与密钥对 |
| `--snapshot` | 关 | 销毁前打一份系统盘快照，并等它 `accomplished` 才继续（最多 30 分钟）|
| `--no-snapshot` | 关 | 兼容旧写法的空操作（默认已不打快照）|
| `--instance-id` / `--region` / `--ip` | plan 为准 | 手工指定目标 |

## 子步骤

| 子脚本 | 做什么 | 幂等性 |
|---|---|---|
| `06/01_preflight_inventory.sh` | 盘点实例/云盘/快照/EIP，打印「将删 / 将留」，并把系统盘 ID 写到 `FRAGMENT_DIR/06_disk_id.txt` | 只读 |
| `06/02_stop_service.sh` | 远端 `systemctl stop` + `TERM`/`KILL` vLLM；SSH 不通只警告 | 多次执行无副作用 |
| `06/03_snapshot_system_disk.sh` | 仅 `--snapshot`：打 `qwen4-final-<时间戳>` 并**轮询到 accomplished**；失败/超时且要删盘则直接失败，不留「假保险」 | 每次多一份，默认关闭 |
| `06/04_release_instance.sh` | `DeleteInstance --Force true`，再轮询确认消失 | `NotFound` 视为成功 |
| `06/05_release_disk.sh` | 按记录的 DiskId `DeleteDisk`（仅 `--release-disk`） | 盘不存在视为成功 |
| `06/06_release_network.sh` | EIP 解绑+释放（`--release-eip`）；安全组/密钥对删除（`--cleanup`） | `NotFound` 视为成功 |
| `06/07_verify_gone.sh` | 核对实例/盘/EIP 是否消失，列剩余计费项，收尾本地状态 | 只读 + 本地状态写入 |

### 为什么要先记 DiskId

实例删掉以后 `DescribeDisks --InstanceId` 就查不到了，`--release-disk` 需要精确的 DiskId 才能删「本项目那块盘」而不是别人的盘。所以 06/01 先把 DiskId 落到片段目录，06/05 优先用它，取不到才回退按实例查。

### 收尾写了什么

实例确认消失后（且非演练）：

- `secrets/aliyun.env`：清空 `ALIYUN_INSTANCE_ID` / `ALIYUN_PUBLIC_IP` / `ALIYUN_SYSTEM_DISK_ID`
- `secrets/gpu.env`：清空 `GPU_INSTANCE_ID` / `GPU_PUBLIC_ADDR`
- `results/01-plan.env`：`PLAN_NEED_CREATE=1`，清空 `PLAN_INSTANCE_ID` / `PLAN_PUBLIC_IP` / `PLAN_EXIST_STATUS`
- 生成 `results/06-destroy.env` 作为销毁记录

清空 `PLAN_PUBLIC_IP` 很关键：02 层的真跑门禁依赖它，留着旧 IP 会让下一次 02 去连一台已经不存在的机器。

## 门禁：为什么默认不会误删

1. **先盘点后动手**：06/01 永远先跑，并且是只读的。
2. **非 `--yes` 不动手**：非交互环境下没有 `--yes` 就只打印计划然后退出 0。
3. **并发保护**：`results/.setup.*` 或 `02-setup-live.log` 最近 15 分钟内有写入 → 认定 02 层仍在跑，直接拒绝（`--force` 才放行）。这条是为了避免「另一个实例还在装环境，这边把它删了」。
4. **只删自己建的**：安全组/密钥对只删 `secrets/` 里记录的那几个；VPC、交换机、OSS 一律不碰。

## 输出

| 文件 | 内容 |
|---|---|
| `results/06-destroy-latest.json` | `layer`、`dry_run`、`region`、`instance_id`、`release_disk`、`release_eip`、`cleanup`、`snapshot`、`overall`、`steps[]` |
| `results/06-destroy.env` | `DESTROYED_AT`、`DESTROYED_INSTANCE_ID`、`REGION`、`SYSTEM_DISK_ID`、各开关状态 |

## 验证结果（本轮实测，目标 `i-bp1cu57ndomatuaiy33q`）

| 场景 | 结果 |
|---|---|
| 2026-12-14 23:47 真跑 `--release-disk --release-eip --yes` | 退出 0，`overall=warn`（warn 仅来自 `--release-disk` 的提醒）；实例、系统盘、EIP 三者在云 API 复核全部 `TotalCount=0` |
| 销毁后本地状态 | `01-plan.env` 已置 `PLAN_NEED_CREATE=1` 且实例/公网 IP 清空；`secrets/gpu.env` 的 `GPU_INSTANCE_ID`/`GPU_PUBLIC_ADDR`/`GPU_EIP_*` 清空 |
| 旧行为踩坑（已修） | 旧 06/03 提交快照就往下走，结果**盘已删、快照仍 `progressing 0%`**，等于没有回滚盘 → 改为 `inst_wait_snapshot` 轮询到 `accomplished`，失败/超时且 `--release-disk` 时直接失败 |
| `--dry-run` | 退出 0，`overall=pass`；7 个步骤全为打印，实例/盘/EIP 均未变 |
| 不带 `--yes`（02 层在跑） | 退出 1，被并发保护拦下，未做任何变更 |
| 盘点正确性 | 系统盘 `d-bp1cu57ndomatuagq0my`（system / 100GiB / 随实例释放=False）被正确识别并记录 |
| 参数名踩坑 | `DescribeDisks` 不支持 `--DiskId`（只支持 `--DiskIds '["d-xxx"]'`），已修正 |

## 与前后层的关系

```
05_maintain_instance.sh   停机 / 起机 / 备份 / 盘点（可逆）
06_destroy_instance.sh    ← 本层：删实例（默认留盘留 EIP）+ 收尾本地状态
   ↓ PLAN_NEED_CREATE=1、PLAN_PUBLIC_IP 清空
00_preflight.sh → 01_create_instance.sh   下一轮重建
```

## 清理后还剩什么

| 资源 | 状态 | 处理 |
|---|---|---|
| OSS 里的模型文件（42.6GB） | 保留，约 ¥5.5/月 | 长期不用再删桶 |
| 系统盘（默认保留） | 待挂载，按量计费 | `--release-disk` 或控制台释放 |
| 快照（历史，含 `--snapshot` 打的） | 按容量计费 | 确认不用后控制台/`DeleteSnapshot` 删 |
| 安全组 / 密钥对 / VPC / 交换机 | 免费 | 需要时 `--cleanup` |
| 本地 `secrets/` 的 AccessKey、私钥 | 保留 | 下次重建直接复用 |

核对命令：`bash scripts/05_maintain_instance.sh --audit --all-regions`
