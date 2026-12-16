#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
把本地目录按 HF 清单上传到 OSS（在临时 ECS 上跑，走内网 endpoint）

为什么自己写而不是直接 `ossutil cp -r`：
  - 要按 manifest 里的 sha256 写进 object metadata，落地后能被**离线独立核对**；
  - 要"已存在且 sha256 一致就跳过"，这样实例被抢占/重跑都不会重复上传 42GB；
  - 走内网 endpoint（*.aliyuncs.com 换成 *-internal.aliyuncs.com）上传不花公网流量。

依赖：oss2（pip install -i https://mirrors.aliyun.com/pypi/simple/ oss2）
用法：
  python3 _oss_upload.py --src /data/models/Qwen4-35B-A3B-AWQ-INT4 \
      --bucket qwen4-stage-xxx --prefix models/Qwen4-35B-A3B-AWQ-INT4 \
      --manifest /root/manifest.json \
      --endpoint oss-cn-hangzhou-internal.aliyuncs.com --threads 4
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

import oss2

_lock = threading.Lock()
_done = 0
_total = 0
_uploaded = 0
_skipped = 0
_errors: list[str] = []
_t0 = time.time()


def hb(n: float) -> str:
    for u in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024:
            return f"{n:.1f}{u}"
        n /= 1024
    return f"{n:.1f}PB"


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True)
    ap.add_argument("--bucket", required=True)
    ap.add_argument("--prefix", required=True)
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--endpoint", required=True)
    ap.add_argument("--threads", type=int, default=4, help="同时上传几个文件")
    ap.add_argument("--part-size-mb", type=int, default=16)
    ap.add_argument("--store-dir", default="/root/.oss-store")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    ak = os.environ.get("OSS_AK") or os.environ.get("ALIYUN_ACCESS_KEY_ID")
    sk = os.environ.get("OSS_SK") or os.environ.get("ALIYUN_ACCESS_KEY_SECRET")
    if not ak or not sk:
        log("✘ 没有 OSS_AK / OSS_SK 环境变量")
        return 2

    with open(args.manifest, "r", encoding="utf-8") as fh:
        man = json.load(fh)
    files = man.get("files") or []
    if not files:
        log("✘ manifest 里没有文件")
        return 2

    global _total
    _total = sum(f["size"] for f in files)
    log(f"{args.bucket}/{args.prefix}  ←  {args.src}")
    log(f"清单 {len(files)} 个文件 / {hb(_total)}，内网 endpoint {args.endpoint}")

    auth = oss2.Auth(ak, sk)
    bucket = oss2.Bucket(auth, args.endpoint, args.bucket,
                         connect_timeout=30)
    os.makedirs(args.store_dir, exist_ok=True)
    prefix = args.prefix.strip("/")
    part_size = args.part_size_mb << 20

    def up(f: dict) -> None:
        global _done, _uploaded, _skipped
        rel, size, sha = f["path"], f["size"], f.get("sha256")
        path = os.path.join(args.src, *rel.split("/"))
        key = f"{prefix}/{rel}"
        if not os.path.exists(path):
            with _lock:
                _errors.append(f"{rel}: 本地缺失")
            return
        got = os.path.getsize(path)
        if got != size:
            with _lock:
                _errors.append(f"{rel}: 本地大小 {got} != {size}")
            return
        # 已上传且 sha256 对得上 → 跳过（重跑便宜）
        try:
            head = bucket.head_object(key)
            remote_sha = (head.headers or {}).get("x-oss-meta-sha256")
            if head.content_length == size and (not sha or remote_sha == sha):
                with _lock:
                    _skipped += 1
                    _done += size
                log(f"  跳过（OSS 已有）{rel}")
                return
        except oss2.exceptions.NoSuchKey:
            pass
        except oss2.exceptions.OssError as e:
            if e.status != 404:
                with _lock:
                    _errors.append(f"{rel}: HEAD 失败 {e}")
                return
        if args.dry_run:
            log(f"  [dry-run] 会上传 {rel}（{hb(size)}）")
            return

        headers = {}
        if sha:
            headers["x-oss-meta-sha256"] = sha
        t = time.time()
        oss2.resumable_upload(
            bucket, key, path,
            store=oss2.ResumableStore(root=args.store_dir),
            headers=headers,
            multipart_threshold=100 << 20,
            part_size=part_size,
            num_threads=4,
        )
        n = bucket.head_object(key).content_length
        if n != size:
            with _lock:
                _errors.append(f"{rel}: 上传后大小 {n} != {size}")
            return
        with _lock:
            _uploaded += 1
            _done += size
        log(f"  ✔ {rel}（{hb(size)}，{time.time() - t:.0f}s）")

    with ThreadPoolExecutor(max_workers=args.threads) as ex:
        list(ex.map(up, files))

    log(f"上传结束：新传 {_uploaded} 个，跳过 {_skipped} 个，"
        f"共 {hb(_done)}，用时 {(time.time() - _t0) / 60:.1f} 分钟")
    if _errors:
        log(f"✘ {len(_errors)} 个问题：")
        for e in _errors[:10]:
            log(f"    - {e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())