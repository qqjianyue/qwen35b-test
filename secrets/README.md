# secrets/ · 凭据与端点配置

**这个目录下的 `.env` 文件不要提交到仓库**（`.gitignore` 已忽略 `secrets/*.env`）。

## 文件清单

| 文件 | 在哪用 | 是否提交 | 用途 |
|---|---|---|---|
| `aliyun.env` | **本地** | ❌ 不提交 | 阿里云 AccessKey + 实例创建的全部参数（地域/规格/磁盘/计费/网络/密钥对） |
| `endpoints.env` | **本地** | ❌ 不提交 | 百炼 API Key、自建端点 base_url/密钥、harness 配置 |
| `aliyun.env.example` | — | ✅ 提交 | 模板 |
| `endpoints.env.example` | — | ✅ 提交 | 模板 |

> `aliyun.env` **本地**用（创建实例的脚本跑在本地）。
> `endpoints.env` **本地**用（harness、评测脚本在本地）。
> 服务器上**不放**这两个文件 —— 服务器只需要自建端点的三个环境变量，
> `run_round.sh` 会自动导出给 `run_eval.py`，百炼 Key 不落服务器。

## 用法

```bash
# 本地
cp secrets/aliyun.env.example secrets/aliyun.env       # 阿里云凭据 + 建机参数
cp secrets/endpoints.env.example secrets/endpoints.env   # 百炼 Key + 端点

# 脚本会自动读取（如果 env 文件存在）
set -a; . secrets/aliyun.env; set +a
```

### `aliyun.env` 最小必填项

```bash
ALIYUN_ACCESS_KEY_ID=...            # RAM 子账号
ALIYUN_ACCESS_KEY_SECRET=...
ALIYUN_SSH_SOURCE_CIDR=1.2.3.4/32   # 你的公网 IP（安全组只放行它）
ALIYUN_PUBLIC_KEY=ssh-ed25519 AAA... # ~/.ssh/aliyun_qwen4.pub 的整行
```

**其余全部留空，脚本会自动探测并回填**：可用区、VPC、交换机、安全组、镜像、
密钥对名、实例 ID、公网 IP、系统盘 ID。

### `endpoints.env` 最小必填项

```bash
BAILIAN_API_KEY=sk-...
```

## 安全提醒

- AccessKey 建议在阿里云 RAM 里建一个**受限子账号**，不要用主账号 AK。
- 给这个子账号的最小权限（创建实例脚本需要这些）：

  | 分类 | 动作 |
  |---|---|
  | 查 | `ecs:Describe*`（Instances / Disks / Images / VSwitches / SecurityGroups / KeyPairs / Regions / Zones / AvailableResource / SpotPriceHistory / SpotAdvice / InstanceTypes） |
  | 查（VPC） | `vpc:DescribeVpcs`、`vpc:DescribeVSwitches` |
  | 建 | `vpc:CreateVpc`、`vpc:CreateVSwitch`、`ecs:CreateSecurityGroup`、`ecs:AuthorizeSecurityGroup`、`ecs:ImportKeyPair`、`ecs:CreateSnapshot` |
  | 机器 | `ecs:RunInstances`、`ecs:StartInstance`、`ecs:ReleaseInstance` |
  | 磁盘 | `ecs:ModifyDiskAttribute`、`ecs:DeleteDisk` |

- `ALIYUN_PUBLIC_KEY` 是**公钥**，不敏感；`ALIYUN_ACCESS_KEY_SECRET` 和 `BAILIAN_API_KEY` 是真密钥，**不要贴进聊天**。
- 实验结束后在阿里云控制台**禁用/删除**这个 AK；`endpoints.env` 里的百炼 API Key 同理，用完可轮换。
- 保留的系统盘会**按量付费**，实验结束记得 `03_destroy_instance.sh --release-disk` 或到控制台手动释放。
