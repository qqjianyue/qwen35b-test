#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Qwen4-35B-A3B 测评 · 服务健康检查（纯标准库，无需额外依赖）

检查五件事：
  1. /v1/models 能列出模型
  2. 非流式对话正常
  3. 流式输出能出字，并测出 TTFT
  4. 思考内容在 reasoning_content 字段（不在正文里）
  5. 工具调用能被解析成 tool_calls

用法：
  python3 scripts/server/04_health_check.py \
      --base-url http://127.0.0.1:8000/v1 \
      --api-key $VLLM_API_KEY \
      [--model qwen4-35b-a3b]
"""
from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.error
import urllib.request

PASS, FAIL = "PASS", "FAIL"
results: list[tuple[str, str, str]] = []


def record(name: str, status: str, detail: str = "") -> None:
    results.append((name, status, detail))
    mark = "\033[1;32m✔\033[0m" if status == PASS else "\033[1;31m✘\033[0m"
    print(f"  {mark} {name}" + (f"  — {detail}" if detail else ""))


def post(base: str, key: str, path: str, payload: dict, timeout: int = 300):
    req = urllib.request.Request(
        base.rstrip("/") + path,
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            **({"Authorization": f"Bearer {key}"} if key else {}),
        },
        method="POST",
    )
    return urllib.request.urlopen(req, timeout=timeout)


def get(base: str, key: str, path: str, timeout: int = 30):
    req = urllib.request.Request(
        base.rstrip("/") + path,
        headers={**({"Authorization": f"Bearer {key}"} if key else {})},
        method="GET",
    )
    return urllib.request.urlopen(req, timeout=timeout)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", default="http://127.0.0.1:8000/v1")
    ap.add_argument("--api-key", default="")
    ap.add_argument("--model", default="qwen4-35b-a3b")
    args = ap.parse_args()

    base, key, model = args.base_url, args.api_key, args.model
    print(f"\n健康检查  base_url={base}  model={model}\n")

    # ---------------------------------------------------- 1. models
    try:
        with get(base, key, "/models", timeout=30) as r:
            data = json.loads(r.read().decode("utf-8"))
        ids = [m.get("id") for m in data.get("data", [])]
        record("GET /v1/models", PASS, f"可用模型：{ids}")
        if model not in ids:
            print(f"    \033[1;33m!\033[0m 请求的模型名 {model} 不在列表里，harness 里请用列表中的名字")
    except urllib.error.HTTPError as e:
        record("GET /v1/models", FAIL, f"HTTP {e.code}（api-key 不对？）")
        return 1
    except Exception as e:
        record("GET /v1/models", FAIL, str(e))
        return 1

    # ---------------------------------------------------- 2. 非流式
    t0 = time.time()
    try:
        with post(base, key, "/chat/completions", {
            "model": model,
            "messages": [{"role": "user", "content": "用一句话说明什么是混合专家模型（MoE）。"}],
            "max_tokens": 1024,
        }) as r:
            data = json.loads(r.read().decode("utf-8"))
        msg = data["choices"][0]["message"]
        content = msg.get("content") or ""
        reasoning = msg.get("reasoning") or msg.get("reasoning_content") or ""
        dt = time.time() - t0
        if content.strip():
            record("非流式对话", PASS, f"{dt:.1f}s，输出 {len(content)} 字符")
        elif reasoning.strip():
            # 思考模型常见：max_tokens 被 reasoning 吃光，content 为空但服务是好的
            record("非流式对话", PASS,
                   f"{dt:.1f}s，正文为空但思考 {len(reasoning)} 字符（token 预算被思考耗尽，非服务故障）")
        else:
            record("非流式对话", FAIL, "返回内容为空")
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", "ignore")[:300]
        record("非流式对话", FAIL, f"HTTP {e.code}: {body}")
        return 1
    except Exception as e:
        record("非流式对话", FAIL, str(e))
        return 1

    # ---------------------------------------------------- 3. 流式 + TTFT
    try:
        ttft = None
        chunks = 0
        t0 = time.time()
        req = urllib.request.Request(
            base.rstrip("/") + "/chat/completions",
            data=json.dumps({
                "model": model,
                "messages": [{"role": "user", "content": "数到二十，只输出数字。"}],
                "max_tokens": 256,
                "stream": True,
            }).encode("utf-8"),
            headers={"Content-Type": "application/json",
                     **({"Authorization": f"Bearer {key}"} if key else {})},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=300) as r:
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
                delta = obj["choices"][0].get("delta") or {}
                if delta.get("content") or delta.get("reasoning_content") or delta.get("reasoning"):
                    if ttft is None:
                        ttft = time.time() - t0
                    chunks += 1
        if chunks:
            record("流式输出", PASS, f"TTFT≈{ttft:.2f}s，收到 {chunks} 个含内容分片")
        else:
            record("流式输出", FAIL, "没有任何内容分片")
    except Exception as e:
        record("流式输出", FAIL, str(e))

    # ---------------------------------------------------- 4. 思考内容
    try:
        with post(base, key, "/chat/completions", {
            "model": model,
            "messages": [{"role": "user", "content": "27 * 43 等于多少？"}],
            "max_tokens": 1024,
        }) as r:
            data = json.loads(r.read().decode("utf-8"))
        msg = data["choices"][0]["message"]
        reasoning = msg.get("reasoning_content") or msg.get("reasoning") or ""
        content = msg.get("content") or ""
        if reasoning.strip():
            record("思考内容 (reasoning_content)", PASS,
                   f"思考 {len(reasoning)} 字符 / 正文 {len(content)} 字符")
        else:
            record("思考内容 (reasoning_content)", FAIL,
                   "没有 reasoning_content —— 检查 --reasoning-parser（思考可能混进正文，会影响 harness 体验）")
    except Exception as e:
        record("思考内容 (reasoning_content)", FAIL, str(e))

    # ---------------------------------------------------- 5. 工具调用
    try:
        with post(base, key, "/chat/completions", {
            "model": model,
            "messages": [{"role": "user", "content": "北京今天天气怎么样？用工具查。"}],
            "tools": [{
                "type": "function",
                "function": {
                    "name": "get_weather",
                    "description": "查询指定城市的天气",
                    "parameters": {
                        "type": "object",
                        "properties": {"city": {"type": "string"}},
                        "required": ["city"],
                    },
                },
            }],
            "tool_choice": "auto",
            "max_tokens": 512,
        }) as r:
            data = json.loads(r.read().decode("utf-8"))
        msg = data["choices"][0]["message"]
        calls = msg.get("tool_calls") or []
        if calls:
            fn = calls[0].get("function", {})
            record("工具调用 (tool_calls)", PASS,
                   f"解析到 {len(calls)} 个调用：{fn.get('name')}({str(fn.get('arguments'))[:80]})")
        else:
            record("工具调用 (tool_calls)", FAIL,
                   "未返回 tool_calls —— 检查 --tool-call-parser 与 --enable-auto-tool-choice")
    except Exception as e:
        record("工具调用 (tool_calls)", FAIL, str(e))

    # ---------------------------------------------------- 汇总
    n_fail = sum(1 for _, s, _ in results if s == FAIL)
    print(f"\n结论：{len(results) - n_fail}/{len(results)} 项通过")
    if n_fail:
        print("\033[1;31m有失败项。harness 接入前请先修好，尤其是流式/思考/工具调用三项。\033[0m")
        return 1
    print("\033[1;32m全部通过，可以接入本地 harness 了。\033[0m")
    return 0


if __name__ == "__main__":
    sys.exit(main())
