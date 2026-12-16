# 03 · 本地 harness 人工体验的准备与入口

入口：`scripts/03_manual_test.sh`

## 定位

原始设计里这一层是 **placeholder**——"暂时都是手工测试，等有自动化的动作再实现实际动作"。人工体验本身（在 deepseek harness 里试用、判断回答好坏）到今天仍然是手工的，脚本不代替它。

但项目后来长出了三个可自动化的组件，所以 03 层现在把它们串成**准备工作 + 入口指引**：

| 组件 | 作用 |
|---|---|
| `app/api_proxy.py` | 固定入口 `http://127.0.0.1:8001/v1`，每 5 分钟扫快照，后端 IP 变了自动切换 |
| `scripts/local/aliyun/23_sync_api_snapshot.sh` | 生成 `app/config/active-api-{ip}.json`，即代理的后端目标来源 |
| `scripts/local/compare_endpoints.py` | 把同一条 prompt 并排发给自建端与官方百炼端，辅助人工对比 |

**默认全部只读**：探测代理状态、盘点快照、打印可粘贴的 harness 配置。只有显式参数才做有副作用的动作。

## 当前实际状态（已实测）

| 项 | 状态 |
|---|---|
| 代理 8001 | 未运行 |
| 快照 | `active 0 · offline 1`（`offline-api-47.114.58.176.json`，destroyed） |
| 云端实例 | `i-bp14tpg115agiz7r41hh` 已不存在（已销毁） |
| 端点配置 | `SELF_*` 已配置；`BAILIAN_*` 全部未配置 |

所以现在跑 03 层只会得到准备动作和指引，`/v1/*` 会返回 503 `no_active_target`、官方臂也无法对比。**这是预期状态**：要先走 01 建实例 + 02 起服务，再 `--snapshot-cmd sync`。

## 运行

```bash
# 默认只读：看代理/快照状态 + 打印 harness 配置与入口
bash scripts/03_manual_test.sh

# 完整演练：不起停代理、不写快照、不发请求
bash scripts/03_manual_test.sh --dry-run \
    --proxy-cmd start --snapshot-cmd sync --compare --prompt "解释一下 MoE"

# 启动代理（已在跑则幂等跳过）+ 同步快照 + 让代理立即重载
bash scripts/03_manual_test.sh --proxy-cmd start --snapshot-cmd sync

# 只立即重载代理配置
bash scripts/03_manual_test.sh --proxy-cmd reload

# 真发一条并排对比请求（需要 BAILIAN_* 已配置）
bash scripts/03_manual_test.sh --compare --prompt "解释一下 MoE" --self-label "自建(AWQ4)"

# 交互式对比（人工体验辅助）
bash scripts/03_manual_test.sh --compare --interactive
```

## 参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `--dry-run` | 关 | 演练：所有副作用降级为打印「将执行什么」 |
| `--proxy-cmd` | `status` | `status` / `start` / `check` / `reload` |
| `--snapshot-cmd` | `status` | `status` / `sync` / `fetch` / `offline` / `sweep` |
| `--compare` | 关 | 真正调用 `compare_endpoints.py` 发请求；默认只打印指引 |
| `--prompt` | — | 传给对比工具的单条 prompt |
| `--suite` | — | 传给对比工具的题库 jsonl |
| `--self-label` | — | 自建端显示名，如 `自建(AWQ4)`，标明当前是哪一轮 |
| `--interactive` | 关 | 对比工具交互模式 |
| `--no-thinking` | 关 | 关闭思考 |
| `--admin-token` | 环境变量 | 管理接口 token，覆盖 `PROXY_ADMIN_TOKEN` |
| `--proxy-host` / `--proxy-port` | `127.0.0.1` / `8001` | 代理地址 |

## 子步骤

| 子脚本 | 做什么 | 对应组件 |
|---|---|---|
| `03/01_start_proxy.sh` | 代理生命周期；探测 `/health`，`start` 后台启动并写 pid/log，`reload` 调管理接口 | `app/api_proxy.py` |
| `03/02_sync_api_snapshot.sh` | 快照盘点 + 同步；成功后自动触发代理 reload | `23_sync_api_snapshot.sh` |
| `03/03_compare_endpoints.sh` | 打印 harness 配置、端点配置盘点、官方臂提示、对比工具命令；`--compare` 才真调 | `compare_endpoints.py` |

公共库 `scripts/_lib/manual.sh` 提供 `proxy_health` / `proxy_is_up`（只读）、`proxy_admin` / `manual_run`（副作用，dry-run 降级）、`snapshot_list` / `endpoints_status`（只读盘点）、`step_finish`。

### 两条安全约定

1. **绝不误动已在跑的代理**：`01_start_proxy.sh` 先探测 `/health`，有响应就打印"不会重启或停止它"并跳过启动。
2. **人工体验不被脚本代替**：`03` 默认只打印指引，`--compare` 是显式的，交互模式留给人在终端里做。

## harness 配置（脚本会打印，可直接粘贴）

| 配置项 | 值 |
|---|---|
| API 格式 | OpenAI Chat Completions |
| Base URL | `http://127.0.0.1:8001/v1` |
| API Key | `unused`（任意非空字符串，代理注入后端 key） |
| Model | `qwen4-35b-a3b` |
| max_tokens | `1024`（模型先输出 reasoning，预算太小会只有空正文） |
| 完整端点 | `http://127.0.0.1:8001/v1/chat/completions` |
| 在线文档 | `http://127.0.0.1:8001/docs`（含在线调用调试台） |

官方臂需要在 `secrets/endpoints.env` 补 `BAILIAN_BASE_URL` / `BAILIAN_API_KEY` / `BAILIAN_MODEL`（也可用同名环境变量），再在 harness 里另建一个端点。

## 参数传递的实现细节

`--compare` 的参数经**每行一个的参数文件**传递（`FRAGMENT_DIR/compare.args`），子步骤用 `mapfile -t` 读成数组再展开。这样中文、空格、括号都不会被二次拆分，也不需要 `eval`。已用 `--prompt "解释一下 MoE 与稠密模型的区别"` + `--self-label "自建(AWQ4)"` 实测。

## 输出

| 文件 | 内容 |
|---|---|
| `results/03-manual-latest.json` | 汇总：`layer`、`dry_run`、`proxy_cmd`、`snapshot_cmd`、`overall`、`steps[]` |

真跑 `--proxy-cmd start` 后另有 `results/proxy.pid` 与 `results/proxy.log`（本次验证未产生）。

## 验证结果

| 场景 | 结果 |
|---|---|
| 3 个子步骤 + 顶层 + 公共库 `bash -n` / `--help` | 通过 |
| 默认只读真跑 | 退出 0，如实报出「代理未运行 / active 0 offline 1 / 官方臂未配置」，`overall=warn` |
| `--dry-run --proxy-cmd start --snapshot-cmd sync --compare` | 退出 0，三类副作用全部降级为打印 |
| 中文与空格参数 | 参数文件按行完整保留，未被拆分 |
| `--proxy-cmd reload`（代理未运行） | 警告「无法 reload」，不算失败 |
| `--compare`（缺 BAILIAN） | 警告并跳过调用，不算失败 |
| 非法 `--proxy-cmd` / `--snapshot-cmd` | 退出 2 |
| 副作用核对 | `secrets/endpoints.env` 与快照时间戳未变、代理仍未运行、无临时目录残留 |

`overall=warn` 来自「代理未运行」和「官方臂未配置」这类如实提醒，不是失败。

## 与前后层的关系

```
01_create_instance.sh  建/接入实例（默认 EIP）
   ↓ PLAN_PUBLIC_IP / PLAN_INSTANCE_ID
02_setup_remote.sh     装环境、备权重、起服务
   ↓ 实例上 vLLM 跑起来
03_manual_test.sh      ← 本层：起代理、同步快照、给 harness 入口，人工体验
   ↓
04_benchmark.sh        自动化测评与三臂报告（待实现）
```

等 01/02 真跑完，03 层的完整流程是：

```bash
bash scripts/03_manual_test.sh --proxy-cmd start --snapshot-cmd sync
# 然后在 harness 里用上面那份配置做人工体验
bash scripts/03_manual_test.sh --compare --interactive
```

## 下一步

```bash
bash scripts/04_benchmark.sh
```

04 层待实现；此前人工体验可先用 `app/api_proxy.py` 的 `/docs` 在线调用调试台。
