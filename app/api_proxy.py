#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Qwen4 API 中间代理（穿透模式）。

用途：
    阿里云 GPU 实例的外网 IP 会变。本代理固定运行在本地 / 跳板机上，
    每 5 分钟扫描 app/config/active-api-{ip}.json，自动把 /v1/* 请求转发到
    当前最新的 active 端点。实例切换时只需更新快照文件，harness 的
    base_url 始终指向本代理，不需要改。

零依赖：Python 3.10+ 标准库即可运行。

启动：
    python app/api_proxy.py --host 127.0.0.1 --port 8001
    python app/api_proxy.py --host 0.0.0.0 --port 8001 --admin-token "$PROXY_ADMIN_TOKEN"

管理接口：
    GET  /health                 代理健康状态
    GET  /docs                   人类可读 API 说明
    GET  /openapi.json           OpenAPI 3.0 描述
    GET  /admin/status           当前目标、重载时间、统计
    GET  /admin/configs          扫描到的 active/offline 快照
    GET  /admin/backend-health   探测后端 /health
    POST /admin/reload           立即重新扫描配置（GET 也可）

模型接口（原样透传）：
    GET  /v1/models
    POST /v1/chat/completions    支持 stream=true（SSE）
    POST /v1/completions
    ANY  /v1/<backend path>      其它 OpenAI 兼容路径通用透传
"""

from __future__ import annotations

import argparse
import datetime as dt
import glob
import html
import http.client
import json
import os
import re
import signal
import ssl
import sys
import threading
import time
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urlsplit

VERSION = "1.0.0"
SCHEMA_NAME = "qwen4-api-snapshot/v1"
DEFAULT_CONFIG_INTERVAL = 300  # 5 分钟
MAX_REQUEST_BYTES = 128 * 1024 * 1024
READ_CHUNK = 64 * 1024
CONNECT_TIMEOUT = 10.0
READ_TIMEOUT = 600.0

HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailer", "transfer-encoding", "upgrade", "host",
    "content-length", "authorization",
}


def now_iso() -> str:
    return dt.datetime.now().astimezone().isoformat(timespec="seconds")


def log(msg: str) -> None:
    print("[%s] %s" % (now_iso(), msg), file=sys.stderr, flush=True)


def clip_text(raw: bytes, limit: int = 2048) -> str:
    text = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else str(raw)
    if len(text) > limit:
        return text[:limit] + "...<truncated %d chars>" % (len(text) - limit)
    return text


class ProxyError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message


@dataclass
class Target:
    config_path: str
    ip: str
    base_url: str
    origin: str
    prefix: str
    models_url: Optional[str]
    chat_url: Optional[str]
    health_url: Optional[str]
    auth_mode: str
    api_key_env: Optional[str]
    model_id: str
    reachable: bool
    instance_status: str
    fetched_at: str
    fetched_sort: float

    def describe(self) -> Dict[str, Any]:
        return {
            "ip": self.ip,
            "base_url": self.base_url,
            "model": self.model_id,
            "auth_mode": self.auth_mode,
            "api_key_env": self.api_key_env,
            "reachable": self.reachable,
            "instance_status": self.instance_status,
            "fetched_at": self.fetched_at,
            "config_file": os.path.basename(self.config_path),
        }


@dataclass
class Stats:
    requests: int = 0
    proxied: int = 0
    errors: int = 0
    bytes_in: int = 0
    bytes_out: int = 0
    last_request_at: Optional[str] = None


@dataclass
class AppState:
    config_dir: str
    interval: int
    admin_token: str
    default_key_env: str
    insecure_tls: bool
    target: Optional[Target] = None
    last_reload_at: Optional[str] = None
    last_reload_ok: bool = False
    last_error: Optional[str] = None
    stats: Stats = field(default_factory=Stats)
    lock: threading.RLock = field(default_factory=threading.RLock)

    # ------------------------------------------------------------------ 配置
    @staticmethod
    def _sort_key(value: str) -> float:
        if not value:
            return 0.0
        try:
            return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
        except Exception:
            return 0.0

    def _read_json(self, path: str) -> Dict[str, Any]:
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                data = json.load(fh)
            return data if isinstance(data, dict) else {}
        except Exception as exc:
            raise ProxyError(500, "config_invalid", "无法解析 %s: %s" % (path, exc))

    def scan_configs(self) -> List[Dict[str, Any]]:
        rows: List[Dict[str, Any]] = []
        for path in sorted(glob.glob(os.path.join(self.config_dir, "*-api-*.json"))):
            name = os.path.basename(path)
            match = re.match(r"^(active|offline)-api-(.+)\.json$", name)
            if not match:
                continue
            try:
                data = self._read_json(path)
            except ProxyError:
                continue
            endpoint = data.get("endpoint") or {}
            model = data.get("model") or {}
            instance = data.get("instance") or {}
            rows.append({
                "file": name,
                "state": data.get("state") or match.group(1),
                "ip": match.group(2),
                "reachable": bool(data.get("reachable")),
                "base_url": endpoint.get("base_url") or "",
                "model": model.get("id") or "",
                "max_model_len": model.get("max_model_len"),
                "instance_id": instance.get("id") or "",
                "instance_status": instance.get("status") or "",
                "fetched_at": data.get("fetched_at") or "",
                "offline_at": data.get("offline_at") or "",
                "offline_reason": data.get("offline_reason") or "",
            })
        return rows

    def _build_target(self, path: str, data: Dict[str, Any]) -> Optional[Target]:
        if str(data.get("state") or "active").lower() != "active":
            return None
        name = os.path.basename(path)
        match = re.match(r"^active-api-(.+)\.json$", name)
        ip = match.group(1) if match else ""
        endpoint = data.get("endpoint") or {}
        model = data.get("model") or {}
        instance = data.get("instance") or {}

        ip = str(endpoint.get("host") or ip or instance.get("public_ip") or "").strip()
        base_url = str(endpoint.get("base_url") or "").strip()
        if not base_url and ip:
            base_url = "http://%s:%s/v1" % (ip, endpoint.get("port") or 8000)
        if not base_url:
            return None

        parts = urlsplit(base_url)
        if parts.scheme not in ("http", "https") or not parts.netloc:
            return None
        prefix = parts.path.rstrip("/")
        if not prefix.endswith("/v1"):
            prefix = prefix + "/v1"
        origin = "%s://%s" % (parts.scheme, parts.netloc)

        auth = endpoint.get("auth") or {}
        mode = str(auth.get("mode") or "none").lower()
        if mode not in ("none", "bearer"):
            mode = "none"
        key_env = auth.get("api_key_env") or None

        fetched_at = str(data.get("fetched_at") or "")
        return Target(
            config_path=path,
            ip=ip,
            base_url=origin + prefix,
            origin=origin,
            prefix=prefix,
            models_url=endpoint.get("models_url") or None,
            chat_url=endpoint.get("chat_completions_url") or None,
            health_url=endpoint.get("health_url") or None,
            auth_mode=mode,
            api_key_env=key_env,
            model_id=str(model.get("id") or ""),
            reachable=bool(data.get("reachable")),
            instance_status=str(instance.get("status") or ""),
            fetched_at=fetched_at,
            fetched_sort=self._sort_key(fetched_at),
        )

    def reload(self) -> Tuple[bool, Optional[Target]]:
        """重新扫描配置。成功返回 (True, 新目标)；无可用配置返回 (False, None)。"""
        candidates: List[Target] = []
        errors: List[str] = []
        for path in sorted(glob.glob(os.path.join(self.config_dir, "active-api-*.json"))):
            try:
                data = self._read_json(path)
                target = self._build_target(path, data)
                if target:
                    candidates.append(target)
            except ProxyError as exc:
                errors.append(exc.message)

        def rank(t: Target) -> Tuple[int, float]:
            if t.reachable:
                score = 2
            elif t.instance_status.lower() == "running":
                score = 1
            else:
                score = 0
            return (score, t.fetched_sort)

        candidates.sort(key=rank, reverse=True)
        new_target = candidates[0] if candidates else None

        with self.lock:
            old = self.target
            self.last_reload_at = now_iso()
            if new_target:
                self.target = new_target
                self.last_reload_ok = True
                self.last_error = None if not errors else "; ".join(errors)
            else:
                self.last_reload_ok = False
                self.last_error = "; ".join(errors) if errors else "没有找到可用的 active-api-*.json"
            stats = self.stats

        if new_target and (old is None or old.base_url != new_target.base_url):
            log("目标切换: %s -> %s (%s)" % (
                old.base_url if old else "(none)",
                new_target.base_url,
                os.path.basename(new_target.config_path),
            ))
        elif new_target:
            log("配置已重载，目标不变: %s" % new_target.base_url)
        else:
            log("配置重载失败: %s" % self.last_error)

        self.stats = stats
        return new_target is not None, new_target

    def get_target(self) -> Target:
        with self.lock:
            if self.target is None:
                raise ProxyError(503, "no_active_target", "当前没有可用的 active API 目标，请检查 app/config/active-api-*.json")
            return self.target

    def snapshot(self) -> Dict[str, Any]:
        with self.lock:
            target = self.target.describe() if self.target else None
            return {
                "service": "qwen4-api-proxy",
                "version": VERSION,
                "now": now_iso(),
                "config_dir": os.path.abspath(self.config_dir),
                "poll_interval_seconds": self.interval,
                "last_reload_at": self.last_reload_at,
                "last_reload_ok": self.last_reload_ok,
                "last_error": self.last_error,
                "admin_auth_enabled": bool(self.admin_token),
                "target": target,
                "stats": {
                    "requests": self.stats.requests,
                    "proxied": self.stats.proxied,
                    "errors": self.stats.errors,
                    "bytes_in": self.stats.bytes_in,
                    "bytes_out": self.stats.bytes_out,
                    "last_request_at": self.stats.last_request_at,
                },
            }


def openapi_document() -> Dict[str, Any]:
    def resp(desc: str, schema: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        if schema is None:
            return {"description": desc}
        return {"description": desc, "content": {"application/json": {"schema": schema}}}

    def op(summary: str, responses: Dict[str, Any],
           params: Optional[List[Dict[str, Any]]] = None,
           tags: Optional[List[str]] = None,
           security: Optional[List[Dict[str, List[Any]]]] = None,
           request_body: Optional[Dict[str, Any]] = None,
           description: str = "") -> Dict[str, Any]:
        item: Dict[str, Any] = {"summary": summary, "responses": responses}
        if description:
            item["description"] = description
        if tags:
            item["tags"] = tags
        if security is not None:
            item["security"] = security
        if params:
            item["parameters"] = params
        if request_body is not None:
            item["requestBody"] = request_body
        return item

    err = resp("错误", {"$ref": "#/components/schemas/Error"})
    html_ok = {"description": "HTML 页面（带在线调用调试台）"}
    stream_ok = {"description": "后端原始响应（JSON 或 text/event-stream）"}
    raw_ok = {"description": "后端原始响应"}
    admin_security: List[Dict[str, List[Any]]] = [{"AdminToken": []}, {"BearerAuth": []}]
    path_param = [{"name": "path", "in": "path", "required": True, "schema": {"type": "string"}}]

    reload_body = {
        "required": False,
        "description": "可选；服务端会读取并丢弃 body，避免 keep-alive 残留。",
        "content": {
            "application/json": {
                "schema": {
                    "type": "object",
                    "properties": {"reason": {"type": "string", "description": "仅作记录，例如 manual"}},
                },
                "example": {"reason": "manual"},
            }
        },
    }

    health_schema = {
        "type": "object",
        "properties": {
            "status": {"type": "string", "example": "ok"},
            "proxy": {"type": "string", "description": "代理版本"},
            "target": {"$ref": "#/components/schemas/Target"},
            "now": {"type": "string", "format": "date-time"},
        },
    }
    reload_schema = {
        "type": "object",
        "properties": {
            "ok": {"type": "boolean", "description": "是否找到可用 active 快照"},
            "reloaded_at": {"type": "string", "format": "date-time", "nullable": True},
            "last_error": {"type": "string", "nullable": True},
            "target": {"$ref": "#/components/schemas/Target", "nullable": True},
        },
    }
    status_schema = {
        "type": "object",
        "properties": {
            "service": {"type": "string", "example": "qwen4-api-proxy"},
            "version": {"type": "string"},
            "now": {"type": "string", "format": "date-time"},
            "config_dir": {"type": "string"},
            "poll_interval_seconds": {"type": "integer", "example": 300},
            "last_reload_at": {"type": "string", "format": "date-time", "nullable": True},
            "last_reload_ok": {"type": "boolean"},
            "last_error": {"type": "string", "nullable": True},
            "admin_auth_enabled": {"type": "boolean"},
            "target": {"$ref": "#/components/schemas/Target", "nullable": True},
            "stats": {"$ref": "#/components/schemas/Stats"},
        },
    }
    configs_schema = {
        "type": "object",
        "properties": {
            "config_dir": {"type": "string"},
            "count": {"type": "integer"},
            "configs": {"type": "array", "items": {"$ref": "#/components/schemas/ConfigItem"}},
        },
    }

    paths: Dict[str, Any] = {
        "/health": {"get": op(
            "代理健康检查",
            {"200": resp("代理正常，返回当前目标", health_schema), "503": err},
            tags=["代理管理"],
            description="无可用 active 快照时返回 503；此接口不需要 admin token。",
        )},
        "/docs": {"get": op("本 API 说明页面（含在线调用）", {"200": html_ok}, tags=["文档"])},
        "/openapi.json": {"get": op("OpenAPI 3.0 描述", {"200": resp("OpenAPI 文档", {"type": "object"})}, tags=["文档"])},
        "/admin/status": {"get": op(
            "当前目标与统计",
            {"200": resp("代理状态", status_schema), "401": err},
            tags=["代理管理"], security=admin_security,
            description="返回当前选中的后端、上次重载时间/错误、请求统计。",
        )},
        "/admin/configs": {"get": op(
            "列出扫描到的快照文件",
            {"200": resp("快照清单", configs_schema), "401": err},
            tags=["代理管理"], security=admin_security,
            description="同时列出 active 与 offline 快照；offline 不会被选中。",
        )},
        "/admin/backend-health": {"get": op(
            "探测后端 /health",
            {"200": resp("后端 /health 的原始 JSON", {"type": "object"}), "401": err, "502": err, "503": err},
            tags=["代理管理"], security=admin_security,
            description="直接把请求打到当前后端的 /health，用来区分代理自身与后端故障。",
        )},
        "/admin/reload": {
            "get": op(
                "立即重载配置（便捷别名）",
                {"200": resp("重载结果", reload_schema), "401": err, "500": err},
                tags=["代理管理"], security=admin_security,
                description="不带 body 的便捷调用，适合浏览器直接点。",
            ),
            "post": op(
                "立即重新扫描 active-api-*.json",
                {"200": resp("重载结果", reload_schema), "401": err, "500": err},
                tags=["代理管理"], security=admin_security, request_body=reload_body,
                description="手动触发配置重载；失败时保留上一个可用目标。",
            ),
        },
        "/v1/models": {"get": op(
            "透传：列出后端模型",
            {"200": resp("后端原始响应", {"type": "object"}), "502": err, "503": err},
            tags=["模型透传"],
        )},
        "/v1/chat/completions": {"post": op(
            "透传：对话补全，支持 stream=true (SSE)",
            {"200": stream_ok, "502": err, "503": err},
            tags=["模型透传"],
        )},
        "/v1/completions": {"post": op(
            "透传：文本补全",
            {"200": stream_ok, "502": err, "503": err},
            tags=["模型透传"],
        )},
        "/v1/{path}": {
            "get": op("通用透传：任何 /v1/* 路径", {"200": raw_ok}, path_param, tags=["模型透传"]),
            "post": op("通用透传：任何 /v1/* 路径", {"200": raw_ok}, path_param, tags=["模型透传"]),
        },
    }

    return {
        "openapi": "3.0.3",
        "info": {
            "title": "Qwen4 API 中间代理",
            "version": VERSION,
            "description": (
                "穿透代理：固定 base_url，后端 IP 变化时自动切换 active 快照。"
                "管理接口 /admin/* 在设置 PROXY_ADMIN_TOKEN 后需要 X-Admin-Token 或 Bearer token；"
                "/v1/* 原样透传给后端，后端鉴权由代理注入。"
                "带在线调用调试台的文档见 /docs。"
            ),
        },
        "servers": [{"url": "/", "description": "本代理"}],
        "tags": [
            {"name": "代理管理", "description": "代理自身状态、配置重载、快照查看"},
            {"name": "模型透传", "description": "转发到当前阿里云 GPU 实例上的 vLLM"},
            {"name": "文档", "description": "在线文档与 OpenAPI 描述"},
        ],
        "paths": paths,
        "components": {
            "securitySchemes": {
                "AdminToken": {
                    "type": "apiKey", "in": "header", "name": "X-Admin-Token",
                    "description": "设置 PROXY_ADMIN_TOKEN 后必填",
                },
                "BearerAuth": {
                    "type": "http", "scheme": "bearer",
                    "description": "Authorization: Bearer <PROXY_ADMIN_TOKEN>",
                },
            },
            "schemas": {
                "Error": {
                    "type": "object",
                    "properties": {
                        "error": {
                            "type": "object",
                            "properties": {
                                "message": {"type": "string"},
                                "type": {"type": "string"},
                                "code": {"type": "string"},
                            },
                        }
                    },
                },
                "Target": {
                    "type": "object",
                    "properties": {
                        "ip": {"type": "string"},
                        "base_url": {"type": "string", "example": "http://47.114.58.176:8000/v1"},
                        "model": {"type": "string", "example": "qwen4-35b-a3b"},
                        "auth_mode": {"type": "string", "enum": ["none", "bearer"]},
                        "api_key_env": {"type": "string", "nullable": True},
                        "reachable": {"type": "boolean"},
                        "instance_status": {"type": "string"},
                        "fetched_at": {"type": "string", "format": "date-time"},
                        "config_file": {"type": "string", "example": "active-api-47.114.58.176.json"},
                    },
                },
                "Stats": {
                    "type": "object",
                    "properties": {
                        "requests": {"type": "integer"},
                        "proxied": {"type": "integer"},
                        "errors": {"type": "integer"},
                        "bytes_in": {"type": "integer"},
                        "bytes_out": {"type": "integer"},
                        "last_request_at": {"type": "string", "format": "date-time", "nullable": True},
                    },
                },
                "ConfigItem": {
                    "type": "object",
                    "properties": {
                        "file": {"type": "string"},
                        "state": {"type": "string", "enum": ["active", "offline"]},
                        "ip": {"type": "string"},
                        "reachable": {"type": "boolean"},
                        "base_url": {"type": "string"},
                        "model": {"type": "string"},
                        "max_model_len": {"type": "integer", "nullable": True},
                        "instance_id": {"type": "string"},
                        "instance_status": {"type": "string"},
                        "fetched_at": {"type": "string", "nullable": True},
                        "offline_at": {"type": "string", "nullable": True},
                        "offline_reason": {"type": "string", "nullable": True},
                    },
                },
            },
        },
    }


DOCS_HTML = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Qwen4 API 中间代理 · API 说明</title>
<style>
:root{color-scheme:light dark;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif}
body{max-width:960px;margin:32px auto;padding:0 20px;line-height:1.65}
h1{font-size:24px;margin-bottom:4px}h2{font-size:18px;margin-top:32px;border-bottom:1px solid #8884;padding-bottom:6px}
h3{font-size:15px;margin-top:22px}code,pre{font-family:ui-monospace,SFMono-Regular,Consolas,monospace}
pre{background:#8882;padding:12px 14px;border-radius:8px;overflow-x:auto;font-size:13px}
table{border-collapse:collapse;width:100%;font-size:14px}th,td{border:1px solid #8884;padding:8px 10px;text-align:left;vertical-align:top}
th{background:#8882}small{opacity:.75}.tag{display:inline-block;padding:1px 7px;border:1px solid #8886;border-radius:10px;font-size:12px}
.console{border:1px solid #8885;border-radius:10px;padding:16px;margin-top:14px;background:#8881}
.console .row{display:flex;flex-wrap:wrap;gap:12px;margin-bottom:10px;align-items:end}
.console label{display:flex;flex-direction:column;font-size:12px;gap:4px;flex:1 1 200px}
.console input,.console select,.console textarea,.console button{font:inherit;padding:7px 9px;border:1px solid #8886;border-radius:6px;background:#8882;color:inherit}
.console textarea{width:100%;min-height:130px;resize:vertical;font-family:ui-monospace,SFMono-Regular,Consolas,monospace;font-size:13px}
.console button{cursor:pointer;flex:0 0 auto}
.console button.primary{font-weight:600}
.console #output{min-height:120px;max-height:420px;overflow:auto;white-space:pre-wrap;word-break:break-word}
.console #status{font-size:13px;opacity:.8}
.quickbar{display:flex;flex-wrap:wrap;gap:8px;margin:12px 0 18px}
.quickbar button{font:inherit;padding:8px 12px;border:1px solid #8886;border-radius:8px;background:#8882;color:inherit;cursor:pointer}
.quickbar button:hover{border-color:#8888}
.warn{color:#c60}
</style>
</head>
<body>
<h1>Qwen4 API 中间代理</h1>
<p><small>版本 __VERSION__ · 零依赖 Python 标准库实现 · <a href="/openapi.json">OpenAPI JSON</a></small></p>
<p>这个服务固定在本地地址（默认 <code>http://127.0.0.1:8001</code>），把 <code>/v1/*</code> 请求原样转发到当前阿里云 GPU 实例上的 vLLM。
每 <code>__INTERVAL__</code> 秒自动扫描 <code>app/config/active-api-*.json</code>；外网 IP 变了、快照文件更新后，代理会自动切换后端，harness 的 base_url 不需要改。</p>

<h2>管理接口在线调用</h2>
<p><small>一键调用代理自身的管理 API。先在下方的在线调用面板里填好 Admin token（如果启用了），再点下面的按钮即可立即发起请求。</small></p>
<div class="quickbar">
  <button data-preset="health">GET /health</button>
  <button data-preset="admin_reload">POST /admin/reload</button>
  <button data-preset="admin_status">GET /admin/status</button>
  <button data-preset="admin_configs">GET /admin/configs</button>
  <button data-preset="admin_backend">GET /admin/backend-health</button>
</div>

<h2>接口一览</h2>
<table>
<tr><th>方法</th><th>路径</th><th>说明</th><th>鉴权</th></tr>
<tr><td>GET</td><td><code>/health</code></td><td>代理健康状态；无可用后端时返回 503</td><td>无</td></tr>
<tr><td>GET</td><td><code>/docs</code></td><td>本说明页面</td><td>无</td></tr>
<tr><td>GET</td><td><code>/openapi.json</code></td><td>OpenAPI 3.0 机器可读描述</td><td>无</td></tr>
<tr><td>POST / GET</td><td><code>/admin/reload</code></td><td><strong>手动触发配置重载</strong>，返回当前目标</td><td>__AUTH__</td></tr>
<tr><td>GET</td><td><code>/admin/status</code></td><td>当前目标、上次重载时间、请求统计</td><td>__AUTH__</td></tr>
<tr><td>GET</td><td><code>/admin/configs</code></td><td>扫描到的 active / offline 快照清单</td><td>__AUTH__</td></tr>
<tr><td>GET</td><td><code>/admin/backend-health</code></td><td>探测后端 <code>/health</code></td><td>__AUTH__</td></tr>
<tr><td>GET</td><td><code>/v1/models</code></td><td>透传：后端模型列表（带 <code>max_model_len</code>）</td><td>后端鉴权由代理注入</td></tr>
<tr><td>POST</td><td><code>/v1/chat/completions</code></td><td>透传：对话补全；<code>stream:true</code> 时 SSE 逐块转发</td><td>后端鉴权由代理注入</td></tr>
<tr><td>POST</td><td><code>/v1/completions</code></td><td>透传：文本补全</td><td>后端鉴权由代理注入</td></tr>
<tr><td>ANY</td><td><code>/v1/&lt;path&gt;</code></td><td>其它 OpenAI 兼容路径通用透传（含 query string）</td><td>后端鉴权由代理注入</td></tr>
</table>

<h2>在线调用（Try it out）</h2>
<p><small>直接在页面里选接口并发请求。Admin token 只保存在当前页面内存中，不会写入服务器日志；流式接口会实时追加 SSE 分片。</small></p>
<div class="console">
  <div class="row">
    <label>预设接口
      <select id="preset">
        <option value="health">GET /health</option>
        <option value="admin_reload">POST /admin/reload</option>
        <option value="admin_status">GET /admin/status</option>
        <option value="admin_configs">GET /admin/configs</option>
        <option value="admin_backend">GET /admin/backend-health</option>
        <option value="models">GET /v1/models</option>
        <option value="chat">POST /v1/chat/completions（非流式）</option>
        <option value="chat_stream">POST /v1/chat/completions（流式）</option>
        <option value="completions">POST /v1/completions</option>
        <option value="custom">自定义路径</option>
      </select>
    </label>
    <label>方法
      <select id="method"><option>GET</option><option>POST</option><option>PUT</option><option>PATCH</option><option>DELETE</option></select>
    </label>
    <label>路径
      <input id="path" value="/health" spellcheck="false">
    </label>
    <label>模型名
      <input id="model" value="qwen4-35b-a3b" spellcheck="false">
    </label>
  </div>
  <div class="row">
    <label>Admin token（仅 /admin/* 需要）
      <input id="token" type="password" placeholder="PROXY_ADMIN_TOKEN" autocomplete="off">
    </label>
    <label>额外请求头 JSON（可选）
      <input id="extraHeaders" value="{}" spellcheck="false">
    </label>
  </div>
  <label>Request body（JSON，GET 会忽略）
    <textarea id="body" spellcheck="false"></textarea>
  </label>
  <div class="row">
    <button class="primary" id="send">发送请求</button>
    <button id="pretty">格式化 body</button>
    <button id="clear">清空响应</button>
    <span id="status">就绪</span>
  </div>
  <pre id="output">响应会显示在这里。</pre>
</div>

<h2>配置发现规则</h2>
<ul>
<li>只读取 <code>app/config/active-api-{ip}.json</code>；<code>offline-api-*.json</code> 仅用于展示，不会被选中。</li>
<li>多个 active 快照时：优先 <code>reachable=true</code>，其次 <code>instance.status=Running</code>，再按 <code>fetched_at</code> 取最新。</li>
<li>使用快照里的 <code>endpoint.base_url</code> 作为后端前缀（通常是 <code>http://IP:8000/v1</code>）。</li>
<li>如果 <code>endpoint.auth.mode=bearer</code>，代理会读取环境变量 <code>endpoint.auth.api_key_env</code> 指定的 key，并自动加 <code>Authorization: Bearer ...</code>；客户端不需要知道后端 key。</li>
<li>兼容处理：客户端传空数组 <code>tools: []</code> 时，代理会自动移除 <code>tools</code> 和 <code>tool_choice</code> 再转发，避免后端 400；非空 <code>tools</code> 原样保留。</li>
<li>重载失败时保留上一个可用目标，并在 <code>/admin/status</code> 的 <code>last_error</code> 里说明原因。</li>
<li>后端返回 4xx/5xx 时，代理会把响应体（最多 <code>PROXY_ERROR_LOG_BYTES</code> 字节，默认 4096）和连接异常写到 stderr 日志；默认不打印请求体，设置 <code>PROXY_LOG_REQUEST_BODY=1</code> 才会打印（可能包含 prompt）。</li>
</ul>

<h2>调用示例</h2>
<h3>1. 对话（非流式）</h3>
<pre>curl http://127.0.0.1:8001/v1/chat/completions \\
  -H "Content-Type: application/json" \\
  -d '{"model":"qwen4-35b-a3b","messages":[{"role":"user","content":"你好"}]}'</pre>

<h3>2. 对话（流式 SSE）</h3>
<pre>curl -N http://127.0.0.1:8001/v1/chat/completions \\
  -H "Content-Type: application/json" \\
  -d '{"model":"qwen4-35b-a3b","stream":true,"messages":[{"role":"user","content":"写一首短诗"}]}'</pre>

<h3>3. 手动重载配置</h3>
<pre>curl -X POST http://127.0.0.1:8001/admin/reload
__AUTH_CURL__</pre>

<h3>4. 接进 harness / OpenAI SDK</h3>
<pre>export OPENAI_BASE_URL=http://127.0.0.1:8001/v1
export OPENAI_API_KEY=unused        # 后端 key 由代理注入
# deepseek harness 同理：base_url 改成上面这个固定地址即可</pre>

<h2>错误响应格式</h2>
<pre>{"error":{"message":"...","type":"proxy_error","code":"no_active_target"}}</pre>
<p><small>常见 code：<code>no_active_target</code>（无快照）、<code>config_invalid</code>（JSON 坏）、
<code>auth_key_missing</code>（后端 key 环境变量没设）、<code>backend_unreachable</code>（连不上后端）、
<code>admin_unauthorized</code>（管理接口 token 不对）、<code>body_too_large</code>（请求体超限）。后端自身的业务错误会原样透传。</small></p>

<script>
(function () {
  function byId(id) { return document.getElementById(id); }

  function chatBody(stream) {
    return function (model) {
      return JSON.stringify({
        model: model || "qwen4-35b-a3b",
        stream: !!stream,
        messages: [{ role: "user", content: stream ? "写一首短诗" : "你好" }]
      }, null, 2);
    };
  }

  var presets = {
    health: { method: "GET", path: "/health", body: "" },
    admin_reload: { method: "POST", path: "/admin/reload", body: "" },
    admin_status: { method: "GET", path: "/admin/status", body: "" },
    admin_configs: { method: "GET", path: "/admin/configs", body: "" },
    admin_backend: { method: "GET", path: "/admin/backend-health", body: "" },
    models: { method: "GET", path: "/v1/models", body: "" },
    chat: { method: "POST", path: "/v1/chat/completions", body: chatBody(false) },
    chat_stream: { method: "POST", path: "/v1/chat/completions", body: chatBody(true) },
    completions: {
      method: "POST", path: "/v1/completions",
      body: function (model) {
        return JSON.stringify({ model: model || "qwen4-35b-a3b", prompt: "你好", max_tokens: 64 }, null, 2);
      }
    },
    custom: { method: "GET", path: "/v1/models", body: "" }
  };

  function applyPreset(name) {
    var p = presets[name] || presets.health;
    byId("method").value = p.method;
    byId("path").value = p.path;
    byId("body").value = typeof p.body === "function" ? p.body(byId("model").value) : (p.body || "");
    byId("status").textContent = "已载入预设：" + name;
  }

  function headerBlock(resp) {
    var s = "HTTP " + resp.status + " " + resp.statusText + "\\n";
    resp.headers.forEach(function (value, key) { s += key + ": " + value + "\\n"; });
    return s + "\\n";
  }

  async function send() {
    var method = byId("method").value;
    var path = byId("path").value.trim() || "/";
    var body = (method === "GET" || method === "HEAD") ? "" : byId("body").value;
    var headers = {};

    if (body) headers["Content-Type"] = "application/json";
    if (path.indexOf("/admin/") === 0 && byId("token").value) {
      headers["X-Admin-Token"] = byId("token").value;
    }
    try {
      var extra = JSON.parse(byId("extraHeaders").value || "{}");
      Object.keys(extra).forEach(function (k) { headers[k] = extra[k]; });
    } catch (e) {
      byId("status").textContent = "额外请求头不是合法 JSON";
      byId("output").textContent = "请检查「额外请求头 JSON」：\\n" + e;
      return;
    }

    var started = performance.now();
    byId("output").textContent = "";
    byId("status").textContent = "请求中...";
    try {
      var resp = await fetch(path, {
        method: method,
        headers: headers,
        body: body || undefined
      });
      var ct = resp.headers.get("Content-Type") || "";
      var prefix = headerBlock(resp);
      byId("status").textContent = "HTTP " + resp.status + " · " + (performance.now() - started).toFixed(0) + "ms";

      if (ct.indexOf("text/event-stream") >= 0) {
        var out = prefix + "[SSE 流开始]\\n";
        byId("output").textContent = out;
        var reader = resp.body.getReader();
        var decoder = new TextDecoder();
        while (true) {
          var part = await reader.read();
          if (part.done) break;
          out += decoder.decode(part.value, { stream: true });
          byId("output").textContent = out;
        }
        byId("output").textContent = out + "\\n[SSE 流结束]";
        byId("status").textContent = "HTTP " + resp.status + " · SSE 完成 · " + (performance.now() - started).toFixed(0) + "ms";
      } else {
        var text = await resp.text();
        try { text = JSON.stringify(JSON.parse(text), null, 2); } catch (e) {}
        byId("output").textContent = prefix + text;
      }
    } catch (err) {
      byId("status").textContent = "请求失败";
      byId("output").textContent = "请求失败：" + err;
    }
  }

  byId("preset").addEventListener("change", function (e) { applyPreset(e.target.value); });
  document.querySelectorAll(".quickbar button").forEach(function (btn) {
    btn.addEventListener("click", function () {
      var name = btn.getAttribute("data-preset");
      byId("preset").value = name;
      applyPreset(name);
      byId("output").scrollIntoView({ behavior: "smooth", block: "nearest" });
      send();
    });
  });
  byId("send").addEventListener("click", send);
  byId("pretty").addEventListener("click", function () {
    try {
      byId("body").value = JSON.stringify(JSON.parse(byId("body").value), null, 2);
      byId("status").textContent = "body 已格式化";
    } catch (e) {
      byId("status").textContent = "body 不是合法 JSON";
    }
  });
  byId("clear").addEventListener("click", function () {
    byId("output").textContent = "响应会显示在这里。";
    byId("status").textContent = "已清空";
  });
  applyPreset("health");
})();
</script>
</body>
</html>
"""


class ProxyHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class ProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "Qwen4Proxy/" + VERSION

    @property
    def state(self) -> AppState:
        return self.server.app_state  # type: ignore[attr-defined]

    # -------------------------------------------------------------- 基础工具
    def log_message(self, fmt: str, *args: Any) -> None:
        log("%s - %s" % (self.client_address[0], fmt % args))

    def _send_json(self, status: int, payload: Any, extra: Optional[Dict[str, str]] = None) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _send_error(self, exc: ProxyError) -> None:
        self._send_json(exc.status, {
            "error": {"message": exc.message, "type": "proxy_error", "code": exc.code}
        })

    def _check_admin(self) -> bool:
        token = self.state.admin_token
        if not token:
            return True
        header = self.headers.get("Authorization", "")
        supplied = header[7:].strip() if header.lower().startswith("bearer ") else ""
        if supplied == token or self.headers.get("X-Admin-Token") == token:
            return True
        self._send_error(ProxyError(401, "admin_unauthorized", "管理接口需要 Bearer token 或 X-Admin-Token"))
        return False

    def _read_body(self) -> bytes:
        transfer = (self.headers.get("Transfer-Encoding") or "").lower()
        if "chunked" in transfer:
            total = 0
            out = bytearray()
            while True:
                line = self.rfile.readline(128).strip()
                if not line:
                    break
                try:
                    size = int(line.split(b";", 1)[0], 16)
                except ValueError:
                    raise ProxyError(400, "bad_chunked_body", "非法的 chunked 请求体")
                if size == 0:
                    while True:
                        trailer = self.rfile.readline(8192)
                        if not trailer or trailer in (b"\r\n", b"\n"):
                            break
                    break
                total += size
                if total > MAX_REQUEST_BYTES:
                    raise ProxyError(413, "body_too_large", "请求体超过 128MB 限制")
                out.extend(self.rfile.read(size))
                self.rfile.read(2)
            return bytes(out)

        raw_len = self.headers.get("Content-Length")
        if raw_len is None:
            return b""
        try:
            length = int(raw_len)
        except ValueError:
            raise ProxyError(400, "bad_content_length", "非法的 Content-Length")
        if length < 0 or length > MAX_REQUEST_BYTES:
            raise ProxyError(413, "body_too_large", "请求体超过 128MB 限制")
        return self.rfile.read(length) if length else b""

    # -------------------------------------------------------------- 路由
    def do_GET(self) -> None:
        self._dispatch("GET")

    def do_POST(self) -> None:
        self._dispatch("POST")

    def do_PUT(self) -> None:
        self._dispatch("PUT")

    def do_DELETE(self) -> None:
        self._dispatch("DELETE")

    def do_PATCH(self) -> None:
        self._dispatch("PATCH")

    def do_HEAD(self) -> None:
        self._dispatch("HEAD")

    def do_OPTIONS(self) -> None:
        self._dispatch("OPTIONS")

    def _dispatch(self, method: str) -> None:
        parsed = urlsplit(self.path)
        path = parsed.path
        try:
            if path in ("/", "/docs"):
                self._serve_docs()
            elif path == "/openapi.json":
                self._send_json(200, openapi_document())
            elif path == "/health":
                target = self.state.get_target()
                self._send_json(200, {
                    "status": "ok",
                    "proxy": VERSION,
                    "target": target.describe(),
                    "now": now_iso(),
                })
            elif path == "/admin/status":
                if self._check_admin():
                    self._send_json(200, self.state.snapshot())
            elif path == "/admin/configs":
                if self._check_admin():
                    self._send_json(200, {
                        "config_dir": os.path.abspath(self.state.config_dir),
                        "count": len(self.state.scan_configs()),
                        "configs": self.state.scan_configs(),
                    })
            elif path == "/admin/reload":
                if self._check_admin():
                    if method == "POST":
                        self._read_body()  # 避免 keep-alive 下残留 body 污染下一个请求
                    ok, target = self.state.reload()
                    self._send_json(200, {
                        "ok": ok,
                        "reloaded_at": self.state.last_reload_at,
                        "last_error": self.state.last_error,
                        "target": target.describe() if target else None,
                    })
            elif path == "/admin/backend-health":
                if self._check_admin():
                    self._proxy_request("GET", "/health", parsed.query, b"", admin_probe=True)
            else:
                body = self._read_body()
                self._proxy_request(method, path, parsed.query, body)
        except ProxyError as exc:
            if exc.code != "backend_unreachable":  # 该错误已在 _proxy_request 里写过详细日志
                log("PROXY ERROR %s %s [%s]: %s" % (self.command, self.path, exc.code, exc.message))
            try:
                self._send_error(exc)
            except Exception:
                pass
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # pragma: no cover - 兜底
            log("未处理异常: %r" % exc)
            try:
                self._send_error(ProxyError(500, "internal_error", "代理内部错误: %s" % exc))
            except Exception:
                pass
        finally:
            with self.state.lock:
                self.state.stats.requests += 1
                self.state.stats.last_request_at = now_iso()

    def _serve_docs(self) -> None:
        page = (DOCS_HTML
                .replace("__VERSION__", html.escape(VERSION))
                .replace("__INTERVAL__", str(self.state.interval)))
        if self.state.admin_token:
            page = page.replace("__AUTH__", "Bearer token 或 X-Admin-Token")
            page = page.replace("__AUTH_CURL__", '-H "X-Admin-Token: $PROXY_ADMIN_TOKEN"')
        else:
            page = page.replace("__AUTH__", "无（未设置 PROXY_ADMIN_TOKEN）")
            page = page.replace("__AUTH_CURL__", "# 未设置 PROXY_ADMIN_TOKEN 时无需鉴权")
        body = page.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    # -------------------------------------------------------------- 转发
    def _target_url(self, target: Target, path: str, query: str, admin_probe: bool) -> str:
        suffix = ("?" + query) if query else ""
        if admin_probe:
            if target.health_url:
                return target.health_url + suffix
            return target.origin + "/health" + suffix
        if path == "/v1":
            return target.base_url + suffix
        if path.startswith("/v1/"):
            return target.base_url + path[3:] + suffix
        return target.origin + path + suffix

    def _normalize_chat_body(self, path: str, body: bytes) -> Tuple[bytes, bool]:
        """兼容总是带 tools=[] 的客户端：空 tools 直接去掉，避免 vLLM 400。"""
        if not body or not path.endswith("/chat/completions"):
            return body, False
        if "application/json" not in self.headers.get("Content-Type", "").lower():
            return body, False
        try:
            obj = json.loads(body)
        except Exception:
            return body, False
        if not isinstance(obj, dict):
            return body, False

        changed = False
        tools = obj.get("tools")
        if "tools" in obj and (tools is None or tools == []):
            obj.pop("tools")
            changed = True
            if "tool_choice" in obj:
                obj.pop("tool_choice")
        if not changed:
            return body, False
        return json.dumps(obj, ensure_ascii=False).encode("utf-8"), True

    def _proxy_request(self, method: str, path: str, query: str, body: bytes, admin_probe: bool = False) -> None:
        target = self.state.get_target()
        url = self._target_url(target, path, query, admin_probe)
        parts = urlsplit(url)

        log_request_body = os.environ.get("PROXY_LOG_REQUEST_BODY", "").lower() in ("1", "true", "yes", "on")
        try:
            error_log_bytes = max(256, int(os.environ.get("PROXY_ERROR_LOG_BYTES", "4096")))
        except ValueError:
            error_log_bytes = 4096
        error_buf = bytearray()

        body, normalized = self._normalize_chat_body(path, body)
        if normalized:
            log("NORMALIZE %s %s: removed empty tools/tool_choice" % (method, path))

        headers: Dict[str, str] = {}
        for key, value in self.headers.items():
            lk = key.lower()
            if lk in HOP_BY_HOP:
                continue
            headers[key] = value
        headers["Host"] = parts.netloc
        if body or method in ("POST", "PUT", "PATCH"):
            headers["Content-Length"] = str(len(body))

        if target.auth_mode == "bearer":
            env_name = target.api_key_env or self.state.default_key_env or "VLLM_API_KEY"
            api_key = os.environ.get(env_name, "")
            if not api_key:
                raise ProxyError(500, "auth_key_missing",
                                 "快照要求 bearer 鉴权，但环境变量 %s 未设置" % env_name)
            headers["Authorization"] = "Bearer " + api_key

        host = parts.hostname or ""
        port = parts.port or (443 if parts.scheme == "https" else 80)
        connect_timeout = float(os.environ.get("PROXY_CONNECT_TIMEOUT", CONNECT_TIMEOUT))
        read_timeout = float(os.environ.get("PROXY_READ_TIMEOUT", READ_TIMEOUT))
        if parts.scheme == "https":
            ctx = ssl._create_unverified_context() if self.state.insecure_tls else ssl.create_default_context()
            conn: http.client.HTTPConnection = http.client.HTTPSConnection(
                host, port, timeout=connect_timeout, context=ctx)
        else:
            conn = http.client.HTTPConnection(host, port, timeout=connect_timeout)
        conn.timeout = read_timeout

        started = time.monotonic()
        wrote_header = False
        try:
            conn.request(method, parts.path + (("?" + parts.query) if parts.query else ""), body=body, headers=headers)
            resp = conn.getresponse()
            resp.headers
            self.send_response(resp.status, resp.reason)
            wrote_header = True

            transfer = (resp.getheader("Transfer-Encoding") or "").lower()
            length_raw = resp.getheader("Content-Length")
            chunked = "chunked" in transfer
            length = int(length_raw) if (length_raw and length_raw.isdigit()) else None

            for key, value in resp.getheaders():
                if key.lower() in HOP_BY_HOP or key.lower() in ("content-length", "transfer-encoding"):
                    continue
                self.send_header(key, value)

            self.send_header("X-Proxy-Target", target.ip)
            self.send_header("Cache-Control", "no-store")

            if chunked:
                self.send_header("Transfer-Encoding", "chunked")
            elif length is not None:
                self.send_header("Content-Length", str(length))
            else:
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()

            if method == "HEAD":
                return

            out_count = 0
            if chunked:
                while True:
                    piece = resp.read(READ_CHUNK)
                    if not piece:
                        break
                    if resp.status >= 400 and len(error_buf) < error_log_bytes:
                        error_buf.extend(piece[:error_log_bytes - len(error_buf)])
                    self.wfile.write(("%x\r\n" % len(piece)).encode("ascii"))
                    self.wfile.write(piece)
                    self.wfile.write(b"\r\n")
                    self.wfile.flush()
                    out_count += len(piece)
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            elif length is not None:
                remaining = length
                while remaining > 0:
                    piece = resp.read(min(READ_CHUNK, remaining))
                    if not piece:
                        break
                    if resp.status >= 400 and len(error_buf) < error_log_bytes:
                        error_buf.extend(piece[:error_log_bytes - len(error_buf)])
                    self.wfile.write(piece)
                    self.wfile.flush()
                    remaining -= len(piece)
                    out_count += len(piece)
            else:
                while True:
                    piece = resp.read(READ_CHUNK)
                    if not piece:
                        break
                    if resp.status >= 400 and len(error_buf) < error_log_bytes:
                        error_buf.extend(piece[:error_log_bytes - len(error_buf)])
                    self.wfile.write(piece)
                    self.wfile.flush()
                    out_count += len(piece)

            if resp.status >= 400:
                log("BACKEND ERROR %s %s -> %s [%s] target=%s" % (
                    method, path, url, resp.status, target.ip))
                if log_request_body:
                    log("  request_body: %s" % clip_text(body))
                log("  response_body: %s" % clip_text(bytes(error_buf), error_log_bytes))

            with self.state.lock:
                self.state.stats.proxied += 1
                self.state.stats.bytes_in += len(body)
                self.state.stats.bytes_out += out_count
            log("proxy %s %s -> %s [%s] %.2fs %dB" % (
                method, path, target.ip, resp.status, time.monotonic() - started, out_count))
        except (http.client.HTTPException, OSError) as exc:
            with self.state.lock:
                self.state.stats.errors += 1
            log("BACKEND ERROR %s %s -> %s transport_failed: %s" % (method, path, url, exc))
            if log_request_body:
                log("  request_body: %s" % clip_text(body))
            if not wrote_header:
                raise ProxyError(502, "backend_unreachable",
                                 "无法连接后端 %s: %s" % (url, exc))
            log("转发中断 %s: %s" % (url, exc))
        finally:
            try:
                conn.close()
            except Exception:
                pass


def watch_loop(state: AppState, stop: threading.Event) -> None:
    while not stop.wait(state.interval):
        state.reload()


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Qwen4 API 中间代理（穿透模式）")
    default_config = os.path.join(os.path.dirname(os.path.abspath(__file__)), "config")
    parser.add_argument("--config-dir", default=os.environ.get("API_CONFIG_DIR", default_config),
                        help="active-api-*.json 所在目录（默认 app/config）")
    parser.add_argument("--host", default=os.environ.get("PROXY_HOST", "127.0.0.1"),
                        help="监听地址（默认 127.0.0.1，需要局域网访问用 0.0.0.0）")
    parser.add_argument("--port", type=int, default=int(os.environ.get("PROXY_PORT", "8001")),
                        help="监听端口（默认 8001，避开后端 vLLM 的 8000）")
    parser.add_argument("--interval", type=int,
                        default=int(os.environ.get("PROXY_CONFIG_INTERVAL", DEFAULT_CONFIG_INTERVAL)),
                        help="配置扫描间隔秒数（默认 300，即 5 分钟）")
    parser.add_argument("--admin-token", default=os.environ.get("PROXY_ADMIN_TOKEN", ""),
                        help="管理接口 token；设置后 /admin/* 需要 Bearer 或 X-Admin-Token")
    parser.add_argument("--backend-key-env", default=os.environ.get("PROXY_BACKEND_KEY_ENV", "VLLM_API_KEY"),
                        help="快照未指定 api_key_env 时使用的后端 key 环境变量名")
    parser.add_argument("--insecure-tls", action="store_true",
                        help="后端为 https 且使用自签证书时跳过校验")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    state = AppState(
        config_dir=args.config_dir,
        interval=max(5, args.interval),
        admin_token=args.admin_token,
        default_key_env=args.backend_key_env,
        insecure_tls=args.insecure_tls,
    )
    state.reload()

    server = ProxyHTTPServer((args.host, args.port), ProxyHandler)
    server.app_state = state  # type: ignore[attr-defined]

    stop = threading.Event()
    watcher = threading.Thread(target=watch_loop, args=(state, stop), name="config-watcher", daemon=True)
    watcher.start()

    def handle_signal(signum: int, frame: Any) -> None:
        log("收到信号 %s，准备退出" % signum)
        threading.Thread(target=server.shutdown, daemon=True).start()

    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(sig, handle_signal)
        except ValueError:
            pass

    log("代理已启动 http://%s:%d | 配置目录 %s | 扫描间隔 %ds | 文档 /docs" % (
        args.host, args.port, os.path.abspath(args.config_dir), state.interval))
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        stop.set()
        server.server_close()
        log("代理已退出")
    return 0


if __name__ == "__main__":
    sys.exit(main())
