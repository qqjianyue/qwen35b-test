# Qwen4 API 中间代理（穿透模式）

一个零依赖的 Python 标准库服务，固定在本地地址对外提供 OpenAI 兼容 API。阿里云 GPU 实例的外网 IP 变化时，只要更新 `app/config/active-api-{ip}.json`，代理会自动切换后端；调用方（deepseek harness、OpenAI SDK、curl）的 `base_url` 永远不用改。

在线 API 说明：启动后访问 <http://127.0.0.1:8001/docs>。页面顶部有“管理接口在线调用”一键按钮（`/health`、`/admin/reload`、`/admin/status`、`/admin/configs`、`/admin/backend-health`），下方是通用“在线调用（Try it out）”调试台，可选接口、填 JSON body、带管理 token 发请求，流式接口实时显示 SSE 分片。机器可读描述见 <http://127.0.0.1:8001/openapi.json>，其中已声明 `AdminToken` / `BearerAuth` 安全方案和请求/响应 schema，标准 Swagger UI 也能直接 Try it out。

## 启动

```bash
# 最简：只监听本机，端口 8001（避开 vLLM 的 8000）
python app/api_proxy.py

# 常见：局域网可访问 + 管理接口加 token
PROXY_ADMIN_TOKEN='your-random-token' python app/api_proxy.py \
  --host 0.0.0.0 --port 8001

# 自定义配置目录 / 扫描间隔（秒）
python app/api_proxy.py --config-dir ./app/config --interval 300
```

可用环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `API_CONFIG_DIR` | `<app>/config` | 快照目录 |
| `PROXY_HOST` | `127.0.0.1` | 监听地址 |
| `PROXY_PORT` | `8001` | 监听端口 |
| `PROXY_CONFIG_INTERVAL` | `300` | 配置扫描间隔（5 分钟） |
| `PROXY_ADMIN_TOKEN` | 空 | 设置后 `/admin/*` 需要鉴权 |
| `PROXY_BACKEND_KEY_ENV` | `VLLM_API_KEY` | 快照没写 `api_key_env` 时用的后端 key 变量名 |
| `PROXY_CONNECT_TIMEOUT` | `10` | 连接后端超时（秒） |
| `PROXY_READ_TIMEOUT` | `600` | 读取后端响应超时（秒） |
| `PROXY_ERROR_LOG_BYTES` | `4096` | 后端 4xx/5xx 响应体写入日志的最大字节数 |
| `PROXY_LOG_REQUEST_BODY` | `0` | 设为 `1` 时，错误日志同时打印请求体（可能包含 prompt，注意隐私） |

## 配置发现

只读取 `app/config/active-api-{ip}.json`（由 `scripts/local/aliyun/23_sync_api_snapshot.sh` 生成）。多个 active 文件时的优先级：

1. `reachable=true`
2. `instance.status=Running`
3. `fetched_at` 最新的

`offline-api-*.json` 不会被选中，只在 `/admin/configs` 里展示。

后端鉴权：快照里 `endpoint.auth.mode=bearer` 时，代理从环境变量 `endpoint.auth.api_key_env` 读取 key 并自动加 `Authorization: Bearer ...`；调用方不用持有后端 key。

兼容处理：如果客户端总是发 `tools: []`，代理会在转发前删掉空的 `tools` 和配套的 `tool_choice`，避免 vLLM 报 `tools must not be an empty array`。非空的 `tools` 原样透传，function calling 不受影响。

## 接口

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/health` | 代理健康状态，无后端时 503 |
| GET | `/docs` | 本 API 说明页面 |
| GET | `/openapi.json` | OpenAPI 3.0 描述 |
| POST / GET | `/admin/reload` | 立即重新扫描配置 |
| GET | `/admin/status` | 当前目标、重载时间、统计 |
| GET | `/admin/configs` | active / offline 快照清单 |
| GET | `/admin/backend-health` | 探测后端 `/health` |
| GET | `/v1/models` | 透传模型列表 |
| POST | `/v1/chat/completions` | 透传对话补全，支持 `stream:true`（SSE 逐块转发） |
| POST | `/v1/completions` | 透传文本补全 |
| ANY | `/v1/<path>` | 其它 OpenAI 兼容路径通用透传 |

管理接口在设置 `PROXY_ADMIN_TOKEN` 后，需要 Header `Authorization: Bearer <token>` 或 `X-Admin-Token: <token>`。

## 调用示例

```bash
# 非流式
curl http://127.0.0.1:8001/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen4-35b-a3b","messages":[{"role":"user","content":"你好"}]}'

# 流式
curl -N http://127.0.0.1:8001/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen4-35b-a3b","stream":true,"messages":[{"role":"user","content":"写一首短诗"}]}'

# 手动重载
curl -X POST http://127.0.0.1:8001/admin/reload

# 接进 harness / SDK
export OPENAI_BASE_URL=http://127.0.0.1:8001/v1
export OPENAI_API_KEY=unused
```

## 错误格式

```json
{"error":{"message":"...","type":"proxy_error","code":"no_active_target"}}
```

常见 `code`：`no_active_target`、`config_invalid`、`auth_key_missing`、`backend_unreachable`、`admin_unauthorized`、`body_too_large`。

重载失败时代理保留上一个可用目标，不会把正在服务的请求打断；失败原因写入 `/admin/status` 的 `last_error`。
