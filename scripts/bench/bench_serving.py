#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Qwen4-35B-A3B 测评 · 服务端性能压测（纯标准库）

测量 TTFT（首 token 延迟）/ TPOT（每 token 时间）/ 吞吐，并发档位可配。

用法（服务器上跑，走回环不耗公网流量）：
  python3 scripts/bench/bench_serving.py \
      --base-url http://127.0.0.1:8000/v1 \
      --api-key "$VLLM_API_KEY" \
      --concurrency 1,4,16 \
      --input-tokens 2048 --output-tokens 512 \
      --num-prompts 20 \
      --out /data/reports/bench_$(date +%Y%m%d_%H%M%S).json

报告里请同时附上 01_verify_env.sh 记录到的：功耗上限、PCIe 链路宽度、GPU 型号。
"""
from __future__ import annotations

import argparse
import json
import statistics
import sys
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

FILLER = (
    "以下是一段用于压测的背景材料，请先通读，再回答问题。\n"
    "本系统采用稀疏混合专家结构，路由层为每个 token 动态选择少量专家参与计算，"
    "因此显存占用由全部专家权重决定，而单步计算量只与激活专家数相关。"
    "长上下文场景下，线性注意力层以固定大小状态替代随长度增长的键值缓存。"
)


def build_prompt(input_tokens: int) -> str:
    """构造大约 input_tokens 长度的提示词。"""
    target = max(64, input_tokens)
    text = FILLER
    while len(text) < target:
        text += FILLER
    return text[:target] + "\n\n请用三句话总结上面这段材料的要点。"


def one_request(base: str, key: str, model: str, prompt: str,
                output_tokens: int, timeout: int) -> dict:
    payload = {
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": output_tokens,
        "temperature": 1.0,
        "top_p": 0.95,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    req = urllib.request.Request(
        base.rstrip("/") + "/chat/completions",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json",
                 **({"Authorization": f"Bearer {key}"} if key else {})},
        method="POST",
    )
    t0 = time.time()
    ttft = None
    text = []
    reasoning_chars = 0
    out_tokens = None
    err = None
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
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
                usage = obj.get("usage")
                if usage and usage.get("completion_tokens"):
                    out_tokens = usage["completion_tokens"]
                choices = obj.get("choices") or []
                if not choices:
                    continue
                delta = choices[0].get("delta") or {}
                piece = delta.get("content")
                if piece:
                    if ttft is None:
                        ttft = time.time() - t0
                    text.append(piece)
                elif delta.get("reasoning_content"):
                    reasoning_chars += len(delta["reasoning_content"])
    except urllib.error.HTTPError as e:
        err = f"HTTP {e.code}: {e.read().decode('utf-8','ignore')[:200]}"
    except Exception as e:
        err = f"{type(e).__name__}: {e}"

    total = time.time() - t0
    body = "".join(text)
    if out_tokens is None:
        out_tokens = max(1, len(body) // 4) if body else 0
    tpot = ((total - ttft) / max(1, out_tokens - 1)) if (ttft and out_tokens > 1) else None
    return {
        "ok": err is None and bool(body),
        "error": err,
        "ttft": ttft,
        "total": total,
        "output_tokens": out_tokens,
        "tpot": tpot,
        "reasoning_chars": reasoning_chars,
        "chars": len(body),
    }


def pct(values: list[float], p: float) -> float | None:
    if not values:
        return None
    s = sorted(values)
    k = (len(s) - 1) * p / 100
    lo, hi = int(k), min(int(k) + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (k - lo)


def run_level(args, c: int) -> dict:
    prompt = build_prompt(args.input_tokens)
    n = args.num_prompts
    results: list[dict] = []
    lock = threading.Lock()

    def worker():
        r = one_request(args.base_url, args.api_key, args.model, prompt,
                        args.output_tokens, args.timeout)
        with lock:
            results.append(r)

    t0 = time.time()
    with ThreadPoolExecutor(max_workers=c) as ex:
        list(ex.map(lambda _: worker(), range(n)))
    wall = time.time() - t0

    ok = [r for r in results if r["ok"]]
    fail = [r for r in results if not r["ok"]]
    ttfts = [r["ttft"] for r in ok if r["ttft"]]
    tpots = [r["tpot"] for r in ok if r["tpot"]]
    total_tokens = sum(r["output_tokens"] for r in ok)
    return {
        "concurrency": c,
        "requests": n,
        "ok": len(ok),
        "failed": len(fail),
        "wall_seconds": round(wall, 3),
        "ttft_mean": round(statistics.mean(ttfts), 4) if ttfts else None,
        "ttft_p50": round(pct(ttfts, 50), 4) if ttfts else None,
        "ttft_p95": round(pct(ttfts, 95), 4) if ttfts else None,
        "tpot_mean": round(statistics.mean(tpots), 5) if tpots else None,
        "output_tokens_total": total_tokens,
        "throughput_tok_s": round(total_tokens / wall, 2) if wall > 0 else None,
        "errors": [r["error"] for r in fail][:5],
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", default="http://127.0.0.1:8000/v1")
    ap.add_argument("--api-key", default="")
    ap.add_argument("--model", default="qwen4-35b-a3b")
    ap.add_argument("--concurrency", default="1,4,16")
    ap.add_argument("--input-tokens", type=int, default=2048)
    ap.add_argument("--output-tokens", type=int, default=512)
    ap.add_argument("--num-prompts", type=int, default=20)
    ap.add_argument("--timeout", type=int, default=600)
    ap.add_argument("--tag", default="", help="臂标识，例如 fp8 / awq4；写入结果 JSON 供 make_report 归组")
    ap.add_argument("--out", default="")
    args = ap.parse_args()

    levels = [int(x) for x in args.concurrency.split(",") if x.strip()]
    print(f"\n压测  base_url={args.base_url}  model={args.model}")
    print(f"输入≈{args.input_tokens} tok  输出上限={args.output_tokens} tok  每档 {args.num_prompts} 请求\n")

    rows = []
    hdr = f"{'并发':>4} {'成功':>6} {'失败':>4} {'TTFT均值':>9} {'TTFT p50':>9} {'TTFT p95':>9} {'TPOT':>8} {'吞吐tok/s':>10}"
    print(hdr)
    print("-" * 78)
    for c in levels:
        r = run_level(args, c)
        rows.append(r)
        print(f"{r['concurrency']:>4} {r['ok']:>6} {r['failed']:>4} "
              f"{str(r['ttft_mean']):>9} {str(r['ttft_p50']):>9} {str(r['ttft_p95']):>9} "
              f"{str(r['tpot_mean']):>8} {str(r['throughput_tok_s']):>10}")
        if r["errors"]:
            print(f"     错误样例：{r['errors'][0]}")

    payload = {
        "tag": args.tag,
        "base_url": args.base_url,
        "model": args.model,
        "input_tokens": args.input_tokens,
        "output_tokens": args.output_tokens,
        "num_prompts": args.num_prompts,
        "concurrency_levels": levels,
        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
        "rows": rows,
    }
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
        print(f"\n结果已写入：{args.out}")
    else:
        print("\n" + json.dumps(payload, ensure_ascii=False, indent=2))
    print("\n提示：报告里请附上 01_verify_env.sh 的功耗上限与 PCIe 链路宽度，否则数字不可复现。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
