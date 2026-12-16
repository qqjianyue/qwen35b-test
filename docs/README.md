# 文档索引

本目录是**唯一入口**。文档按「现行操作 / 查阅参考 / 历史档案」三层组织：

| 目录 | 性质 | 什么时候看 |
|---|---|---|
| [`steps/`](steps/README.md) | **现行操作文档**，与 `scripts/` 顶层 7 入口一一对应 | 要跑某一步、查参数/输入/门禁/输出时 |
| [`reference/`](reference/) | 仍有查阅价值的知识、配置模板、实测结论 | 要查选型依据、量化账、证书、API 快照、跑分结果时 |
| [`_archive/`](_archive/) | 历史记录与未落地设计稿，**只读**，不参与常规验证 | 要追溯某次实测、某条旧结论的来历时 |

> 顶层编号文档（旧 `docs/00-…` ~ `docs/15-…`）已全部归入 `reference/` 或 `_archive/`。
> 它们的编号来自早期「6 步 / 两轮三臂」设计，与 `steps/` 的 00~06 分层编号**不是同一套**，别混用。

---

## 一、项目背景（一句话）

在阿里云 ECS 上租一台 **NVIDIA L20 48GB**（`ecs.gn8ia.4xlarge`）跑 **Qwen4-35B-A3B-AWQ-INT4**，
通过 vLLM 暴露 OpenAI 兼容 API，本地用 `app/api_proxy.py` 固定入口接入智能体 / harness，
并与**阿里云百炼官方 API** 做人工体验 + 自动化测评对比。

> 口径提醒：早期总纲（[`_archive/00-总体方案.md`](_archive/00-总体方案.md)）写的是「两轮 FP8 + AWQ、三臂对比」。
> 当前实际跑通的是**单臂 AWQ INT4**（磁盘只够一套权重，FP8 轮未执行），自动化测评层（04）尚未实现。
> 以 `steps/` 的记录为准，历史总纲只作背景。

## 二、7 入口 → 文档

| 层 | 顶层入口 | 文档 | 状态 |
|---|---|---|---|
| 00 | `scripts/00_preflight.sh` | [00_preflight.md](steps/00_preflight.md) | ✅ 只读预检，产出 `results/preflight-selected.env` |
| 01 | `scripts/01_create_instance.sh` | [01_create_instance.md](steps/01_create_instance.md) | ✅ 已真跑；新实例默认 EIP，已有实例不动 |
| 02 | `scripts/02_setup_remote.sh` | [02_setup_remote.md](steps/02_setup_remote.md) | ✅ 已真跑（装环境 / OSS 权重 / HTTPS 服务 / smoke 4/4） |
| 03 | `scripts/03_manual_test.sh` | [03_manual_test.md](steps/03_manual_test.md) | ✅ placeholder 层：准备工作 + harness 入口指引 |
| 04 | `scripts/04_benchmark.sh` | [04_benchmark.md](steps/04_benchmark.md) | ⬜ 脚本与实现均待实现，仅保留入口与文档占位 |
| 05 | `scripts/05_maintain_instance.sh` | [05_maintain_instance.md](steps/05_maintain_instance.md) | ✅ 默认只读体检，变更需 `--yes` |
| 06 | `scripts/06_destroy_instance.sh` | [06_destroy_instance.md](steps/06_destroy_instance.md) | ✅ 已真跑；默认删机器、留盘留 EIP |

约定：顶层脚本只做**参数解析、调度、汇总**，业务逻辑在 `scripts/<层号>/` 子目录，公共库在 `scripts/_lib/`；
所有入口支持 `--help`；只读层绝不创建云资源；状态与报告统一写 `results/`，凭据只在 `secrets/`。

## 三、常用命令速查

```bash
# 凭据（首次）
cp secrets/aliyun.env.example secrets/aliyun.env

# 主流程
bash scripts/00_preflight.sh                 # 只读，选规格
bash scripts/01_create_instance.sh --dry-run # 演练
bash scripts/01_create_instance.sh           # 建/接入实例
bash scripts/02_setup_remote.sh              # 装环境、起服务
bash scripts/03_manual_test.sh               # 起代理 / 同步快照 / 打印 harness 配置

# 维护与清理
bash scripts/05_maintain_instance.sh         # 默认只读体检
bash scripts/06_destroy_instance.sh --dry-run

# 验证
bash tests/run_all.sh
bash scripts/local/gitleaks_scan.sh
```

## 四、reference/ 索引

| 文件 | 内容 |
|---|---|
| [01-平台与采购.md](reference/01-平台与采购.md) | 平台选型、规格/价格实测、RAM 权限、控制台兜底、人工准备清单 |
| [02-环境准备.md](reference/02-环境准备.md) | 输入清单、脚本清单、目标环境、常见报错与处理、带宽实测 |
| [03-服务启动参数矩阵.md](reference/03-服务启动参数矩阵.md) | vLLM 启动参数与取舍（「两轮 × 两模式」为早期设计，部分口径已过期） |
| [04-本地接入与人工体验.md](reference/04-本地接入与人工体验.md) | HTTPS 自签证书、SSH 隧道、harness 配置模板、Windows curl 坑 |
| [08-量化档位与选型.md](reference/08-量化档位与选型.md) | 三个精度轴、显存/内存账、量化档位对照与选型 |
| [13-OSS直读运行与存储成本.md](reference/13-OSS直读运行与存储成本.md) | OSS 挂载实测、存储成本账、显存与上下文参数实测 |
| [14-API快照.md](reference/14-API快照.md) | `active/offline-api-{ip}.json` 机制、`app/api_proxy.py` 配套用法（与 03 层强相关） |
| [15-自建题库跑分与GPT-6.2对比.md](reference/15-自建题库跑分与GPT-6.2对比.md) | 61 题跑分结果与结论边界（04 层未来的输入） |
| [需求原文.txt](reference/需求原文.txt) | 原始 7 步需求，是分层设计的依据 |
| [资源优化.png](reference/资源优化.png) / [资源汇总.png](reference/资源汇总.png) | 资源方案示意图 |

## 五、_archive/ 说明

只读档案，包含：早期总纲 `00-总体方案.md`、未落地的两轮三臂设计稿（`05-测评与对比.md`、`09-两轮测试执行清单.md`）、
被 05 层取代的 `06-抢占式运维手册.md`、以及带日期的实测/问题记录（`07`、`10`、`11`、`12`）。

这些文件保留了大量实测数据（价格、带宽、显存账、踩坑定位），**不作为操作依据**；其中引用的脚本多已归档到
`scripts/_legacy/` 或删除。要复现或查证时再看，不要按里面的命令行直接执行。

旧脚本与旧测试的归档位置：`scripts/_legacy/`、`tests/_legacy/`（顶层 `tests/run_all.sh` 自动跳过）。
