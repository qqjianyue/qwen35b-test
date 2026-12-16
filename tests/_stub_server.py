#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
单元测试用的本地桩服务（HTTP / HTTPS）

模拟两样东西：
  1. vLLM 的 OpenAI 兼容接口
     GET  /health              → "ok"
     GET  /v1/models           → {"data":[{"id":"qwen4-35b-a3b", ...}]}
     POST /v1/chat/completions → 非流式返回 JSON，流式返回 SSE
  2. ModelScope 的仓库探测接口
     GET /api/v1/models/<repo> → 200（--ms-known 名单内）或 404

用法：
  python _stub_server.py --mode https --cert server.crt --key server.key \
      --portfile /tmp/port --ms-known "Qwen/Qwen4-35B-A3B-FP8"

端口随机（绑 0），实际端口写入 --portfile。
"""
from __future__ import annotations

import argparse
import hashlib
import http.server
import json
import ssl
import sys


def payload_for(name: str, size: int) -> bytes:
    """确定性内容：同一文件名永远给出同一串字节。

    关键点：内容必须随位置变化，才能发现"续传偏移错位"这类
    「大小正确但开头缺字节」的静默损坏。
    """
    seed = sum((i + 1) * ord(c) for i, c in enumerate(name)) % 251
    return bytes((seed + i) % 256 for i in range(size))


def build_handler(ms_known: set[str], hf_known: set[str]):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        # -------------------------------------------------- helpers
        def _send(self, code: int, body: bytes, ctype: str = "application/json") -> None:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _json(self, code: int, obj) -> None:
            self._send(code, json.dumps(obj).encode("utf-8"))

        def log_message(self, *args) -> None:   # 静音
            pass

        # -------------------------------------------------- GET
        def do_GET(self) -> None:
            path = self.path.split("?")[0]
            if path in ("/health", "/v1/health"):
                self._send(200, b"ok", "text/plain")
            elif path.endswith("/models") and path.startswith("/v1"):
                self._json(200, {
                    "object": "list",
                    "data": [{
                        "id": "qwen4-35b-a3b",
                        "object": "model",
                        "created": 0,
                        "owned_by": "stub",
                    }],
                })
            elif path.startswith("/api/v1/models/") and path.endswith("/repo/files"):
                # 模拟 ModelScope 的文件清单接口
                self._json(200, {"Data": {"Files": [
                    {"Path": "model-00001-of-00002.bin", "Size": 4096, "Type": "blob"},
                    {"Path": "model-00002-of-00002.bin", "Size": 8192, "Type": "blob"},
                    {"Path": "config.json", "Size": 64, "Type": "blob"},
                ]}})
            elif path.startswith("/api/models/") and "/tree/" in path:
                # 模拟 HuggingFace 的 tree 接口（带 LFS sha256）
                name = path.split("/api/models/")[-1]
                files = [
                    ("model-00001-of-00002.bin", 4096),
                    ("model-00002-of-00002.bin", 8192),
                    ("config.json", 64),
                ]
                out = []
                for fn, size in files:
                    payload = payload_for(fn, size)
                    out.append({
                        "type": "file",
                        "oid": hashlib.sha1(payload).hexdigest(),
                        "size": size,
                        "lfs": {
                            "oid": hashlib.sha256(payload).hexdigest(),
                            "size": size,
                            "pointerSize": 135,
                        },
                        "path": fn,
                    })
                self._json(200, out)
            elif ("/resolve/" in path and path.endswith("/config.json")
                  and not path.startswith("/models/")):
                # 模拟 HF 镜像的 config.json 探测路径（必须在通用 /resolve/ 之前判断，
                # 否则"这个仓在不在镜像上"永远返回 200，探测就没意义了）
                repo = path.lstrip("/").split("/resolve/")[0]
                if repo in hf_known:
                    # 用和通用下载分支一样的确定性载荷，size 才一致
                    self._send(200, payload_for("config.json", 64), "application/json")
                else:
                    self._json(404, {"error": "Entry Not Found"})
            elif "/resolve/" in path:
                # 模拟 ModelScope 的文件直链（CDN 路径）
                name = path.split("/resolve/")[-1]
                size = 64 if name.endswith(".json") else (4096 if "00001" in name else 8192)
                body = payload_for(name.rsplit("/", 1)[-1], size)
                rng = self.headers.get("Range")
                if rng and rng.startswith("bytes="):
                    try:
                        start = int(rng[len("bytes="):].split("-")[0])
                    except ValueError:
                        start = 0
                    if 0 < start < size:
                        part = body[start:]
                        self.send_response(206)
                        self.send_header("Content-Type", "application/octet-stream")
                        self.send_header("Content-Length", str(len(part)))
                        self.send_header("Content-Range", f"bytes {start}-{size - 1}/{size}")
                        self.end_headers()
                        self.wfile.write(part)
                        return
                self._send(200, body, "application/octet-stream")
            elif path.startswith("/api/v1/models/"):
                repo = path[len("/api/v1/models/"):]
                if repo in ms_known:
                    self._json(200, {"Name": repo, "Path": repo})
                else:
                    self._json(404, {"errors": "NotFound", "Message": f"repo {repo} not found"})
            else:
                self._json(404, {"error": "not found", "path": path})

        # -------------------------------------------------- POST
        def do_POST(self) -> None:
            path = self.path.split("?")[0]
            if not path.endswith("/chat/completions"):
                self._json(404, {"error": "not found", "path": path})
                return
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            raw = self.rfile.read(length) if length else b"{}"
            try:
                payload = json.loads(raw.decode("utf-8"))
            except Exception:
                payload = {}

            if payload.get("stream"):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()
                for piece in ("1", "2", "3", "4", "5"):
                    chunk = {
                        "id": "chatcmpl-stub",
                        "object": "chat.completion.chunk",
                        "model": payload.get("model", "qwen4-35b-a3b"),
                        "choices": [{
                            "index": 0,
                            "delta": {"content": piece},
                            "finish_reason": None,
                        }],
                    }
                    self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode("utf-8"))
                    self.wfile.flush()
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
                self.close_connection = True
                return

            self._json(200, {
                "id": "chatcmpl-stub",
                "object": "chat.completion",
                "created": 0,
                "model": payload.get("model", "qwen4-35b-a3b"),
                "choices": [{
                    "index": 0,
                    "message": {
                        "role": "assistant",
                        "content": "这是桩服务返回的固定回答。",
                        "reasoning_content": "",
                    },
                    "finish_reason": "stop",
                }],
                "usage": {"prompt_tokens": 11, "completion_tokens": 9, "total_tokens": 20},
            })

    return Handler


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", default="http", choices=["http", "https"])
    ap.add_argument("--cert", default="")
    ap.add_argument("--key", default="")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--portfile", required=True)
    ap.add_argument("--ms-known", default="", help="逗号分隔的「ModelScope 上存在」的仓库名")
    ap.add_argument("--hf-known", default=None, help="逗号分隔的「HF 镜像上存在」的仓库名（默认同 ms-known）")
    args = ap.parse_args()

    known = {x.strip() for x in args.ms_known.split(",") if x.strip()}
    hf_raw = args.ms_known if args.hf_known is None else args.hf_known
    hf = {x.strip() for x in hf_raw.split(",") if x.strip()}
    httpd = http.server.HTTPServer((args.host, 0), build_handler(known, hf))

    if args.mode == "https":
        if not args.cert or not args.key:
            print("https 模式必须给 --cert/--key", file=sys.stderr)
            return 2
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(args.cert, args.key)
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)

    with open(args.portfile, "w", encoding="utf-8") as f:
        f.write(str(httpd.server_address[1]))
    sys.stderr.write(f"stub listening on {httpd.server_address[0]}:{httpd.server_address[1]}\n")
    httpd.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
