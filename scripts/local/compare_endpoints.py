#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Qwen4-35B-A3B 测评 · 人工体验对比助手（本地跑）

把同一条 prompt 同时发给「自建端点」和「官方百炼端点」，并排显示结果与耗时。
适合人工体验阶段：先用它快速看差异，再决定要不要切到 harness 里长跑。

两轮是**先后**跑的，同一时刻只有一个自建端点活着，所以这里的对比天然是两两的：
用 `--self-label` 标明当前跑的是哪一轮（fp8 / awq4），避免看混。

用法：
  python scripts/local/compare_endpoints.py --config secrets/endpoints.env
  python scripts/local/compare_endpoints.py --config secrets/endpoints.env --self-label "自建(AWQ4)"
  python scripts/local/compare_endpoints.py --config secrets/endpoints.env --prompt "解释一下 MoE"
  python scripts/local/compare_endpoints.py --config secrets/endpoints.env --suite scripts/eval/prompts/quick_suite.jsonl
  python scripts/local/compare_endpoints.py --config secrets/endpoints.env --interactive
"""
from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "eval"))
from run_eval import load_config  # noqa: E402

BOLD, DIM, GREEN, RED, YELLOW, RESET = (
    "\033[1m", "\033[2m", "\033[1;32m", "\033[1;31m", "\033[1;33m", "\033[0m")


def call(base: str, key: str, model: str, prompt: str, timeout: int,
         enable_thinking: bool, max_tokens: int) -> dict:
    payload = {
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": max_tokens,
        "temperature": 1.0,
        "top_p": 0.95,
        "top_k": 20,
    }
    if not enable_thinking:
        payload["chat_template_kwargs"] = {"enable_thinking": False}
    req = urllib.request.Request(
        base.rstrip("/") + "/chat/completions",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json",
                 **({"Authorization": f"Bearer {key}"} if key else {})},
        method="POST",
    )
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            data = json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return {"ok": False, "error": f"HTTP {e.code}: {e.read().decode('utf-8','ignore')[:200]}",
                "elapsed": time.time() - t0, "content": "", "reasoning": ""}
    except Exception as e:
        return {"ok": False, "error": f"{type(e).__name__}: {e}", "elapsed": time.time() - t0,
                "content": "", "reasoning": ""}
    msg = data["choices"][0].get("message", {}) or {}
    usage = data.get("usage") or {}
    return {
        "ok": True,
        "elapsed": time.time() - t0,
        "content": msg.get("content") or "",
        "reasoning": msg.get("reasoning_content") or "",
        "output_tokens": usage.get("completion_tokens"),
    }


def show_pair(name_a: str, a: dict, name_b: str, b: dict, max_show: int = 1200) -> None:
    print(f"\n{BOLD}{'='*78}{RESET}")
    for name, r in (("A", a), ("B", b)):
        label = name_a if name == "A" else name_b
        if not r["ok"]:
            print(f"{RED}[{label}] 请求失败{RESET}  {r['error']}")
            continue
        print(f"{GREEN}[{label}]{RESET} 耗时 {r['elapsed']:.2f}s"
              + (f"  输出 {r['output_tokens']} tok" if r.get("output_tokens") else "")
              + (f"  思考 {len(r['reasoning'])} 字符" if r.get("reasoning") else ""))
        if r.get("reasoning"):
            print(f"{DIM}  ── 思考摘要 ──{RESET}")
            print(f"{DIM}  " + r["reasoning"][:300].replace("\n", "\n  ") + f"{DIM} …{RESET}")
        print(f"{DIM}  ── 最终回答 ──{RESET}")
        text = r["content"]
        print("  " + (text[:max_show] + ("\n  …(截断)" if len(text) > max_show else "")).replace("\n", "\n  "))
    print(f"{BOLD}{'='*78}{RESET}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="secrets/endpoints.env")
    ap.add_argument("--prompt", default="")
    ap.add_argument("--suite", default="")
    ap.add_argument("--interactive", action="store_true")
    ap.add_argument("--timeout", type=int, default=600)
    ap.add_argument("--max-tokens", type=int, default=2048)
    ap.add_argument("--no-thinking", action="store_true")
    ap.add_argument("--self-label", default="自建(L20)",
                    help="自建端的显示名，例如 自建(FP8) / 自建(AWQ4)，标明当前跑的是哪一轮")
    args = ap.parse_args()

    cfg = load_config(args.config)
    a_name = args.self_label
    a_base, a_key = cfg.get("SELF_BASE_URL"), cfg.get("SELF_API_KEY")
    a_model = cfg.get("SELF_MODEL", "qwen4-35b-a3b")
    b_name, b_base, b_key, b_model = "官方(百炼)", cfg.get("BAILIAN_BASE_URL"), cfg.get("BAILIAN_API_KEY"), cfg.get("BAILIAN_MODEL", "qwen4-35b-a3b")
    if not a_base or not b_base:
        print(f"⚠️  需要在 {args.config} 里同时配置 SELF_BASE_URL 和 BAILIAN_BASE_URL")
        print("    （也可以直接用环境变量 SELF_BASE_URL / SELF_API_KEY / BAILIAN_BASE_URL / BAILIAN_API_KEY）")
        return 2

    thinking = not args.no_thinking

    def run_pair(prompt: str) -> None:
        ra = call(a_base, a_key, a_model, prompt, args.timeout, thinking, args.max_tokens)
        rb = call(b_base, b_key, b_model, prompt, args.timeout, thinking, args.max_tokens)
        show_pair(a_name, ra, b_name, rb)

    if args.prompt:
        run_pair(args.prompt)
        return 0

    if args.suite:
        for line in Path(args.suite).read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            item = json.loads(line)
            print(f"\n{YELLOW}▶ {item['id']}  ({item.get('category','')}){RESET}")
            print(f"{DIM}{item['prompt'][:120]}{RESET}")
            run_pair(item["prompt"])
        return 0

    if args.interactive:
        print(f"{DIM}输入问题，空行或 Ctrl-C 退出。{RESET}")
        while True:
            try:
                p = input("\n你> ").strip()
            except (EOFError, KeyboardInterrupt):
                print()
                return 0
            if not p:
                return 0
            run_pair(p)

    ap.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
