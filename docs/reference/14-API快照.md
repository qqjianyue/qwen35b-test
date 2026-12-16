# 14 · 远端 API 快照（active / offline）

给 app 用的「这份 API 现在能不能连、连哪个地址、模型是什么」的落地文件。**命名按 IP 固定**，脚本只负责抓取和改名，app 不需要懂阿里云。

```
app/config/active-api-{ip}.json     实例 Running，服务在跑
app/config/offline-api-{ip}.json    已停机 / 已销毁（改名 + 记时间与原因）
```

## 一、怎么用

```bash
bash scripts/local/aliyun/23_sync_api_snapshot.sh          # sync：查实例状态，自动抓取或改名（默认）
bash scripts/local/aliyun/23_sync_api_snapshot.sh fetch    # 强制抓一次（不查云，只看服务通不通）
bash scripts/local/aliyun/23_sync_api_snapshot.sh offline  # 强制改名 offline（不查云）
bash scripts/local/aliyun/23_sync_api_snapshot.sh sweep    # 只清扫失效的 active 快照
bash scripts/local/aliyun/23_sync_api_snapshot.sh status   # 看本地快照 + 云端实例状态（只读）
```

可选环境变量：`API_CONFIG_DIR`（默认 `<repo>/app/config`）、`API_PORT`（默认 8000）、`ALIYUN_REGION`、`ALIYUN_SSH_KEY_PATH`。

## 二、它怎么判断状态

1. `aliyun ecs DescribeInstances` 查 `GPU_INSTANCE_ID`（来自 `secrets/gpu.env`）
2. `Running` → 抓一次，写 `active-api-{ip}.json`
   - 先走 SSH（能同时拿到 GPU 显存、KV 池 token 数、vLLM 版本）
   - SSH 不通再直连 `http://{ip}:8000`（只能拿 HTTP 层信息）
   - 两者都不通：仍然写 active，但 `reachable: false`，并保留 `fetched_at`
3. `Stopped` / `Stopping` / 实例查不到（= 已销毁）→ 把 `active-api-{ip}.json` 改名为 `offline-api-{ip}.json`，写入 `offline_at` 和 `offline_reason`
4. 收尾清扫：目录里其它 active 快照，按其内记录的实例 ID 逐个查状态，非 Running 的一并转 offline

改名而不是删除，是为了保留「这台机器曾经提供过什么」（模型、上下文长度、KV 池、规格），换机器时能对照。

## 三、文件长什么样

```jsonc
{
  "schema": "qwen4-api-snapshot/v1",
  "state": "active",              // active | offline
  "reachable": true,
  "endpoint": {
    "base_url": "http://47.114.58.176:8000/v1",
    "chat_completions_url": ".../v1/chat/completions",
    "auth": { "mode": "none", "api_key_env": null }   // 开了鉴权时是 bearer + VLLM_API_KEY
  },
  "model": { "id": "qwen4-35b-a3b", "max_model_len": 32768, "root": "/mnt/oss" },
  "server": { "vllm_version": "0.31.0", "health_http": "200", "kv_cache_tokens": 555926 },
  "gpu": { "name": "NVIDIA L20", "memory_total_mib": 46068, "memory_used_mib": 39877 },
  "instance": { "id": "i-bp14...", "type": "ecs.gn8ia.4xlarge", "spot_strategy": "SpotAsPriceGo", ... },
  "first_seen_at": "...", "fetched_at": "...",
  "offline_at": null, "offline_reason": null
}
```

`max_model_len` 直接取自 `/v1/models`，所以快照反映的是**服务实际生效值**，不是脚本默认值 —— 改完 `03_serve.sh` 但没重启时，文件里仍是旧的，正好能看出没重启。

app 侧建议：优先读 `active-api-*.json`；读不到就说明当前没有可用实例，再去看 `offline-api-*.json` 的 `offline_reason`（`stopped` / `destroyed` / `manual`）。

## 四、让它自动跟着状态走

脚本本身是一次性执行，生命周期事件要外部触发，两种都行：

- **定时轮询**（最简单）：每 5 分钟跑一次 `sync`，停机关机后最多 5 分钟文件就变 offline
- **停/开机时手动**：`bash scripts/05_maintain_instance.sh --start --yes` 之后跑 `sync`；关机前跑 `sync`

## 五、踩过的坑

- **别用 `pkill -f "vllm"` 这类宽匹配**（老问题）：本脚本不碰进程，只读接口。
- 直连能通不代表端口对公网开放：当前 8000 只放行了本机出口 IP（`191.40.2.217/32`、`120.230.123.224/32`），所以「直连成功」是相对白名单而言的。
- PowerShell 里 `bash -c "..."` 用双引号会把 `$?` 交给 PowerShell 展开，测试脚本时要用单引号/here-string。
- `offline` 是幂等的：重复执行只会提示「已是 offline」，不会报错；实例复活后再次 `sync` 会自动删除旧的 offline 文件。

## 六、配套中间代理（app）

`app/api_proxy.py` 是给 harness 用的固定入口：默认监听 `http://127.0.0.1:8001/v1`，每 5 分钟扫描上述 `active-api-*.json`，后端 IP 变了会自动切换，harness 的 `base_url` 不用改。

```bash
python app/api_proxy.py                       # 启动；文档在 /docs
curl -X POST http://127.0.0.1:8001/admin/reload   # 手工触发重载
```

支持 `/v1/chat/completions` 流式 SSE 透传、后端 bearer key 自动注入、管理接口 token。完整 API 说明见 `app/README.md` 和代理的 `/docs` 页面；`/docs` 顶部有管理接口一键调用按钮（含 `/admin/reload`），下方有通用在线调用调试台，`/openapi.json` 也补全了管理接口的鉴权与请求/响应 schema，可用标准 Swagger UI 直接 Try it out。

新分层的 `scripts/03_manual_test.sh` 把「起代理 + 同步快照 + harness 入口指引」串成一步：默认只读 `--proxy-cmd status` / `--snapshot-cmd status`，显式 `--proxy-cmd start --snapshot-cmd sync` 才启动并同步、成功后自动触发 `/admin/reload`。详见 `docs/steps/03_manual_test.md`。