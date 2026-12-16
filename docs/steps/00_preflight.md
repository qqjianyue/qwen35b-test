# 00 · 预检（只读）

入口：`scripts/00_preflight.sh`

## 目标

在买机器之前把会踩的坑查清楚，并且**在四种 L20 规格、三个可用区里选出最便宜的组合**。本层不创建任何云资源；只在本地 `results/` 写报告。

## 运行

```bash
# 默认：cn-hangzhou，比较 b / k / j 三个区
bash scripts/00_preflight.sh

# 指定地域、可用区、候选规格
bash scripts/00_preflight.sh \
  --region cn-hangzhou \
  --zones cn-hangzhou-b,cn-hangzhou-k,cn-hangzhou-j \
  --types ecs.gn8ia.2xlarge,ecs.gn8ia.4xlarge,ecs.gn8is.2xlarge,ecs.gn8is.4xlarge

# 只看输出，不写文件；已有实例时跳过 SSH 检查
bash scripts/00_preflight.sh --no-write --skip-remote
```

## 参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `--region` | `ALIYUN_REGION` 或 `cn-hangzhou` | 地域 |
| `--zones` | cn-hangzhou 时为 `b,k,j`；其它地域留空表示全部有货区 | 逗号分隔 |
| `--types` | 四种 L20 规格 | 逗号分隔 |
| `--out` | `results/preflight-latest.json` | 汇总 JSON；`--no-write` 时不写 |
| `--selected-env` | `results/preflight-selected.env` | 最便宜规格的 env 片段 |
| `--skip-remote` | 关 | 跳过已有实例的 SSH 只读检查 |
| `--no-write` | 关 | 不写 JSON / 日志，只打印 |

## 子步骤

| 子脚本 | 做什么 | 旧脚本归属 |
|---|---|---|
| `00/01_check_credentials.sh` | aliyun CLI、凭据、CLI profile、`DescribeRegions` 连通性 | 旧 `local/aliyun/00_preflight.sh` §0-1 |
| `00/02_select_sku.sh` | 查询各规格硬件配置（CPU/内存/GPU/显存），四规格 × 三可用区查库存和抢占价，选最便宜；**细粒度库存复核**剔除已售罄组合；**同价时优先已有交换机的可用区** | 新增；替代旧脚本只查单一 `ALIYUN_INSTANCE_TYPE` |
| `00/03_check_image_disk_network.sh` | 镜像、系统盘、VPC / 交换机 / 安全组、密钥对 | 旧 `local/aliyun/00_preflight.sh` §4-7 |
| `00/04_remote_readiness.sh` | 若已有实例，SSH 跑一次 `server/00_preflight.sh`；没有就跳过 | 旧 `server/00_preflight.sh` |

## 关键设计

1. **四规格比价**：`gn8ia.2xlarge` / `gn8ia.4xlarge` / `gn8is.2xlarge` / `gn8is.4xlarge` 逐个调 `DescribeAvailableResource` 和 `DescribeSpotPriceHistory`，按最新抢占价排序。结果写入 `results/preflight-selected.env`，例如：

   **两层过滤（真跑踩坑后补的，很重要）：**
   - `--DestinationResource zone` 只给**可用区级**粗粒度状态，实测出现过"它说 `WithStock`，但 `RunInstances` 报 `OperationDenied.NoStock`"。所以对粗粒度认为有货的每个区，再单独调 `--DestinationResource InstanceType --ZoneId <区> --SpotStrategy SpotAsPriceGo`，只有 `SupportedResource[].StatusCategory=WithStock` 的组合才进入比价；售罄的会打印"已售罄（SoldOut），从比价里剔除"。
   - 价格相同时，**优先已有交换机的可用区**（只读查 `DescribeVSwitches` 得到区集合）。因为 `ecs-user` 没有 `CreateVSwitch` 权限，选一个没交换机的区会导致 01 层必须额外授权才能落地。排序键为 `(价格, 无交换机优先标记, 区名)`。

   同时通过 `DescribeInstanceTypes` 打印每个候选规格的关键硬件配置：CPU 型号、核数/内存、GPU 型号与数量、单卡显存与合计显存；并把选中规格的硬件信息一并写入 env 片段：

   ```bash
   SELECTED_INSTANCE_TYPE=ecs.gn8is.2xlarge
   SELECTED_ZONE=cn-hangzhou-b
   SELECTED_SPOT_PRICE=2.883
   SELECTED_ORIGIN_PRICE=14.415
   SELECTED_CPU_MODEL=Intel Xeon(Sapphire Rapid) Gold 6462C
   SELECTED_CPU_CORES=8
   SELECTED_MEMORY_GIB=64.0
   SELECTED_GPU_SPEC=NVIDIA L20
   SELECTED_GPU_COUNT=1
   SELECTED_GPU_MEMORY_GIB=48
   ```

   如果某个候选规格在 `DescribeInstanceTypes` 里查不到（例如当前地域不可售或规格不存在），表里会显示“未找到”，但不会阻断其它规格比价。

2. **系统盘 100GB PL1**：00 层用 `ALIYUN_SYSTEM_DISK_SIZE:-100`；01/03 的 overlay 也强制写 `100`，两层已对齐。注意 `secrets/aliyun.env` 里若显式写了 `200`，00 层的打印会以配置为准并提示。

3. **远端检查是可选的**：00 层主要发生在创建实例之前，所以没有 IP 时直接跳过，不算失败。真正远端体检仍由 02 层执行。

4. **EIP 不在这里创建**：按你的要求，EIP 的申请/释放提示会放在 01（创建）和 05/06（停止、销毁）里。00 层只检查凭据和库存。

5. **模型获取不在 00 层**：OSS 中转下载会在服务器启动前触发，并且要先检查是否已下载过；这部分属于 01/02 层，避免机器起来后再花计费时间下载。

## 输出

- `results/preflight-latest.json`：机器可读汇总，含 `overall`、`selected`、`steps[]`
- `results/preflight-selected.env`：最便宜规格，供 01 层读取
- `results/preflight-latest.log`：完整文本日志

`overall` 取值：`pass`（全通过）、`warn`（有提醒无失败）、`fail`（有失败项）。

## 退出码

| 码 | 含义 |
|---:|---|
| 0 | 无失败项，可以继续 01 层 |
| 1 | 有失败项，先按日志修复 |
| 2 | 参数错误（当前入口） |

## 下一步

```bash
bash scripts/01_create_instance.sh --dry-run
```

01 层尚未实现；在那之前，旧入口 `scripts/local/aliyun/01_create_instance.sh` 仍可使用。
