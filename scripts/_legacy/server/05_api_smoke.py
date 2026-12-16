#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""长上下文冒烟：验证 256K 上下文真的可用（不再被 32768 拒绝）。"""
import json
import sys
import time
import urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8000/v1"


def post(payload, timeout=900):
    req = urllib.request.Request(
        BASE + "/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
    )
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode()), time.time() - t0
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode() or "{}"), time.time() - t0


# 1) 客户端同款请求：小 prompt + 16000 输出预算 → 原来必 400
code, body, dt = post({
    "model": "qwen4-35b-a3b",
    "messages": [{"role": "user", "content": "请只回复两个字：收到"}],
    "max_tokens": 16000,
    "temperature": 0,
})
ok1 = code == 200
print("[1] max_tokens=16000 小 prompt : HTTP %s  %.1fs  -> %s" % (
    code, dt, "PASS" if ok1 else (body.get("error", {}).get("message") or "")[:160]))

# 2) 真·长上下文：约 40K token 的 prompt（超过旧的 32768 上限）
filler = "2026-12-13 22:00:00 INFO worker-7 processed batch id=%08d rows=512 status=ok\n"
need = 40000 * 4 // len(filler) + 1
long_prompt = ("下面是一段日志，请只回复最后一行的 id 数字，不要解释。\n"
               + "".join(filler % i for i in range(need))
               + "最终标记 FINAL-ID-987654\n问：最后那个 id 是多少？只回数字。")
code, body, dt = post({
    "model": "qwen4-35b-a3b",
    "messages": [{"role": "user", "content": long_prompt}],
    "max_tokens": 64,
    "temperature": 0,
})
usage = body.get("usage") or {}
ok2 = code == 200 and (usage.get("prompt_tokens") or 0) > 32768
print("[2] 长 prompt(>32K)              : HTTP %s  %.1fs  prompt_tokens=%s -> %s" % (
    code, dt, usage.get("prompt_tokens"), "PASS" if ok2 else "FAIL"))
if code == 200:
    msg = body["choices"][0]["message"]
    print("    回复: %r" % ((msg.get("content") or msg.get("reasoning") or "")[:80],))
else:
    print("    错误: %s" % (body.get("error", {}).get("message") or "")[:200])

# 3) 工具调用（智能体实际依赖的能力）
code, body, dt = post({
    "model": "qwen4-35b-a3b",
    "messages": [{"role": "user", "content": "北京天气怎么样？用工具查。"}],
    "tools": [{
        "type": "function",
        "function": {
            "name": "get_weather",
            "description": "查询某城市天气",
            "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]},
        },
    }],
    "max_tokens": 1024,
    "temperature": 0,
})
tc = ((body.get("choices") or [{}])[0].get("message") or {}).get("tool_calls") or []
print("[3] tool_calls                  : HTTP %s  %.1fs  -> %s" % (
    code, dt, "PASS" if tc else "FAIL"))
if tc:
    print("    调用: %s(%s)" % (tc[0]["function"]["name"], tc[0]["function"]["arguments"]))

print("\nRESULT: %s" % ("ALL PASS" if (ok1 and ok2 and tc) else "HAS FAILURE"))
sys.exit(0 if (ok1 and ok2 and tc) else 1)