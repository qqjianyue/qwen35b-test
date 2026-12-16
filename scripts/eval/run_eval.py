#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Qwen4-35B-A3B 测评 · 多端点同题对比（纯标准库）

同一批题、同一组采样参数，分别打「自建端点」和「官方百炼端点」，产出可比结果。

用法：
  python scripts/eval/run_eval.py --config secrets/endpoints.env
  python scripts/eval/run_eval.py --config secrets/endpoints.env --suite scripts/eval/prompts/quick_suite.jsonl
  python scripts/eval/run_eval.py --config secrets/endpoints.env --only self
  python scripts/eval/run_eval.py --config secrets/endpoints.env --only bailian --tag official

--tag 标注这是哪一条臂（fp8 / awq4 / official），写进文件名与 JSON，
供 scripts/eval/make_report.py 归组做三臂对比。

配置文件缺失时自动回退到环境变量 SELF_BASE_URL / SELF_API_KEY / SELF_MODEL /
BAILIAN_BASE_URL / BAILIAN_API_KEY / BAILIAN_MODEL。

输出：
  results/eval_<tag>_<时间戳>.json    原始数据
  results/eval_<tag>_<时间戳>.md      对比表
"""
from __future__ import annotations

import argparse
import json
import os
import re
import statistics
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

DEFAULT_SUITE = Path(__file__).parent / "prompts" / "quick_suite.jsonl"

# 允许从环境变量兜底（服务器上 run_round.sh 直接 export，不必写配置文件）
ENV_KEYS = (
    "SELF_BASE_URL", "SELF_API_KEY", "SELF_MODEL",
    "BAILIAN_BASE_URL", "BAILIAN_API_KEY", "BAILIAN_MODEL",
)


# ------------------------------------------------------------------ 配置
def load_env_file(path: str) -> dict:
    env: dict[str, str] = {}
    if not path or path == "/dev/null":
        return env
    p = Path(path)
    if not p.exists():
        return env
    for line in p.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        env[k.strip()] = v.strip().strip('"').strip("'")
    return env


def load_config(path: str) -> dict:
    """配置文件优先，缺失的键用环境变量补齐。"""
    cfg = load_env_file(path)
    for k in ENV_KEYS:
        if not cfg.get(k):
            v = os.environ.get(k, "").strip()
            if v:
                cfg[k] = v
    return cfg


# ------------------------------------------------------------------ 评分规则
def score(item: dict, content: str, reasoning: str, tool_calls: list) -> tuple[bool, str]:
    c = item.get("checker") or {"type": "manual"}
    t = c.get("type")

    if t == "boxed":
        m = re.findall(r"\\boxed\{([^}]*)\}", content)
        got = m[-1].strip() if m else None
        exp = str(c.get("expected", "")).strip()
        ok = got is not None and got.replace(" ", "") == exp.replace(" ", "")
        return ok, (f"\\boxed={got}" if got else "未找到 \\boxed")

    if t == "contains":
        needles = c.get("must_contain") or []
        missing = [n for n in needles if n.lower() not in content.lower()]
        return (not missing), ("" if not missing else f"缺少 {missing}")

    if t == "regex":
        pat = c.get("pattern", "")
        ok = bool(re.search(pat, content, re.S))
        return ok, ("" if ok else f"不匹配 /{pat}/")

    if t == "json":
        m = re.search(r"\{.*\}", content, re.S)
        if not m:
            return False, "未找到 JSON"
        try:
            obj = json.loads(m.group(0))
        except json.JSONDecodeError as e:
            return False, f"JSON 解析失败: {e}"
        need = c.get("required_keys") or []
        missing = [k for k in need if k not in obj]
        return (not missing), ("" if not missing else f"缺字段 {missing}")

    if t == "tool":
        want = c.get("tool_name")
        names = [tc.get("function", {}).get("name") for tc in tool_calls]
        ok = want in names
        return ok, f"tool_calls={names}"

    return True, "（人工判定）"


# ------------------------------------------------------------------ 请求
def call_endpoint(base: str, key: str, model: str, item: dict,
                  timeout: int, temperature: float, top_p: float, top_k: int,
                  enable_thinking: bool) -> dict:
    messages = []
    if item.get("system"):
        messages.append({"role": "system", "content": item["system"]})
    messages.append({"role": "user", "content": item["prompt"]})

    payload: dict = {
        "model": model,
        "messages": messages,
        "max_tokens": item.get("max_tokens", 1024),
        "temperature": temperature,
        "top_p": top_p,
    }
    if top_k:
        payload["top_k"] = top_k
    if not enable_thinking:
        payload["chat_template_kwargs"] = {"enable_thinking": False}
    if item.get("tools"):
        payload["tools"] = item["tools"]
        payload["tool_choice"] = "auto"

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
                "elapsed": time.time() - t0, "content": "", "reasoning": "",
                "tool_calls": [], "passed": False, "detail": "请求失败"}
    except Exception as e:
        return {"ok": False, "error": f"{type(e).__name__}: {e}", "elapsed": time.time() - t0,
                "content": "", "reasoning": "", "tool_calls": [], "passed": False, "detail": "请求失败"}

    elapsed = time.time() - t0
    msg = data["choices"][0].get("message", {}) or {}
    content = msg.get("content") or ""
    reasoning = msg.get("reasoning_content") or ""
    tool_calls = msg.get("tool_calls") or []
    usage = data.get("usage") or {}

    passed, detail = score(item, content, reasoning, tool_calls)
    return {
        "ok": True,
        "elapsed": round(elapsed, 3),
        "content": content,
        "reasoning_chars": len(reasoning),
        "output_tokens": usage.get("completion_tokens"),
        "prompt_tokens": usage.get("prompt_tokens"),
        "tool_calls": tool_calls,
        "passed": passed,
        "detail": detail,
        "error": None,
    }


# ------------------------------------------------------------------ 主流程
def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="secrets/endpoints.env")
    ap.add_argument("--suite", default=str(DEFAULT_SUITE))
    ap.add_argument("--only", choices=["self", "bailian", "both"], default="both")
    ap.add_argument("--timeout", type=int, default=600)
    ap.add_argument("--temperature", type=float, default=1.0)
    ap.add_argument("--top-p", type=float, default=0.95)
    ap.add_argument("--top-k", type=int, default=20)
    ap.add_argument("--no-thinking", action="store_true", help="关闭思考模式")
    ap.add_argument("--tag", default="", help="臂标识，例如 fp8 / awq4 / official；写入结果文件名与 JSON")
    ap.add_argument("--outdir", default="results")
    args = ap.parse_args()

    cfg = load_config(args.config)
    if not cfg:
        print(f"⚠️  没能从 {args.config} 读到配置（文件不存在或为空）。")
        print("    可以直接用环境变量：SELF_BASE_URL / SELF_API_KEY / BAILIAN_BASE_URL / BAILIAN_API_KEY")
        return 2

    tag = args.tag.strip()
    self_label = f"自建({tag})" if tag else "自建(L20)"

    endpoints = []
    if args.only in ("self", "both"):
        endpoints.append((self_label, cfg.get("SELF_BASE_URL", ""),
                          cfg.get("SELF_API_KEY", ""), cfg.get("SELF_MODEL", "qwen4-35b-a3b")))
    if args.only in ("bailian", "both"):
        endpoints.append(("官方(百炼)", cfg.get("BAILIAN_BASE_URL", ""),
                          cfg.get("BAILIAN_API_KEY", ""), cfg.get("BAILIAN_MODEL", "qwen4-35b-a3b")))
    endpoints = [e for e in endpoints if e[1]]
    if not endpoints:
        print("没有可用的端点配置，检查 secrets/endpoints.env")
        return 2

    items = [json.loads(l) for l in Path(args.suite).read_text(encoding="utf-8").splitlines() if l.strip()]
    print(f"\n题库：{args.suite}（{len(items)} 题）")
    for name, base, _k, _m in endpoints:
        print(f"端点：{name}  {base}")
    print(f"采样：temperature={args.temperature} top_p={args.top_p} top_k={args.top_k} "
          f"thinking={not args.no_thinking}\n")

    all_results: dict[str, dict[str, dict]] = {}
    for name, base, key, model in endpoints:
        print(f"—— {name} ——")
        per_item = {}
        for item in items:
            r = call_endpoint(base, key, model, item, args.timeout,
                              args.temperature, args.top_p, args.top_k,
                              not args.no_thinking)
            per_item[item["id"]] = r
            mark = "✔" if r["passed"] else "✘"
            print(f"  {mark} {item['id']:<16} {r['elapsed']:>7.2f}s  {r['detail'][:60]}")
        all_results[name] = per_item

    # ---------------------------------------------------------- 汇总
    outdir = Path(args.outdir)
    outdir.mkdir(parents=True, exist_ok=True)
    ts = time.strftime("%Y%m%d_%H%M%S")

    summary = {}
    for name, per_item in all_results.items():
        vals = list(per_item.values())
        passed = sum(1 for v in vals if v["passed"])
        lats = [v["elapsed"] for v in vals if v["ok"]]
        summary[name] = {
            "passed": passed,
            "total": len(vals),
            "pass_rate": round(passed / max(1, len(vals)), 4),
            "elapsed_mean": round(statistics.mean(lats), 3) if lats else None,
            "elapsed_max": round(max(lats), 3) if lats else None,
        }

    json_path = outdir / (f"eval_{tag}_{ts}.json" if tag else f"eval_{ts}.json")
    json_path.write_text(json.dumps(
        {"tag": tag, "timestamp": ts, "suite": str(args.suite),
         "sampling": {"temperature": args.temperature, "top_p": args.top_p,
                      "top_k": args.top_k, "thinking": not args.no_thinking},
         "summary": summary, "results": all_results},
        ensure_ascii=False, indent=2), encoding="utf-8")

    md = [f"# 测评对比 {ts}", "",
          f"臂标识（tag）：`{tag or '未标注'}`", "",
          f"题库：`{args.suite}`　采样：temperature={args.temperature} top_p={args.top_p} "
          f"top_k={args.top_k} thinking={not args.no_thinking}", "",
          "## 汇总", "", "| 端点 | 通过 | 总数 | 通过率 | 平均耗时(s) | 最慢(s) |",
          "|---|---|---|---|---|---|"]
    for name, s in summary.items():
        md.append(f"| {name} | {s['passed']} | {s['total']} | {s['pass_rate']:.0%} | "
                  f"{s['elapsed_mean']} | {s['elapsed_max']} |")

    ids = list(next(iter(all_results.values())).keys())
    md += ["", "## 逐题", "", "| 题号 | " + " | ".join(all_results.keys()) + " |",
           "|---|" + "---|" * len(all_results)]
    for iid in ids:
        cells = []
        for name in all_results:
            r = all_results[name][iid]
            cells.append(("✔ 通过" if r["passed"] else "✘ 未通过") + f"（{r['elapsed']:.1f}s）")
        md.append(f"| {iid} | " + " | ".join(cells) + " |")

    md_path = outdir / (f"eval_{tag}_{ts}.md" if tag else f"eval_{ts}.md")
    md_path.write_text("\n".join(md), encoding="utf-8")

    print(f"\n结果已写入：\n  {json_path}\n  {md_path}")
    print("\n解读提醒：思考链措辞不同不算失败项；只看最终答案、工具调用成功率与耗时。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
