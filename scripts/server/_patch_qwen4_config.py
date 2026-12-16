#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Qwen4 权重 config.json 架构名改名（Qwen4Moe → Qwen4Exp）

为什么必须改（2026-12-12 实测）：
  检查点（官方 Qwen/Qwen4-35B-A3B-FP8、ModelScope 与 HF 都是）里写的是
      architectures = ["Qwen4MoeForConditionalGeneration"]
      model_type    = "qwen4_moe"
      text_config.model_type = "qwen4_moe_text"
  而当前生态（transformers 5.17 / vLLM 0.31+）里，这个模型族已经改名成 "Qwen4Exp"：
      transformers: 只有 qwen4_exp / qwen4_exp_text / qwen4_exp_vision
      vLLM:         只注册 Qwen4ExpForCausalLM / Qwen4ExpForConditionalGeneration / Qwen4ExpMTP
  不改的后果：
      transformers: ValueError "checkpoint ... has model type `qwen4_moe`
                            but Transformers does not recognize this architecture"
      vLLM:         The model architecture Qwen4MoeForConditionalGeneration is not supported
  改完（实测）：
      transformers 正常读出 Qwen4ExpConfig + Qwen4ExpTextConfig，
      text_config.ple_layer_ids=[2] 完整保留
      vLLM 的 Qwen4ExpForConditionalGenerationConfig.verify_and_update_config
      正好处理 ple_layer_ids（PLE n-gram 就是 Qwen4-35B-A3B 的标志）

安全性：只改「架构/模型类型」这几个字符串，不碰任何权重、超参、量化配置。
      原始 config.json 备份为 config.json.orig。

用法：
  python3 scripts/server/_patch_qwen4_config.py /data/models/Qwen4-35B-A3B-FP8
  python3 scripts/server/_patch_qwen4_config.py <dir> --dry-run
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import sys

# 旧名 → 新名
ARCH_MAP = {
    "Qwen4MoeForConditionalGeneration": "Qwen4ExpForConditionalGeneration",
    "Qwen4MoeForCausalLM": "Qwen4ExpForCausalLM",
    "Qwen4MoeMTP": "Qwen4ExpMTP",
}
MODEL_TYPE_MAP = {
    "qwen4_moe": "qwen4_exp",
    "qwen4_moe_text": "qwen4_exp_text",
    "qwen4_moe_vision": "qwen4_exp_vision",
}


def patch_obj(obj: dict, changes: list[tuple[str, str, str]]) -> dict:
    """就地改 architectures / model_type，记录变化"""
    if isinstance(obj.get("architectures"), list):
        new = []
        for a in obj["architectures"]:
            if a in ARCH_MAP:
                changes.append(("architectures", a, ARCH_MAP[a]))
                new.append(ARCH_MAP[a])
            else:
                new.append(a)
        obj["architectures"] = new
    mt = obj.get("model_type")
    if isinstance(mt, str) and mt in MODEL_TYPE_MAP:
        changes.append(("model_type", mt, MODEL_TYPE_MAP[mt]))
        obj["model_type"] = MODEL_TYPE_MAP[mt]
    return obj


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("model_dir", help="模型目录（含 config.json）")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    cfg_path = os.path.join(args.model_dir, "config.json")
    if not os.path.isfile(cfg_path):
        print(f"✘ 找不到 {cfg_path}")
        return 1

    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)

    changes: list[tuple[str, str, str]] = []
    patch_obj(cfg, changes)
    for key in ("text_config", "vision_config"):
        sub = cfg.get(key)
        if isinstance(sub, dict):
            patch_obj(sub, changes)

    if not changes:
        print(f"  ✔ config.json 已是新架构名，无需改动（{cfg_path}）")
        return 0

    print(f"  → 需要改 {len(changes)} 处：")
    for field, old, new in changes:
        print(f"      {field}: {old} → {new}")

    if args.dry_run:
        return 0

    bak = cfg_path + ".orig"
    if not os.path.exists(bak):
        shutil.copy2(cfg_path, bak)
        print(f"  → 原始 config 备份到 {bak}")

    tmp = cfg_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
    os.replace(tmp, cfg_path)
    print(f"  ✔ 已改写 {cfg_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
