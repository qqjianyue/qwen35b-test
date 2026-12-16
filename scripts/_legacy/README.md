# 归档脚本（_legacy）

这里存放**已被新分层入口取代**或**未采用的备选方案**的旧脚本。它们不是死代码不可替代——保留是为了可追溯和临时回退，但**新工作不要从这些脚本开始**。

## 归档清单

| 原路径 | 取代它的新入口 / 说明 |
|---|---|
| `local/aliyun/00_preflight.sh` | `scripts/00_preflight.sh`（新 00 层） |
| `local/aliyun/02_setup_remote.sh` | `scripts/02_setup_remote.sh`（新 02 层） |
| `local/aliyun/03_destroy_instance.sh` | `scripts/06_destroy_instance.sh`（新 06 层） |
| `local/aliyun/06_start_instance.sh` | `scripts/05_maintain_instance.sh`（新 05 层） |
| `local/aliyun/32_teardown_gpu.sh` | `scripts/06_destroy_instance.sh`（新 06 层） |
| `local/aliyun/22_serve_from_oss.sh` | OSS 直读备选方案，未采用；实际用 OSS 中转拉取（`02/05`） |
| `local/aliyun/31_audit_all_regions.sh` | `scripts/05_maintain_instance.sh --audit --all-regions`（已内置） |
| `local/aliyun/instance_info.sh` | `scripts/05/01_status.sh` |
| `server/04_serve_gguf.sh` | GGUF 量化备选方案，未采用 |
| `server/05_api_smoke.py` | `scripts/local/smoke_api.py` |
| `server/05_autostart.sh` | 开机自启备选，未采用 |
| `server/06_bench.py` | `scripts/bench/bench_serving.py`（04 层测评脚本） |
| `server/08_serve_from_oss.sh` | OSS 直读备选方案，未采用 |
| `server/09_mount_oss.sh` | OSS 挂载备选方案，未采用 |
| `server/systemd/qwen4-vllm.service` | 配套旧自启；模型路径已过时，勿直接使用 |

## 注意

- 目录结构保留原相对路径（`local/aliyun/`、`server/`），方便追溯原始位置。
- 对应的测试也已归档到 `tests/_legacy/test_setup_remote.sh`（测旧 `02_setup_remote.sh`）；它不在 `tests/run_all.sh` 的常规验证范围内，旧脚本不再维护，测试不要求通过，仅供追溯。
- 迁移前的完整备份在 `.tools/scripts-backup-20261215-210142/`（被 gitignore）。
- 归档脚本中的路径引用（如 `scripts/server/08_serve_from_oss.sh`）停留在旧位置，作为历史记录不再修正；若要从这里复用代码，先按新分层调整路径。
