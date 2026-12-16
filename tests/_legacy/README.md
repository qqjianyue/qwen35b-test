# 归档测试（tests/_legacy）

这里存放**被测脚本已归档到 `scripts/_legacy/`** 的测试。被测对象不再被新分层入口调用，测试也随之归档。

## 归档清单

| 测试 | 被测脚本 | 说明 |
|---|---|---|
| `test_setup_remote.sh` | `scripts/_legacy/local/aliyun/02_setup_remote.sh` | 原新层入口 `scripts/02_setup_remote.sh` 的前身；mock ssh/scp 检查旧编排逻辑 |

## 为什么不参与常规验证

`tests/run_all.sh` 只扫描顶层 `test_*.sh`（glob 不递归），本目录的测试**不会被常规测试运行器执行**。理由：

- 被测脚本已归档，不再维护，也不要求测试继续通过
- 避免每次跑 `tests/run_all.sh` 都为一个历史脚本花几分钟等 mock SSH 超时

## 还保留什么

- `tests/test_syntax.sh` 仍会递归扫描 `tests/` 下所有 `.sh` / `.py` 做 `bash -n` / `ast.parse` / UTF-8 静态检查——这是零副作用的语法门禁，归档文件也受约束
- 本目录测试复用顶层 `tests/_testlib.sh` 和 `tests/_stub_server.py`，没有复制公共测试设施

## 需要追溯时手动运行

```bash
bash tests/_legacy/test_setup_remote.sh
```

手动运行不保证通过；若失败，以新 02 层（`scripts/02_setup_remote.sh`）的行为为准。
