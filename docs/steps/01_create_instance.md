# 01 · 创建 / 接入 ECS 实例

入口：`scripts/01_create_instance.sh`

## 目标

读取 00 层选出的规格，创建或接入阿里云 GPU 实例，确保 SSH 公网入口可用。

**两条硬规则：**

1. 实例已经存在时**绝不新建**，公网入口也**保持不动**（不申请/绑定/释放 EIP）。
2. 新建实例**默认用 EIP**（按流量、峰值 200Mbps）：创建时不分配 NAT 公网 IP，再单独申请 EIP 绑定。这样实例重建后 EIP 可重绑、IP 不变，缓解项目「外网 IP 会变」的痛点。只有显式 `--use-nat-ip` 才回退到 NAT 公网 IP。

## 输入

| 输入 | 作用 |
|---|---|
| `results/preflight-selected.env` | 必选。00 层选出的规格、可用区、价格、硬件信息 |
| `results/preflight-latest.json` | 门禁。`overall=fail` 时拒绝继续；缺失时只警告 |
| `secrets/aliyun.env` | 凭据与原有配置；新层会回填实例 ID / IP 等状态 |
| `secrets/gpu.env` | 已有实例的 IP / EIP 状态（旧 20_gpu_access.sh 使用） |

## 运行

```bash
# 先看会做什么，不创建任何资源
bash scripts/01_create_instance.sh --dry-run

# 真正创建（没有实例时）或接入（已有实例时）
bash scripts/01_create_instance.sh

# 已有实例，但想强制新建一台（谨慎）
bash scripts/01_create_instance.sh --force-create

# 显式指定要接入的实例 ID
bash scripts/01_create_instance.sh --instance-id i-bp14tpg115agiz7r41hh

# 新实例改用 NAT 公网 IP（默认用 EIP；仅当 EIP 不可用时回退）
bash scripts/01_create_instance.sh --use-nat-ip

# 不检查 / 创建 EIP（连公网入口都不碰）
bash scripts/01_create_instance.sh --skip-eip

# 显式触发模型 OSS 中转（默认绝不自动触发）
bash scripts/01_create_instance.sh --with-model-to-oss --oss-cmd run
```

## 参数

| 参数 | 说明 |
|---|---|
| `--dry-run` | 只做判断与 CLI 本地参数校验，不创建资源 |
| `--force-create` | 忽略已有实例 ID，强制新建 |
| `--instance-id` | 指定已有实例 ID，跳过创建 |
| `--postpaid` | 强制按量付费（配额/缺货时用） |
| `--use-nat-ip` | 新实例改用 NAT 公网 IP（默认 EIP；仅 EIP 不可用时的回退） |
| `--skip-eip` | 跳过公网入口检查（连只读查询也不做） |
| `--with-model-to-oss` | 调用 01/05 子步骤；默认关闭 |
| `--oss-cmd` | 传给旧 `10_stage_to_oss.sh` 的命令，默认 `run` |

## 子步骤

| 子脚本 | 做什么 | 旧脚本归属 |
|---|---|---|
| `01/01_setup_network.sh` | 读 selected env，查实例是否已存在，**按选中可用区匹配/复用交换机**（找不到才让旧脚本自建），写 `results/01-plan.env` | 旧 `01_create_instance.sh` 的可用区判断 |
| `01/02_security_keypair.sh` | 准备本机 SSH 密钥、探测公网出口 IP、确定密钥对名 | 旧 `01_create_instance.sh` §3/§5 |
| `01/03_create_instance.sh` | 仅在 `PLAN_NEED_CREATE=1` 时委托旧脚本创建 ECS；默认设 `InternetMaxBandwidthOut=0`（不分配 NAT 公网 IP），回填状态 | 旧 `01_create_instance.sh` 整体 |
| `01/04_public_ip_eip.sh` | 已有实例只读记录、保持不动；新实例默认申请按流量 200Mbps EIP 并绑定（`--use-nat-ip` 回退） | 旧 `20_gpu_access.sh` |
| `01/05_model_to_oss.sh` | 显式触发时才调用，受控入口 | 旧 `10_stage_to_oss.sh` |

## 已有实例的处理

01/01 会按以下顺序找实例 ID：

1. `--instance-id` 参数
2. `secrets/aliyun.env` 的 `ALIYUN_INSTANCE_ID`
3. `secrets/gpu.env` 的 `GPU_INSTANCE_ID`

找到后调 `DescribeInstances`。解析时用 **tab 分隔**避免空字段塌陷；公网 IP 会同时兼容 `PublicIpAddress`（NAT IP）和 `EipAddress`（EIP 绑定），`ZoneId` 兼容顶层和 `Placement` 两种返回。只要状态不是 `Deleted`，就：

- `PLAN_NEED_CREATE=0`
- 跳过 01/02 和 01/03
- 01/04 **只读记录**当前公网入口，**不申请/绑定/释放任何 EIP**（公网入口保持不动）
- 用实例真实的规格和可用区覆盖 00 层选择结果（避免报告与实例不一致）

只有显式 `--force-create` 才会忽略已有实例。

## 公网入口 / EIP 规则

**已有实例：保持不动。** 只读查询当前公网 IP 并记录到状态文件；不会把 NAT IP 换成 EIP，也不会解绑/释放现有 EIP。若实例既无公网 IP、`gpu.env` 里也没有 EIP，只提示手工补绑命令，不自动动作。

**新实例：默认 EIP。** 分两步：

1. `01/03` 创建实例时设 `ALIYUN_INTERNET_MAX_BANDWIDTH_OUT=0` + `ALIYUN_WAIT_FOR_PUBLIC_IP=0` —— 实例**不分配 NAT 公网 IP**，等 `Running` 即视为就绪（不白等公网 IP）。
2. `01/04` 委托旧 `20_gpu_access.sh up` 申请**按流量计费、峰值 200Mbps** 的 EIP 并绑定，同时放行 22（当前出口 IP）并绑定本项目密钥对。该脚本幂等：已有 EIP 会复用。

- 显式 `--use-nat-ip`：新实例走 NAT 公网 IP（带宽沿用配置，默认 30Mbps），不申请 EIP——仅当 EIP 不可用时的回退。
- EIP 申请失败时，01/04 明确报错并打印补绑命令 `bash scripts/local/aliyun/20_gpu_access.sh <iid> up`。
- 01 层只记录 EIP 归属；**释放还是保留**留到 05 停止 / 06 销毁时询问。

### 为什么默认 EIP（而不是 NAT 公网 IP）

两者网速一样，都由带宽上限决定（当前配置的差异只是 NAT=30Mbps、EIP=200Mbps，把 NAT 调到 200 也一样快）。选 EIP 的真正原因是**IP 稳定**：抢占式实例被回收、重建实例后，EIP 解绑重绑即可保持 IP 不变，代理目标、API 快照、harness 配置都不用改。

### 旧创建脚本的配套改动

`scripts/local/aliyun/01_create_instance.sh` 的「等待实例就绪」循环新增开关 `ALIYUN_WAIT_FOR_PUBLIC_IP`（默认 `1`，保持旧行为）：设为 `0` 时实例 `Running` 即 break，不再死等公网 IP（80×5 秒）。01/03 在 EIP 分支通过 overlay 传入 `0`。

## 模型 OSS 中转

按你的要求，模型获取采用 OSS 中转，并且：

1. **只在服务器启动前触发**（属于 01 层，不是 02 层）
2. **默认不调用**，必须显式 `--with-model-to-oss`
3. 已经下载并校验过的，旧脚本会幂等跳过，不会重复下载

## 输出

| 文件 | 内容 |
|---|---|
| `results/01-plan.env` | 决策：是否新建、实例 ID、规格、可用区、IP、SSH CIDR、密钥 |
| `results/01-create-latest.json` | 汇总报告，含 `overall` 与 `plan` |
| `secrets/aliyun.env` | 回填实例 ID / 公网 IP / VPC / 安全组 / 密钥对 / 系统盘 ID |
| `secrets/gpu.env` | 回填 `GPU_INSTANCE_ID` / `GPU_PUBLIC_ADDR` 等 |

## 兼容说明

为了让新层用临时 overlay 传入 00 层选出的规格，旧 `scripts/local/aliyun/01_create_instance.sh` 顶部的一行做了向后兼容修改：

```bash
ENV_FILE="${ENV_FILE:-$ROOT/secrets/aliyun.env}"
```

默认值不变；新层会复制一份 secrets 文件到 `results/.create.*/`，改掉规格/可用区/磁盘大小后调用它，成功后把状态回填真实 secrets 文件。overlay 权限 600，用完删除。

## 下一步

```bash
bash scripts/02_setup_remote.sh
```

02 层已实现并在真实实例上跑通，详见 [02_setup_remote.md](02_setup_remote.md)。
