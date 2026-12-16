#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
本机侧 OSS 管理 / 独立核验（依赖 oss2）

为什么核验要在本机做而不是信 ECS 的日志：
  ECS 上的上传脚本说"传完了"不算证据。这里用**桶里的实际对象**去对
  HF 清单：个数、每个对象大小、以及上传时写进 metadata 的 sha256。
  三样都对上，才算这 42.6GB 在 OSS 里是完好的 —— 之后才敢删实例。

子命令：
  create-bucket  --bucket B [--acl private]
  bucket-exists  --bucket B
  verify         --bucket B --prefix P --manifest manifest.json [--region-hint]
  list           --bucket B --prefix P
  delete-bucket  --bucket B --prefix P --yes       # 删前缀下所有对象再删桶

环境变量：ALIYUN_ACCESS_KEY_ID / ALIYUN_ACCESS_KEY_SECRET
"""
from __future__ import annotations

import argparse
import json
import os
import sys

import oss2


def hb(n: float) -> str:
    for u in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024:
            return f"{n:.1f}{u}"
        n /= 1024
    return f"{n:.1f}PB"


def bucket_of(args) -> oss2.Bucket:
    ak = os.environ.get("ALIYUN_ACCESS_KEY_ID")
    sk = os.environ.get("ALIYUN_ACCESS_KEY_SECRET")
    if not ak or not sk:
        sys.exit("✘ 没有 ALIYUN_ACCESS_KEY_ID / SECRET（由 10_stage_to_oss.sh 注入）")
    return oss2.Bucket(oss2.Auth(ak, sk), args.endpoint, args.bucket,
                       connect_timeout=30)


def cmd_create(args) -> int:
    b = bucket_of(args)
    try:
        b.create_bucket(oss2.BUCKET_ACL_PRIVATE)
        print(f"✔ 已创建桶 {args.bucket}（{args.region}，ACL=private）")
    except oss2.exceptions.OssError as e:
        if e.status == 409:            # BucketAlreadyExists
            print(f"✔ 桶已存在，复用 {args.bucket}")
        else:
            print(f"✘ 建桶失败：{e.status} {e.code} {e.message}")
            if e.status == 403:
                print("  → 大概率是当前 AccessKey 没有 oss:PutBucket；"
                      "到 RAM 里挂 AliyunOSSFullAccess 或至少 oss:PutBucket/oss:PutObject")
            return 1
    return 0


def cmd_exists(args) -> int:
    b = bucket_of(args)
    info = b.get_bucket_info()
    try:
        acl = b.get_bucket_acl().acl
    except Exception:
        acl = str(info.acl)
    print(f"✔ {args.bucket} 存在，地域 {info.location}，ACL {acl}")
    return 0


def cmd_list(args) -> int:
    b = bucket_of(args)
    n = total = 0
    for obj in oss2.ObjectIteratorV2(b, prefix=args.prefix):
        n += 1
        total += obj.size
    print(f"{args.prefix} 下 {n} 个对象，共 {hb(total)}")
    return 0


def cmd_verify(args) -> int:
    b = bucket_of(args)
    man = json.load(open(args.manifest, encoding="utf-8"))
    files = man["files"]
    prefix = args.prefix.strip("/")

    remote: dict[str, int] = {}
    for obj in oss2.ObjectIteratorV2(b, prefix=prefix + "/"):
        remote[obj.key] = obj.size

    missing, bad_size, bad_sha, ok, bytes_ok = [], [], [], 0, 0
    for f in files:
        key = f"{prefix}/{f['path']}"
        if key not in remote:
            missing.append(f["path"])
            continue
        if remote[key] != f["size"]:
            bad_size.append(f"{f['path']}（{remote[key]} != {f['size']}）")
            continue
        if f.get("sha256"):
            meta = (b.head_object(key).headers or {}).get("x-oss-meta-sha256")
            if meta != f["sha256"]:
                bad_sha.append(f"{f['path']}（meta {str(meta)[:12]}… != {f['sha256'][:12]}…）")
                continue
        ok += 1
        bytes_ok += f["size"]

    extra = sorted(set(remote) - {f"{prefix}/{f['path']}" for f in files})
    print(f"清单 {len(files)} 个 / 期望 {hb(sum(f['size'] for f in files))}")
    print(f"桶内 前缀下 {len(remote)} 个对象")
    print(f"✔ 通过 {ok} 个，共 {hb(bytes_ok)}")
    for label, arr in (("缺失", missing), ("大小不符", bad_size), ("sha256 不符", bad_sha)):
        if arr:
            print(f"✘ {label} {len(arr)} 个：")
            for x in arr[:10]:
                print(f"    - {x}")
    if extra and not args.allow_extra:
        print(f"✘ 多出 {len(extra)} 个不在清单里的对象（用 --allow-extra 放过）：{extra[:5]}")
        return 1
    return 0 if not (missing or bad_size or bad_sha) else 1


def cmd_delete(args) -> int:
    if not args.yes:
        print("拒绝执行：删桶要显式加 --yes")
        return 2
    b = bucket_of(args)
    n = 0
    for obj in oss2.ObjectIteratorV2(b, prefix=args.prefix):
        b.delete_object(obj.key)
        n += 1
    print(f"已删除 {n} 个对象")
    try:
        b.delete_bucket()
        print(f"✔ 已删除桶 {args.bucket}")
    except oss2.exceptions.OssError as e:
        print(f"✘ 删桶失败：{e.status} {e.code} {e.message}（对象可能还没删干净）")
        return 1
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["create-bucket", "bucket-exists", "verify", "list", "delete-bucket"])
    ap.add_argument("--bucket", required=True)
    ap.add_argument("--prefix", default="")
    ap.add_argument("--manifest")
    ap.add_argument("--endpoint", required=True, help="如 oss-cn-hangzhou.aliyuncs.com")
    ap.add_argument("--region", default="")
    ap.add_argument("--acl", default="private")
    ap.add_argument("--allow-extra", action="store_true")
    ap.add_argument("--yes", action="store_true")
    args = ap.parse_args()
    if args.cmd == "verify" and not args.manifest:
        sys.exit("verify 需要 --manifest")

    fns = {"create-bucket": cmd_create, "bucket-exists": cmd_exists,
           "verify": cmd_verify, "list": cmd_list, "delete-bucket": cmd_delete}
    return fns[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())