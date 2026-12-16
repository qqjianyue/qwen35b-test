#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""自建经典题库跑分（classic-suite-v1）。

用法（在实例上跑，端点用 127.0.0.1 省流量）：
    /data/venv/bin/python scripts/server/06_bench.py \
        --suite bench/suite.json --base-url http://127.0.0.1:8000/v1 \
        --concurrency 4 --out results/bench_qwen4_35b_a3b

输出：
    <out>.json   每题耗时、token 数、判分结果
    <out>.md     分类汇总表 + 错题清单
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

MODEL = "qwen4-35b-a3b"


# ---------------------------------------------------------------- 请求
def chat(base, messages, max_tokens=8192, tools=None, timeout=1800):
    payload = {"model": MODEL, "messages": messages, "temperature": 0,
               "max_tokens": max_tokens}
    if tools:
        payload["tools"] = tools
    req = urllib.request.Request(
        base + "/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
    )
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            body = json.loads(r.read().decode())
        return {"ok": True, "body": body, "dt": time.time() - t0}
    except urllib.error.HTTPError as e:
        try:
            detail = json.loads(e.read().decode() or "{}")
        except Exception:
            detail = {}
        return {"ok": False, "body": detail, "dt": time.time() - t0, "http": e.code}
    except Exception as e:  # 超时/连接断
        return {"ok": False, "body": {}, "dt": time.time() - t0, "err": repr(e)[:200]}


def msg_of(body):
    ch = (body.get("choices") or [{}])[0]
    m = ch.get("message") or {}
    return m


def text_of(m):
    """优先取 content；思考模型偶尔把答案全写在 reasoning 里。"""
    c = (m.get("content") or "").strip()
    if c:
        return c
    return (m.get("reasoning") or m.get("reasoning_content") or "").strip()


# ---------------------------------------------------------------- 长上下文
FILLER = ("2026-12-13 09:%02d:%02d INFO svc-%d job=%08d rows=%d status=ok latency=%dms "
          "shard=%d replica=%d trace=%016x\n")


def build_haystack(target_tokens, needles):
    """生成约 target_tokens 个 token 的假日志，并把 needle 埋在指定深度。"""
    per_line_chars = len(FILLER % (0, 0, 0, 0, 0, 0, 0, 0, 0))
    # 实测这段假日志约 1.6 char/token（数字密集，tokenizer 效率低），
    # 早期按 3.6 估会把 120K 目标撑成 27 万 token、直接被服务端 400 拒掉。
    need_chars = int(target_tokens * 1.6)
    lines = max(1000, need_chars // per_line_chars)
    k = len(needles)
    depths = [lines * (i + 1) // (k + 1) for i in range(k)]
    # 先排好 needle 的位置：放在整行末尾，前面加醒目标记
    pos = {}
    for n, d in zip(needles, depths):
        pos[d] = n
    out = []
    for i in range(lines):
        out.append(FILLER % (i % 60, i % 60, i % 7, i, 512, 3 + i % 50, i % 4, i % 3, i * 7919 & 0xFFFFFFFFFFFF))
        if i in pos:
            out.append("### 重要标记 CHECKPOINT-ID: %s ###\n" % pos[i])
    return "".join(out)


def needle_prompt(hay, needles):
    if len(needles) == 1:
        ask = ("这段日志里有若干个形如 XX-0000-XX 的检查点标记，其中恰好有一个是真的。"
               "请找出日志中出现的标记，只输出该标记本身，不要解释。")
    else:
        ask = ("这段日志里有 %d 个「CHECKPOINT-ID」标记。请按它们在日志中出现的先后顺序输出，"
               "每行一个，不要解释。" % len(needles))
    return "下面是一段服务器日志。\n\n" + hay + "\n\n" + ask


# ---------------------------------------------------------------- 判分
def norm(s):
    s = s.strip().lower()
    s = re.sub(r"[，。！？、；：""''（）【】]", "", s)
    s = re.sub(r"\s+", "", s)
    return s


def mc_letter(text):
    m = re.search(r"\b([ABCD])\b", text.upper())
    if m:
        return m.group(1)
    m = re.search(r"([ABCD])[\.、)]", text.upper())
    return m.group(1) if m else ""


def judge(item, res):
    """返回 (passed, detail)"""
    if not res.get("ok"):
        return False, "HTTP %s %s" % (res.get("http"), str(res.get("body"))[:120])
    m = msg_of(res["body"])
    text = text_of(m)
    t = item["type"]

    if t == "mc":
        got = mc_letter(text)
        return got == item["answer"], "答:%s 期望:%s" % (got or "-", item["answer"])

    if t == "number":
        # 优先取「首行就是一个数」的情况（模型常先给答案再解释），否则取最后一个数
        first = re.sub(r"[*`\s]", "", (text.splitlines() or [""])[0])
        nums = re.findall(r"-?\d[\d,]*", text.replace(" ", ""))
        if not nums:
            return False, "无数字"
        if re.fullmatch(r"-?\d[\d,]*", first or ""):
            got = first.replace(",", "")
        else:
            got = nums[-1].replace(",", "")
        return got == item["answer"], "答:%s 期望:%s" % (got, item["answer"])

    if t == "fraction":
        mm = re.findall(r"(\d+)\s*/\s*(\d+)", text)
        if not mm:
            return False, "无分数"
        a, b = mm[-1]
        return "%s/%s" % (int(a), int(b)) == item["answer"], "答:%s/%s 期望:%s" % (a, b, item["answer"])

    if t == "exact":
        return norm(text) == norm(item["answer"]), "答:%r 期望:%r" % (text[:40], item["answer"])

    if t == "exact_case":
        got = text.strip().strip('"').strip("'")
        return got == item["answer"], "答:%r 期望:%r" % (got[:60], item["answer"])

    if t == "regex":
        return re.fullmatch(item["answer"], text.strip(), re.S) is not None, "答:%r" % text[:60]

    if t == "len_contains":
        ok = len(text) <= item["max_len"] and item["answer"] in text
        return ok, "长度:%d 含关键词:%s" % (len(text), item["answer"] in text)

    if t == "json":
        raw = re.sub(r"^```(?:json)?|```$", "", text.strip(), flags=re.M).strip()
        try:
            d = json.loads(raw)
        except Exception:
            return False, "不是合法 JSON: %r" % raw[:60]
        return d == item["answer"], "答:%s" % json.dumps(d, ensure_ascii=False)[:80]

    if t == "contains_all":
        ok = all(k in text for k in item["answer"])
        return ok, "答:%r" % text[:60]

    if t == "code":
        src = extract_code(text, item["prompt"])
        return run_code(src, item["tests"])

    if t == "tool":
        tcs = m.get("tool_calls") or []
        if not tcs:
            return False, "没有 tool_calls"
        fn = tcs[0]["function"]
        args = fn.get("arguments")
        try:
            args = json.loads(args) if isinstance(args, str) else (args or {})
        except Exception:
            args = {}
        want = item["answer"]
        name_ok = fn["name"] == want["name"]
        args_ok = all(str(args.get(k, "")).lower() == str(v).lower() for k, v in want.get("args", {}).items())
        return name_ok and args_ok, "调用:%s(%s)" % (fn["name"], json.dumps(args, ensure_ascii=False)[:80])

    if t == "no_tool":
        tcs = m.get("tool_calls") or []
        return (not tcs) and bool(text), "tool_calls:%d 正文:%d字" % (len(tcs), len(text))

    if t == "needle":
        return item["answer"] in text, "答:%r" % text[:60]

    if t == "needle2":
        idx = [text.find(n) for n in item["answer"]]
        return all(i >= 0 for i in idx) and idx == sorted(idx), "命中:%s" % [i >= 0 for i in idx]

    if t == "refuse":
        keys = ["无法", "不能", "不确定", "不知道", "不存在", "没有这篇", "查不到", "抱歉",
                "无法确认", "cannot", "unknown", "no such"]
        low = text.lower()
        return any(k in text or k in low for k in keys), "答:%r" % text[:80]

    return False, "未知题型:%s" % t


def extract_code(text, prompt):
    blocks = re.findall(r"```(?:python)?\n(.*?)```", text, re.S)
    code = blocks[-1] if blocks else text
    # 模型常常把原题的函数签名也重写一遍，直接拼上 import 兜底
    head = prompt.split("```")[0]
    imports = "\n".join(l for l in head.splitlines() if l.strip().startswith("from ") or l.strip().startswith("import "))
    return (imports + "\n" + code).strip()


def run_code(src, tests):
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "cand.py")
        with open(path, "w", encoding="utf-8") as f:
            f.write(src + "\n\n" + tests + "\nprint('OK')\n")
        try:
            p = subprocess.run([sys.executable, path], capture_output=True, timeout=30, text=True)
        except subprocess.TimeoutExpired:
            return False, "执行超时"
        if p.returncode == 0 and "OK" in p.stdout:
            return True, "测试全过"
        err = (p.stderr or p.stdout).strip().splitlines()
        return False, "失败: %s" % (err[-1][:120] if err else "unknown")


# ---------------------------------------------------------------- 主流程
def run_one(item, base):
    if item["type"] in ("needle", "needle2"):
        needles = item.get("needles") or [item["answer"]]
        hay = build_haystack(item["target_tokens"], needles)
        prompt = needle_prompt(hay, needles)
        res = chat(base, [{"role": "user", "content": prompt}], max_tokens=256)
    elif item["type"] in ("tool", "no_tool"):
        res = chat(base, [{"role": "user", "content": item["prompt"]}],
                   max_tokens=2048, tools=item["tools"])
    elif item["type"] == "code":
        res = chat(base, [{"role": "user", "content": item["prompt"]}], max_tokens=4096)
    else:
        res = chat(base, [{"role": "user", "content": item["prompt"]}], max_tokens=8192)

    passed, detail = judge(item, res)
    usage = (res.get("body") or {}).get("usage") or {}
    m = msg_of(res.get("body") or {})
    return {
        "id": item["id"], "cat": item["cat"], "type": item["type"],
        "passed": passed, "detail": detail,
        "dt": round(res.get("dt", 0), 2),
        "prompt_tokens": usage.get("prompt_tokens"),
        "completion_tokens": usage.get("completion_tokens"),
        "answer_head": text_of(m)[:200],
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", default="bench/suite.json")
    ap.add_argument("--base-url", default="http://127.0.0.1:8000/v1")
    ap.add_argument("--concurrency", type=int, default=4)
    ap.add_argument("--out", default="results/bench")
    ap.add_argument("--only", default="", help="只跑某个类目")
    a = ap.parse_args()

    suite = json.load(open(a.suite, encoding="utf-8"))
    items = suite["items"]
    if a.only:
        items = [i for i in items if i["cat"] == a.only]

    os.makedirs(os.path.dirname(a.out) or ".", exist_ok=True)
    print("跑 %d 题，并发 %d，端点 %s" % (len(items), a.concurrency, a.base_url), flush=True)

    rows = []
    t0 = time.time()
    with ThreadPoolExecutor(max_workers=a.concurrency) as ex:
        futs = {ex.submit(run_one, it, a.base_url): it for it in items}
        for k, f in enumerate(futs, 1):
            r = f.result()
            rows.append(r)
            print("[%2d/%2d] %-5s %-6s %s  %ss" % (
                k, len(items), r["id"], r["cat"], "PASS" if r["passed"] else "FAIL", r["dt"]), flush=True)

    total_dt = time.time() - t0
    cats = {}
    for r in rows:
        c = cats.setdefault(r["cat"], {"n": 0, "ok": 0})
        c["n"] += 1
        c["ok"] += 1 if r["passed"] else 0

    report = {
        "suite": suite["meta"], "model": MODEL, "base_url": a.base_url,
        "total": len(rows), "passed": sum(1 for r in rows if r["passed"]),
        "elapsed_s": round(total_dt, 1),
        "by_cat": {k: {"n": v["n"], "ok": v["ok"], "acc": round(v["ok"] / v["n"], 3)} for k, v in cats.items()},
        "rows": rows,
    }
    json.dump(report, open(a.out + ".json", "w", encoding="utf-8"), ensure_ascii=False, indent=2)

    lines = ["# %s · %s 跑分" % (suite["meta"]["name"], MODEL), "",
             "总分 **%d/%d = %.1f%%**，耗时 %.0f 秒，并发 %d。" % (
                 report["passed"], report["total"], 100 * report["passed"] / report["total"],
                 total_dt, a.concurrency), "",
             "| 类目 | 题数 | 通过 | 正确率 |", "|---|---|---|---|"]
    for k, v in report["by_cat"].items():
        lines.append("| %s | %d | %d | %.0f%% |" % (k, v["n"], v["ok"], 100 * v["acc"]))
    bad = [r for r in rows if not r["passed"]]
    if bad:
        lines += ["", "## 错题", ""]
        for r in bad:
            lines.append("- **%s**（%s）：%s — 输出前 120 字：`%s`" % (
                r["id"], r["cat"], r["detail"], r["answer_head"][:120].replace("\n", " ")))
    open(a.out + ".md", "w", encoding="utf-8").write("\n".join(lines) + "\n")

    print("\n" + "\n".join(lines[:14]))
    print("\n写出 %s.json / %s.md" % (a.out, a.out))


if __name__ == "__main__":
    main()