# 04 · 自动化测评与三臂对比（占位）

入口：`scripts/04_benchmark.sh`（**尚未创建**）

## 定位

对应原始需求第 5 条「选取官方平台的 qwen4-35b-a3b 的一些简单测评结果和脚本，
也跑在自定义搭建的大模型 API 上，生成测评结果进行对比」，以及第 8 步的自动化测评对比。

与 03 一样，这一层在原始设计里是 **placeholder**：暂时放着，等有确定要自动化的动作再实现。
用户已明确 **04 暂不实现，先放着**，因此本文档只记录边界、可复用资产和将来实现时的约定，不写未经验证的命令。

## 当前状态

| 项 | 状态 |
|---|---|
| `scripts/04_benchmark.sh` | ❌ 不存在（`scripts/` 顶层目前只有 6 个入口脚本） |
| `scripts/04/` 子目录 | ❌ 不存在 |
| `docs/steps/README.md` 状态表 | ⬜ 待实现 |
| 上游 | 01/02/03 已跑通；`app/api_proxy.py` 提供固定的 `http://127.0.0.1:8001/v1` 入口 |

**不要执行** `bash scripts/04_benchmark.sh`；`docs/steps/03_manual_test.md` 末尾那行「下一步」只是链路占位。

## 已有可复用资产（实现时优先复用，别重写）

| 资产 | 作用 |
|---|---|
| `scripts/eval/run_eval.py` | 多端点同题对比，纯标准库，支持 `--tag` / `--only` / `--outdir` |
| `scripts/eval/make_report.py` | 扫描 `results/**` 按臂归组，生成三臂对比报告 |
| `scripts/eval/prompts/quick_suite.jsonl` | 快速冒烟题库 |
| `scripts/bench/bench_serving.py` | TTFT / TPOT / 吞吐压测，支持 `--tag` |
| `bench/suite.json` | 自建题库（`classic-suite-v1`，61 题 / 9 类，程序判分） |
| `scripts/server/run_round.sh` | 单轮全流程：环境指纹 → 起服务 → 自检 → 压测 → 测评（现行脚本，但两轮设计未落地） |
| `app/api_proxy.py` | 固定入口，后端 IP 变化由快照自动切换，测评侧不必关心实例 IP |

设计输入（**历史口径，不保证与现状一致**）：[`_archive/05-测评与对比.md`](../_archive/05-测评与对比.md)、
[`_archive/09-两轮测试执行清单.md`](../_archive/09-两轮测试执行清单.md)；
已有跑分结果见 [`reference/15-自建题库跑分与GPT-6.2对比.md`](../reference/15-自建题库跑分与GPT-6.2对比.md)。

## 实现时的约束（沿用全项目约定）

1. 顶层入口只做参数解析、调度、汇总，子脚本放 `scripts/04/`，公共函数放 `scripts/_lib/`。
2. 默认 `--dry-run` 或只读盘点；真跑测评要显式参数，避免误打官方 API 产生费用。
3. 三臂的 `--tag` 必须分别写对，报告按 tag 归组；同一套题、同一组采样参数才有可比性。
4. 自建端点走 `http://127.0.0.1:8001/v1`（经代理），官方臂需 `secrets/endpoints.env` 里的 `BAILIAN_*`。
5. 状态与报告写 `results/`，与 00~06 层一致；凭据只在 `secrets/`。

## 与前后层的关系

```
03_manual_test.sh      人工体验（手工）+ 代理/快照/harness 入口
   ↓
04_benchmark.sh        ← 本层：自动化测评 + 三臂报告（待实现）
   ↓
05_maintain_instance.sh / 06_destroy_instance.sh
```
