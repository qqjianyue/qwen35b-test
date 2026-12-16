#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
阿里云公共镜像查询 —— 按名称模式挑最新的一个。

为什么要查而不是写死 ImageId：
  - 公共镜像 ID **跨地域不通用**（cn-shenzhen 和 cn-guangzhou 不是同一个 ID）
  - 镜像版本会迭代，写死的 ID 过几个月可能下架

阿里云 Ubuntu 镜像命名规则（来自 Ubuntu 镜像发布记录）：
    ubuntu_22_04_x64_100G_with_gpu_driver_and_cuda_alibase_20251229.vhd
                    │       │        │
                    │       │        └─ 版本日期，会变，别硬编码
                    │       └─ 镜像体积，100G → 系统盘要 ≥ 100GiB
                    └─ with_gpu_driver_and_cuda → 带驱动 + CUDA 的版本

用法：
  python _find_image.py --region cn-shenzhen --pattern 'ubuntu_22_04*with_gpu_driver*'
  python _find_image.py --region cn-shenzhen --pattern 'ubuntu_22_04*x64*alibase*.vhd' \\
                         --exclude 'with_gpu_driver'

输出（stdout，JSON）：
  {"found": true, "image_id": "...", "image_name": "...",
   "size": 100, "creation_time": "...", "candidates": [...]}
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import shlex
import subprocess
import sys


def _run_cli(cmd: list) -> str:
    """执行 aliyun CLI。

    先按参数列表直接执行（Windows 上的 aliyun.exe / Linux 上的二进制走这条），
    失败则退回 shell 模式（处理 .bat/.cmd 包装和 POSIX 包装脚本）。
    两种方式都做了正确的参数转义。

    ⚠️ 必须显式指定 encoding='utf-8'：Windows 的默认编码是 GBK，
    而镜像描述里有中文/UTF-8 字节，用默认编码会在 subprocess 的读取线程里
    抛 UnicodeDecodeError，stdout 直接变空 → 看起来像"查不到镜像"。
    """
    try:
        p = subprocess.run(cmd, capture_output=True, text=True,
                           encoding="utf-8", errors="replace")
    except (OSError, FileNotFoundError):
        p = None
    if p is not None:
        if p.returncode == 0:
            return p.stdout
        detail = (p.stderr or p.stdout or "").strip()
    else:
        detail = "aliyun 命令找不到"

    if os.name == "nt":
        cmdline = subprocess.list2cmdline(cmd)
    else:
        cmdline = " ".join(shlex.quote(c) for c in cmd)
    try:
        p2 = subprocess.run(cmdline, shell=True, capture_output=True, text=True,
                            encoding="utf-8", errors="replace")
    except Exception as e:  # noqa: BLE001
        raise RuntimeError(f"{detail}（shell 回退也失败：{e}）")
    if p2.returncode != 0:
        raise RuntimeError((p2.stderr or p2.stdout or detail).strip()[:400])
    return p2.stdout


def _default_cli() -> str:
    """没显式指定 --cli 时，找项目内自带的 .tools/aliyun/aliyun(.exe)，再退 PATH。"""
    env = os.environ.get("ALIYUN_CLI")
    if env and os.path.isfile(env):
        return env
    root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
    for cand in (os.path.join(root, ".tools", "aliyun", "aliyun.exe"),
                 os.path.join(root, ".tools", "aliyun", "aliyun")):
        if os.path.isfile(cand):
            return cand
    return "aliyun"


def run_aliyun(region: str, page: int, page_size: int, owner: str,
               family: str = "", image_id: str = "", cli: str = "",
               profile: str = "", config_path: str = "") -> dict:
    cmd = [cli or _default_cli()]
    if profile:
        cmd += ["--profile", profile]
    if config_path:
        cmd += ["--config-path", config_path]
    cmd += [
        "ecs", "DescribeImages",
        "--RegionId", region,
        "--ImageOwnerAlias", owner,
        "--OSType", "linux",
        "--Architecture", "x86_64",
        "--Status", "Available",
        "--PageSize", str(page_size),
        "--PageNumber", str(page),
    ]
    if image_id:
        cmd += ["--ImageId", image_id]
    elif family:
        cmd += ["--ImageFamily", family]
    return json.loads(_run_cli(cmd))


def collect(region: str, owner: str, max_pages: int,
            family: str = "", image_id: str = "", cli: str = "",
            profile: str = "", config_path: str = "") -> list:
    imgs: list = []
    page = 1
    while page <= max_pages:
        try:
            d = run_aliyun(region, page, 100, owner, family, image_id, cli,
                           profile, config_path)
        except Exception:
            break
        batch = (d.get("Images") or {}).get("Image") or []
        if not batch:
            break
        imgs.extend(batch)
        total = d.get("TotalCount") or 0
        if len(imgs) >= total:
            break
        page += 1
    return imgs


def pick(imgs: list, pattern: str, exclude: str) -> list:
    out = []
    for im in imgs:
        name = im.get("ImageName") or ""
        if not fnmatch.fnmatch(name, pattern):
            continue
        if exclude and re.search(exclude, name):
            continue
        if im.get("Status") not in (None, "", "Available"):
            continue
        out.append(im)
    # CreationTime 是 ISO8601 UTC，字典序即时间序
    out.sort(key=lambda x: x.get("CreationTime") or "")
    return out


def main() -> int:
    # Windows 控制台默认 GBK，输出含中文的 JSON 会抛 UnicodeEncodeError
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8")
        except Exception:  # noqa: BLE001
            pass
    ap = argparse.ArgumentParser()
    ap.add_argument("--region", required=True)
    ap.add_argument("--pattern", default="", help="镜像名 glob，如 ubuntu_22_04*with_gpu_driver*")
    ap.add_argument("--family", default="", help="镜像族系名（与 --pattern 二选一），如 ubuntu_22_64_lts")
    ap.add_argument("--image-id", default="", help="按 ImageId 精确查（拿镜像体积用）")
    ap.add_argument("--exclude", default="", help="要排除的镜像名正则")
    ap.add_argument("--owner", default="system", help="ImageOwnerAlias，默认 system（公共镜像）")
    ap.add_argument("--cli", default="", help="aliyun CLI 路径（默认找项目内 .tools/aliyun/aliyun.exe）")
    ap.add_argument("--profile", default="", help="aliyun CLI profile 名")
    ap.add_argument("--config-path", default="", help="aliyun CLI 配置文件路径（项目内 profile）")
    ap.add_argument("--max-pages", type=int, default=10)
    ap.add_argument("--list", action="store_true", help="输出所有候选，不只最新一个")
    args = ap.parse_args()

    try:
        imgs = collect(args.region, args.owner, args.max_pages, args.family,
                       args.image_id, args.cli, args.profile, args.config_path)
    except Exception as e:
        print(json.dumps({"found": False, "error": str(e)}, ensure_ascii=False))
        return 1

    if args.image_id:
        cands = imgs
    elif args.pattern:
        cands = pick(imgs, args.pattern, args.exclude)
    else:
        cands = [im for im in imgs if im.get("Status") in (None, "", "Available")]
    slim = [{
        "image_id": c.get("ImageId"),
        "image_name": c.get("ImageName"),
        "size": c.get("Size"),
        "creation_time": c.get("CreationTime"),
        "os_name": c.get("OSName"),
    } for c in cands]

    if not cands:
        print(json.dumps({
            "found": False,
            "scanned": len(imgs),
            "pattern": args.pattern,
            "candidates": [],
        }, ensure_ascii=False))
        return 0

    best = dict(slim[-1])          # 拷贝：直接改 slim[-1] 会和 candidates 形成自引用
    best["found"] = True
    best["scanned"] = len(imgs)
    best["pattern"] = args.pattern
    best["candidates"] = slim if args.list else slim[-3:]
    print(json.dumps(best, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
