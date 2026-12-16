#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Qwen4-35B-A3B · 本地客户端基本验证（HTTPS + 本地生成的自签 CA）

只做「最基本验证」，不做任何测评：
  1. TLS 能握手，且证书由我们的 CA 签发（不给 CA 时必须失败 —— 可选负向检查）
  2. GET  /v1/models 能列出模型
  3. POST /v1/chat/completions 非流式能出字
  4. POST /v1/chat/completions 流式能出分片并测出 TTFT

纯标准库，不依赖 requests / openai。

用法：
  python scripts/local/smoke_api.py \
      --base-url https://47.111.104.154:8000/v1 \
      --ca-cert secrets/certs/ca.crt \
      --api-key "$VLLM_API_KEY"

  # 走 SSH 隧道（本地 8000 → 服务器 8000）时用 http
  python scripts/local/smoke_api.py --base-url http://127.0.0.1:8000/v1 --api-key "$VLLM_API_KEY"

退出码：0 = 全部通过；1 = 有失败项；2 = 参数/环境问题（没给 CA、URL 非法等）
"""
from __future__ import annotations

import argparse
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

PASS, FAIL = "PASS", "FAIL"
results: list[tuple[str, str, str]] = []


def record(name: str, status: str, detail: str = "") -> None:
    results.append((name, status, detail))
    mark = "\033[1;32m✔\033[0m" if status == PASS else "\033[1;31m✘\033[0m"
    print(f"  {mark} {name}" + (f"  — {detail}" if detail else ""))


# ------------------------------------------------------------------ TLS
def make_context(ca_cert: str | None, insecure: bool) -> ssl.SSLContext | None:
    """返回一个 SSLContext；返回 None 表示走明文 http。"""
    if insecure:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx
    if not ca_cert:
        raise SystemExit(
            "\033[1;31mERROR:\033[0m https 必须给 --ca-cert（自签 CA 的根证书）。\n"
            "  证书由 scripts/local/aliyun/04_make_certs.sh 生成，路径一般是 secrets/certs/ca.crt\n"
            "  临时跳过校验（不推荐）：加 --insecure"
        )
    if not os.path.isfile(ca_cert):
        raise SystemExit(f"\033[1;31mERROR:\033[0m 找不到 CA 文件：{ca_cert}")
    return ssl.create_default_context(cafile=ca_cert)


def open_url(req: urllib.request.Request, ctx, timeout: int):
    if ctx is None:
        return urllib.request.urlopen(req, timeout=timeout)
    return urllib.request.urlopen(req, timeout=timeout, context=ctx)


def describe_ssl_error(e: Exception) -> str:
    if isinstance(e, ssl.SSLCertVerificationError):
        return (f"证书校验失败：{e.verify_message}（{e.verify_code}）"
                "—— 确认 --ca-cert 是签发这张服务器证书的那个 CA")
    if isinstance(e, ssl.SSLError):
        return f"TLS 握手失败：{e}"
    return str(e)


# ------------------------------------------------------------------ 请求封装
def http_get(base: str, key: str, path: str, ctx, timeout: int = 30):
    req = urllib.request.Request(
        base.rstrip("/") + path,
        headers={**({"Authorization": f"Bearer {key}"} if key else {})},
        method="GET",
    )
    return open_url(req, ctx, timeout)


def http_post(base: str, key: str, path: str, payload: dict, ctx, timeout: int = 300):
    req = urllib.request.Request(
        base.rstrip("/") + path,
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            **({"Authorization": f"Bearer {key}"} if key else {}),
        },
        method="POST",
    )
    return open_url(req, ctx, timeout)


# ------------------------------------------------------------------ 主流程
def main() -> int:
    ap = argparse.ArgumentParser(description="自建 vLLM API 基本验证（HTTPS + 自签 CA）")
    ap.add_argument("--base-url", required=True,
                    help="例如 https://47.111.104.154:8000/v1 或 http://127.0.0.1:8000/v1")
    ap.add_argument("--ca-cert", default=os.environ.get("QWEN4_CA_CERT", ""),
                    help="自签 CA 根证书（ca.crt）。https 时必填")
    ap.add_argument("--insecure", action="store_true", help="跳过 TLS 校验（仅调试用）")
    ap.add_argument("--api-key", default=os.environ.get("VLLM_API_KEY", ""),
                    help="Bearer token，默认取环境变量 VLLM_API_KEY")
    ap.add_argument("--model", default="qwen4-35b-a3b")
    ap.add_argument("--timeout", type=int, default=300, help="单次请求超时（秒）")
    ap.add_argument("--prompt", default="用一句话说明什么是混合专家模型（MoE）。")
    ap.add_argument("--check-negative", action="store_true",
                    help="额外做负向检查：不给 CA 时必须连不上（证明真的在验签）")
    args = ap.parse_args()

    base = args.base_url.rstrip("/")
    parsed = urllib.parse.urlparse(base)
    if parsed.scheme not in ("http", "https"):
        print(f"\033[1;31mERROR:\033[0m base-url 必须以 http:// 或 https:// 开头：{base}")
        return 2
    if not parsed.netloc:
        print(f"\033[1;31mERROR:\033[0m base-url 缺少主机名：{base}")
        return 2

    try:
        ctx = make_context(args.ca_cert or None, args.insecure)
    except SystemExit as e:
        print(e)
        return 2

    print(f"\n基本验证  base_url={base}  model={args.model}")
    print(f"          CA={args.ca_cert or '(未指定)'}  "
          f"API-Key={'已设置' if args.api_key else '未设置'}\n")

    # ---------------------------------------------------- 0. 负向：不给 CA 必须失败
    if args.check_negative and parsed.scheme == "https" and not args.insecure:
        try:
            blind = ssl.create_default_context()          # 系统根证书，不含我们的 CA
            http_get(base, args.api_key, "/models", blind, timeout=30).read()
            record("负向检查（不给 CA 应失败）", FAIL,
                   "居然连上了 —— 说明服务端证书是公共 CA 签发的，或根本没开 TLS")
        except Exception as e:
            record("负向检查（不给 CA 应失败）", PASS, describe_ssl_error(e))

    # ---------------------------------------------------- 1. models
    try:
        with http_get(base, args.api_key, "/models", ctx, timeout=30) as r:
            data = json.loads(r.read().decode("utf-8"))
        ids = [m.get("id") for m in data.get("data", [])]
        record("GET /v1/models", PASS, f"可用模型：{ids}")
        if args.model not in ids:
            print(f"    \033[1;33m!\033[0m 请求的模型名 {args.model} 不在列表里，请改用列表中的名字")
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", "ignore")[:300]
        record("GET /v1/models", FAIL, f"HTTP {e.code}: {body}")
        return 1
    except Exception as e:
        record("GET /v1/models", FAIL, describe_ssl_error(e))
        return 1

    # ---------------------------------------------------- 2. 非流式
    t0 = time.time()
    try:
        with http_post(base, args.api_key, "/chat/completions", {
            "model": args.model,
            "messages": [{"role": "user", "content": args.prompt}],
            "max_tokens": 512,
        }, ctx, timeout=args.timeout) as r:
            data = json.loads(r.read().decode("utf-8"))
        msg = data["choices"][0]["message"]
        content = msg.get("content") or ""
        # vLLM 0.31 + --reasoning-parser qwen3 的字段名是 reasoning；
        # 老版本/其它后端用 reasoning_content，两者都兼容。
        reasoning = msg.get("reasoning") or msg.get("reasoning_content") or ""
        dt = time.time() - t0
        if content.strip() or reasoning.strip():
            detail = f"{dt:.1f}s，正文 {len(content)} 字符"
            if reasoning:
                detail += f"，思考 {len(reasoning)} 字符"
            record("非流式对话", PASS, detail)
        else:
            record("非流式对话", FAIL, "返回内容为空")
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", "ignore")[:300]
        record("非流式对话", FAIL, f"HTTP {e.code}: {body}")
        return 1
    except Exception as e:
        record("非流式对话", FAIL, describe_ssl_error(e))
        return 1

    # ---------------------------------------------------- 3. 流式 + TTFT
    try:
        ttft = None
        chunks = 0
        text = []
        t0 = time.time()
        with http_post(base, args.api_key, "/chat/completions", {
            "model": args.model,
            "messages": [{"role": "user", "content": "数到十，只输出数字。"}],
            # 思考型模型会先输出较长 reasoning；预算太小会只剩思考分片、
            # 正文一个都没有，造成「没有任何内容分片」的假失败。
            "max_tokens": 512,
            "stream": True,
        }, ctx, timeout=args.timeout) as r:
            for raw in r:
                line = raw.decode("utf-8", "ignore").strip()
                if not line.startswith("data:"):
                    continue
                if line == "data: [DONE]":
                    break
                try:
                    obj = json.loads(line[5:].strip())
                except json.JSONDecodeError:
                    continue
                delta = (obj.get("choices") or [{}])[0].get("delta") or {}
                # 思考分片也算有效 SSE 分片：本项目的模型常先输出 reasoning，
                # 只认 content 会把「流式通道正常」误判成失败。
                piece = (delta.get("content") or delta.get("reasoning")
                         or delta.get("reasoning_content"))
                if piece:
                    if ttft is None:
                        ttft = time.time() - t0
                    chunks += 1
                    text.append(piece)
        if chunks:
            record("流式输出", PASS,
                   f"TTFT≈{ttft:.2f}s，{chunks} 个分片，{''.join(text)[:40]!r}")
        else:
            record("流式输出", FAIL, "没有任何内容分片")
    except Exception as e:
        record("流式输出", FAIL, describe_ssl_error(e))

    # ---------------------------------------------------- 汇总
    n_fail = sum(1 for _, s, _ in results if s == FAIL)
    print(f"\n结论：{len(results) - n_fail}/{len(results)} 项通过")
    if n_fail:
        print("\033[1;31m有失败项，先修好再进 harness。\033[0m")
        return 1
    print("\033[1;32m基本验证通过 —— 自建 HTTPS API 可用，可以接本地 harness 了。\033[0m")
    return 0


if __name__ == "__main__":
    sys.exit(main())
