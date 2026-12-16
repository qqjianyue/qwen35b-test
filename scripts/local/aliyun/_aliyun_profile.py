#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
生成「项目内」的 aliyun CLI 配置文件。

为什么需要它
------------
aliyun CLI v3 不认 ALIBABA_CLOUD_ACCESS_KEY_ID / _SECRET 环境变量，
必须有一份 profile 配置文件。而默认位置是 ~/.aliyun/config.json —— 密钥会落到
项目外面、还容易被别的工具读到。

所以这里把 profile 写到项目内 secrets/.aliyun/config.json（已 gitignore），
CLI 调用时统一带 --profile + --config-path。

安全约定
--------
  - 密钥只从 secrets/access-token.env（或 secrets/aliyun.env）读
  - 任何输出都不包含密钥内容，只输出路径和 key 的长度
  - 配置文件按需生成；换密钥后重跑一次即可覆盖

用法：
  python _aliyun_profile.py --region cn-hangzhou
  python _aliyun_profile.py --region cn-hangzhou --check   # 只检查是否已就绪
"""
from __future__ import annotations

import argparse
import json
import os
import stat
import sys


def _read_env_file(path: str) -> dict:
    """解析 KEY=VALUE 形式的 env 文件（忽略注释与空行，去掉可选引号）。"""
    out: dict = {}
    if not os.path.isfile(path):
        return out
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            s = line.strip().rstrip("\r")
            if not s or s.startswith("#") or "=" not in s:
                continue
            k, v = s.split("=", 1)
            v = v.strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            out[k.strip()] = v
    return out


def _looks_like_placeholder(v: str) -> bool:
    if not v:
        return True
    low = v.lower()
    return any(t in v for t in ("你的", "替换", "填你的", "占位")) or \
        low.startswith(("your_", "xxx", "example"))


def load_credentials(root: str) -> tuple:
    """按优先级找 AccessKey：环境变量 > access-token.env > aliyun.env。

    返回 (key_id, key_secret, source_description)
    """
    env_id = os.environ.get("ALIYUN_ACCESS_KEY_ID") or os.environ.get("ALIBABA_CLOUD_ACCESS_KEY_ID") or ""
    env_sec = os.environ.get("ALIYUN_ACCESS_KEY_SECRET") or os.environ.get("ALIBABA_CLOUD_ACCESS_KEY_SECRET") or ""

    for f in (os.path.join(root, "secrets", "access-token.env"),
              os.path.join(root, "secrets", "aliyun.env")):
        d = _read_env_file(f)
        if not d:
            continue
        kid = env_id or d.get("ALIYUN_ACCESS_KEY_ID") or d.get("ALIBABA_CLOUD_ACCESS_KEY_ID") or ""
        ksec = env_sec or d.get("ALIYUN_ACCESS_KEY_SECRET") or d.get("ALIBABA_CLOUD_ACCESS_KEY_SECRET") or ""
        if not _looks_like_placeholder(kid) and not _looks_like_placeholder(ksec):
            src = os.path.basename(f)
            if env_id:
                src += " + 环境变量"
            return kid, ksec, src
    return "", "", ""


def _profile(name: str, key_id: str, key_secret: str, region: str) -> dict:
    return {
        "name": name,
        "mode": "AK",
        "access_key_id": key_id,
        "access_key_secret": key_secret,
        "sts_token": "",
        "ram_role_name": "",
        "ram_role_arn": "",
        "ram_session_name": "",
        "private_key": "",
        "key_pair_name": "",
        "expired_seconds": 0,
        "verified": "",
        "region_id": region,
        "output_format": "json",
        "language": "en",
        "site": "china",
        "retry_timeout": 0,
        "retry_count": 0,
    }


def write_config(out_path: str, profile_name: str, key_id: str, key_secret: str, region: str) -> None:
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    cfg = {
        "current": profile_name,
        "profiles": [
            _profile("default", "", "", ""),
            _profile(profile_name, key_id, key_secret, region),
        ],
        "meta_path": "",
    }
    tmp = out_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(cfg, fh, indent=2, ensure_ascii=False)
    os.replace(tmp, out_path)
    try:                       # POSIX 下收紧权限（Windows 上会失败，忽略）
        os.chmod(out_path, stat.S_IRUSR | stat.S_IWUSR)
    except OSError:
        pass


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=os.path.abspath(
        os.path.join(os.path.dirname(__file__), "..", "..", "..")))
    ap.add_argument("--out", default="")
    ap.add_argument("--profile", default="qwen4")
    ap.add_argument("--region", default="")
    ap.add_argument("--check", action="store_true", help="只检查凭据是否可读，不写文件")
    args = ap.parse_args()

    root = args.root
    out_path = args.out or os.path.join(root, "secrets", ".aliyun", "config.json")

    key_id, key_secret, src = load_credentials(root)
    if not key_id:
        print("NO_CREDENTIALS", file=sys.stderr)
        return 2

    region = args.region
    if not region:
        env = _read_env_file(os.path.join(root, "secrets", "aliyun.env"))
        region = env.get("ALIYUN_REGION") or "cn-hangzhou"

    if args.check:
        print("CRED_OK source=%s keyid_len=%d secret_len=%d region=%s"
              % (src, len(key_id), len(key_secret), region))
        return 0

    write_config(out_path, args.profile, key_id, key_secret, region)
    print("WROTE %s profile=%s region=%s keyid_len=%d" %
          (out_path, args.profile, region, len(key_id)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
