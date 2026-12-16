#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Qwen4-35B-A3B 测评 · 三臂对比汇总（纯标准库）

扫描 results/ 下的评测与压测 JSON，按「臂」（tag）归组，输出一份 Markdown 对比报告。

臂的含义：
  fp8     自建 · FP8 权重（高精度参照）
  awq4    自建 · AWQ INT4 权重（4bit 量化）
  official 官方百炼 API（qwen4-35b-a3b）

用法：
  python scripts/eval/make_report.py --results results --out results/REPORT.md

目录约定（都能被识别）：
  results/round_fp8_fair/eval_fp8_*.json      ← 服务器端跑，tag 写在 JSON 里
  results/round_awq4_fair/eval_awq4_*.json
  results/official/eval_official_*.json        ← 本地跑官方臂
  results/round_awq4_fair/bench_*.json         ← 压测数据

tag 优先取 JSON 里的 "tag" 字段；没有就按路径里的 round_<tag>_<mode> 推断。
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import time
from pathlib import Path

# 臂的展示顺序与中文名
ARM_ORDER = ["fp8", "awq4", "official"]
ARM_LABELS = {
    "fp8": "自建-FP8权重",
    "awq4": "自建-AWQ INT4权重",
    "official": "官方百炼API",
}
ARM_WEIGHTS = {
    "fp8": "FP8（官方）",
    "awq4": "INT4 / W4A16 ASYM",
    "official": "服务端 FP8/BF16",
}
MODE_LABELS = {"fair": "公平对比档", "capacity": "容量上限档"}
MODE_ORDER = ["fair", "capacity"]

ROUND_DIR_RE = re.compile(r"^round_(?P<tag>.+?)_(?P<mode>fair|capacity)$")


# ------------------------------------------------------------------ 工具
def arm_label(tag: str) -> str:
    return ARM_LABELS.get(tag, tag)


def sort_key(tag: str) -> tuple:
    if tag in ARM_ORDER:
        return (ARM_ORDER.index(tag), "")
    return (len(ARM_ORDER), tag)


def fmt(v, nd: int = 3, dash: str = "—") -> str:
    if v is None:
        return dash
    if isinstance(v, float):
        return f"{v:.{nd}f}"
    return str(v)


def path_meta(p: Path) -> tuple[str, str]:
    """从路径推断 (tag, mode)。找不到返回 ("", "")。"""
    for part in reversed(p.parts):
        m = ROUND_DIR_RE.match(part)
        if m:
            return m.group("tag"), m.group("mode")
        if part in ("official", "fp8", "awq4"):
            return part, ""
    return "", ""


def load_json(p: Path) -> dict | None:
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return None


# ------------------------------------------------------------------ 收集
def collect(results_dir: Path) -> tuple[list[dict], list[dict]]:
    evals: list[dict] = []
    benches: list[dict] = []

    for p in sorted(results_dir.rglob("eval_*.json")):
        data = load_json(p)
        if not data:
            continue
        ptag, pmode = path_meta(p)
        tag = data.get("tag") or ptag or "untagged"
        evals.append({
            "tag": tag,
            "mode": pmode,
            "path": p,
            "timestamp": data.get("timestamp", ""),
            "suite": data.get("suite", ""),
            "sampling": data.get("sampling", {}),
            "summary": data.get("summary", {}),
            "results": data.get("results", {}),
        })

    for p in sorted(results_dir.rglob("bench_*.json")):
        data = load_json(p)
        if not data:
            continue
        ptag, pmode = path_meta(p)
        tag = data.get("tag") or ptag or "untagged"
        benches.append({
            "tag": tag,
            "mode": pmode,
            "path": p,
            "timestamp": data.get("timestamp", ""),
            "rows": data.get("rows", []),
            "input_tokens": data.get("input_tokens"),
            "output_tokens": data.get("output_tokens"),
            "num_prompts": data.get("num_prompts"),
        })

    return evals, benches


# ------------------------------------------------------------------ 报告
def build_report(evals: list[dict], benches: list[dict], results_dir: Path) -> str:
    md: list[str] = []
    now = time.strftime("%Y-%m-%d %H:%M:%S")

    md.append("# Qwen4-35B-A3B 三臂对比报告")
    md.append("")
    md.append(f"生成时间：{now}　数据目录：`{results_dir}`")
    md.append("")
    md.append("> 臂的定义：**自建-FP8权重** / **自建-AWQ INT4权重** / **官方百炼API**。")
    md.append("> 速度对比只在**公平对比档**（两轮 max-model-len / max-num-seqs / gpu-memory-utilization 完全一致）内有效。")

    # ---------------------------------------------------------- 一览
    md += ["", "## 1. 一览", "",
           "| 臂 | 权重档 | 评测通过率 | 平均耗时(s) | TTFT均值 c=1 (s) | TPOT c=1 (s) | 吞吐 c=1 (tok/s) |",
           "|---|---|---|---|---|---|---|"]

    ev_by_tag: dict[str, dict] = {}
    for e in evals:
        ev_by_tag.setdefault(e["tag"], e)

    # 压测按 (tag, mode) 分组
    bench_by: dict[tuple, dict] = {}
    for b in benches:
        bench_by.setdefault((b["tag"], b["mode"]), b)

    def bench_row(tag: str, mode: str, conc: int) -> dict | None:
        b = bench_by.get((tag, mode))
        if not b:
            return None
        for r in b["rows"]:
            if r.get("concurrency") == conc:
                return r
        return None

    tags = sorted(set(list(ev_by_tag.keys()) + [t for t, _m in bench_by]), key=sort_key)
    for tag in tags:
        ev = ev_by_tag.get(tag)
        s = None
        if ev and ev["summary"]:
            s = list(ev["summary"].values())[0]
        b1 = bench_row(tag, "fair", 1) or bench_row(tag, "", 1)
        md.append(
            f"| {arm_label(tag)} | {ARM_WEIGHTS.get(tag, '—')} | "
            f"{fmt(s['pass_rate'] * 100, 0) + '%' if s else '—'} | "
            f"{fmt(s['elapsed_mean'], 2) if s else '—'} | "
            f"{fmt(b1['ttft_mean'], 3) if b1 else '—'} | "
            f"{fmt(b1['tpot_mean'], 4) if b1 else '—'} | "
            f"{fmt(b1['throughput_tok_s'], 1) if b1 else '—'} |"
        )

    # ---------------------------------------------------------- 质量
    md += ["", "## 2. 质量对比（同一套题库、同一组采样参数）", ""]
    if ev_by_tag:
        md += ["| 臂 | 通过 | 总数 | 通过率 | 平均耗时(s) | 最慢(s) | 题库 | 时间戳 |",
               "|---|---|---|---|---|---|---|---|"]
        for tag in tags:
            ev = ev_by_tag.get(tag)
            if not ev:
                continue
            for name, s in ev["summary"].items():
                md.append(
                    f"| {arm_label(tag)}（{name}） | {s['passed']} | {s['total']} | "
                    f"{s['pass_rate'] * 100:.0f}% | {fmt(s['elapsed_mean'], 2)} | "
                    f"{fmt(s['elapsed_max'], 2)} | `{Path(ev['suite']).name}` | {ev['timestamp']} |"
                )
    else:
        md.append("_没找到 eval_*.json。_")

    # ---------------------------------------------------------- 速度
    md += ["", "## 3. 速度对比", ""]
    modes = sorted({m for _t, m in bench_by if m},
                   key=lambda m: MODE_ORDER.index(m) if m in MODE_ORDER else len(MODE_ORDER))
    if not bench_by:
        md.append("_没找到 bench_*.json。_")
    for mode in modes:
        md += [f"### 3.{modes.index(mode) + 1} {MODE_LABELS.get(mode, mode or '未标注模式')}", ""]
        in_mode = sorted([t for t, m in bench_by if m == mode], key=sort_key)
        if mode == "fair":
            md.append("> 公平对比档：各臂的 max-model-len / max-num-seqs / gpu-memory-utilization 完全一致，"
                      "**数字可直接相减**，差值即纯量化影响。")
        else:
            md.append("> 容量上限档：各臂参数不同（FP8 16K/8/0.95 vs AWQ 32K/32/0.90），"
                      "**数字不可直接相减**，只看各臂自己的上限。")
        md.append("")
        concs = sorted({r.get("concurrency") for t in in_mode for r in bench_by[(t, mode)]["rows"]})
        md += ["| 并发 | 臂 | 成功/请求 | TTFT均值(s) | TTFT p50 | TTFT p95 | TPOT(s/tok) | 吞吐(tok/s) | 墙钟(s) |",
               "|---|---|---|---|---|---|---|---|---|"]
        for c in concs:
            for tag in in_mode:
                r = bench_row(tag, mode, c)
                if not r:
                    continue
                md.append(
                    f"| {c} | {arm_label(tag)} | {r.get('ok')}/{r.get('requests')} | "
                    f"{fmt(r.get('ttft_mean'))} | {fmt(r.get('ttft_p50'))} | {fmt(r.get('ttft_p95'))} | "
                    f"{fmt(r.get('tpot_mean'), 4)} | {fmt(r.get('throughput_tok_s'), 1)} | "
                    f"{fmt(r.get('wall_seconds'), 2)} |"
                )

    # ---------------------------------------------------------- 逐题
    md += ["## 4. 逐题通过矩阵", ""]
    item_ids: list[str] = []
    cell: dict[tuple, str] = {}
    for tag in tags:
        ev = ev_by_tag.get(tag)
        if not ev or not ev["results"]:
            continue
        for endpoint, per_item in ev["results"].items():
            for iid, r in per_item.items():
                if iid not in item_ids:
                    item_ids.append(iid)
                cell[(tag, iid)] = "✔" if r.get("passed") else "✘"
    if item_ids:
        md += ["| 题号 | " + " | ".join(arm_label(t) for t in tags if t in ev_by_tag) + " |",
               "|---|" + "---|" * len([t for t in tags if t in ev_by_tag])]
        for iid in item_ids:
            cells = [cell.get((t, iid), "—") for t in tags if t in ev_by_tag]
            md.append(f"| {iid} | " + " | ".join(cells) + " |")
    else:
        md.append("_没找到逐题数据。_")

    # ---------------------------------------------------------- 判读
    md += ["", "## 5. 判读提示", "",
           "1. **量化损失** = 自建-AWQ INT4 通过率 − 自建-FP8 通过率（同档位、同一题库、同一采样参数）。",
           "2. **与官方差距** = 自建-XXX 通过率 − 官方百炼 通过率；差距大先查是不是提示词/采样参数没对齐，而不是直接归因于量化。",
           "3. **速度差** 只能看公平对比档；容量上限档两轮参数不同（FP8 16K/8/0.95 vs AWQ 32K/32/0.90），数字不可直接相减。",
           "4. **思考链措辞不同不算失败**，只看最终答案、工具调用成功率与耗时。",
           "5. 报告数字要配 `01_verify_env.sh` 的功耗上限与 PCIe 链路宽度，否则不可复现。",
           ""]
    return "\n".join(md)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--results", default="results", help="结果根目录（递归扫描）")
    ap.add_argument("--out", default="", help="输出 Markdown 路径，默认 <results>/REPORT.md")
    args = ap.parse_args()

    results_dir = Path(args.results)
    if not results_dir.exists():
        print(f"❌ 结果目录不存在：{results_dir}")
        print("   先把服务器上的产出 rsync 回来，或在本地跑官方臂：")
        print("   python scripts/eval/run_eval.py --config secrets/endpoints.env --only bailian --tag official --outdir results/official")
        return 2

    evals, benches = collect(results_dir)
    if not evals and not benches:
        print(f"⚠️  {results_dir} 下没找到 eval_*.json / bench_*.json")
        return 2

    report = build_report(evals, benches, results_dir)

    out_path = Path(args.out) if args.out else results_dir / "REPORT.md"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(report, encoding="utf-8")

    tags = sorted({e["tag"] for e in evals} | {b["tag"] for b in benches}, key=sort_key)
    print(f"\n共 {len(evals)} 份评测、{len(benches)} 份压测；臂：{', '.join(tags)}")
    print(f"报告已写入：{out_path}")
    print("\n下一步：把官方臂也跑一份（本地执行，需要百炼 API Key）")
    print("  python scripts/eval/run_eval.py --config secrets/endpoints.env --only bailian --tag official --outdir results/official")
    return 0


if __name__ == "__main__":
    sys.exit(main())
