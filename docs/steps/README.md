# 分步骤脚本文档

> 总索引见 [`../README.md`](../README.md)（现行操作 / 查阅参考 / 历史档案三层说明）。

这个目录按**顶层入口**一页一份记录新的脚本分层。顶层只保留 7 个入口，内部实现放在 `scripts/<层号>/` 子目录。

| 层 | 入口 | 文档 | 状态 |
|---|---|---|---|
| 00 | `scripts/00_preflight.sh` | [00_preflight.md](00_preflight.md) | ✅ 已实现 |
| 01 | `scripts/01_create_instance.sh` | [01_create_instance.md](01_create_instance.md) | ✅ 已实现 |
| 02 | `scripts/02_setup_remote.sh` | [02_setup_remote.md](02_setup_remote.md) | ✅ 已实现并真跑通过（装环境 / 权重 / 服务 / smoke 4/4） |
| 03 | `scripts/03_manual_test.sh` | [03_manual_test.md](03_manual_test.md) | ✅ 已实现（准备工作+入口指引，人工体验仍手工） |
| 04 | `scripts/04_benchmark.sh`（尚未创建） | [04_benchmark.md](04_benchmark.md) | ⬜ 待实现，仅保留入口与文档占位 |
| 05 | `scripts/05_maintain_instance.sh` | [05_maintain_instance.md](05_maintain_instance.md) | ✅ 已实现（默认只读体检，变更需 `--yes`） |
| 06 | `scripts/06_destroy_instance.sh` | [06_destroy_instance.md](06_destroy_instance.md) | ✅ 已实现并真跑（默认留盘留 EIP、不打快照；`--snapshot` 才打） |

## 约定

- 顶层脚本只做**参数解析、调度、汇总**，业务逻辑在子脚本里。
- 子脚本命名带层级前缀，例如 `scripts/00/02_select_sku.sh`。
- 所有入口支持 `--help`；只读层绝不创建云资源。
- 旧脚本已迁移到 `scripts/_legacy/`，旧测试在 `tests/_legacy/`（顶层 `tests/run_all.sh` 自动跳过）。
- 旧编号文档已归入 `docs/reference/` 与 `docs/_archive/`；本目录才是现行操作文档。
- 状态与报告统一写 `results/`（已 gitignore），凭据仍只在 `secrets/`。
