#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
通用直连下载器（ModelScope / HuggingFace 镜像）

为什么要自己写（2026-12-12 实测）：
  `python -m modelscope download` 在国内机器上会把文件请求转给
  huggingface_hub（.cache/huggingface/download/*.incomplete 就是证据），
  而 HF_ENDPOINT=hf-mirror.com 对**没有缓存过的大文件会 302 回源
  huggingface.co** —— 从国内拉就是龟速/超时。
  实测（同一台机器、同一根 100Mbps 网线）：
      modelscope CLI          → 落盘 2.1 MB/s（网卡却被回源请求打满）
      ModelScope CDN 直链     → 11.0 MB/s
      ModelScope API 直链     →  8.7 MB/s
  所以这里直接拿 CDN 直链自己拉：
      ModelScope : {base}/models/{repo}/resolve/{rev}/{file}
      HF 镜像    : {base}/{repo}/resolve/{rev}/{file}

特性：
  - 多线程并发（默认 8），单文件支持 Range 断点续传
  - 已存在且大小一致的文件直接跳过（幂等，可重复跑）
  - 失败自动重试（指数退避）
  - HF 源带 LFS sha256 → 可以做**逐文件哈希校验**
  - --verify：只校验本地文件完整性（大小 / sha256 / safetensors 头），不下载
  - 纯标准库，不需要 requests

⚠ 续传语义（2026-12-12 修复的静默损坏 bug）：
  旧版在网络异常时把未写完的 `.part` 直接改名成正式文件，下一轮又从
  「正式文件大小」处续传，于是最终文件 **大小正确、开头缺一段字节**，
  而 safetensors 只有在真正读取张量时才会发现，数据却是坏的。
  现在的约定：
    * `.part` 是**唯一**的续传状态；
    * 正式文件只允许存放"大小与期望一致"的完整文件；
    * 正式文件大小对不上 = 脏数据，一律丢弃重来（绝不拿它当续传前缀）；
    * 每次落地前校验大小，落地后用 --verify 复验。

用法：
  python3 _direct_download.py --provider ms --repo Qwen/Qwen4-35B-A3B-FP8 \
      --local-dir /data/models/Qwen4-35B-A3B-FP8 [--revision master] [--workers 8]
  python3 _direct_download.py --provider hf --base-url https://hf-mirror.com \
      --repo Brian6145/Qwen4-35B-A3B-AWQ-INT4 --local-dir /data/models/... 
  python3 _direct_download.py ... --verify [--deep]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import struct
import sys
import threading
import time
import urllib.error
import urllib.request

UA = "qwen4-eval-downloader/1.0"

_lock = threading.Lock()
_done_bytes = 0
_net_bytes = 0          # 本次运行实际新下载的字节（算速率用）
_total_bytes = 0
_start = time.time()
_errors: list[str] = []


# ======================================================================
# 源适配层
# ======================================================================
class Source:
    """一个下载源：负责列清单 + 拼直链。"""

    name = "base"
    default_base = ""

    def __init__(self, base: str, repo: str, revision: str):
        self.base = base.rstrip("/")
        self.repo = repo
        self.revision = revision

    def list_files(self) -> list[dict]:
        raise NotImplementedError

    def file_url(self, path: str) -> str:
        raise NotImplementedError


class ModelScopeSource(Source):
    name = "ms"
    default_base = "https://www.modelscope.cn"

    def list_files(self) -> list[dict]:
        url = f"{self.base}/api/v1/models/{self.repo}/repo/files?Revision={self.revision}"
        req = urllib.request.Request(url, headers={"User-Agent": UA})
        with urllib.request.urlopen(req, timeout=60) as r:
            data = json.loads(r.read().decode("utf-8"))
        out = []
        for f in data.get("Data", {}).get("Files", []):
            path = f.get("Path") or ""
            size = f.get("Size") or 0
            if f.get("Type") == "blob" and path and size > 0:
                out.append({"path": path, "size": size, "sha256": None})
        return out

    def file_url(self, path: str) -> str:
        return f"{self.base}/models/{self.repo}/resolve/{self.revision}/{path}"


class HFSource(Source):
    """HuggingFace（默认走 hf-mirror.com 镜像）。

    tree API：{base}/api/models/{repo}/tree/{rev}?recursive=1
    大文件（LFS）会带 lfs.oid —— 那就是内容的 sha256，可以逐文件哈希校验。
    """
    name = "hf"
    default_base = "https://hf-mirror.com"

    def list_files(self) -> list[dict]:
        url = f"{self.base}/api/models/{self.repo}/tree/{self.revision}?recursive=1"
        req = urllib.request.Request(url, headers={"User-Agent": UA})
        with urllib.request.urlopen(req, timeout=90) as r:
            items = json.loads(r.read().decode("utf-8"))
        out = []
        for it in items:
            if it.get("type") != "file":
                continue
            path = it.get("path") or ""
            size = it.get("size") or 0
            if not path or not size:
                continue
            lfs = it.get("lfs") or {}
            sha = lfs.get("oid") if lfs.get("size") == size else None
            out.append({"path": path, "size": size, "sha256": sha})
        return out

    def file_url(self, path: str) -> str:
        return f"{self.base}/{self.repo}/resolve/{self.revision}/{path}"


SOURCES = {"ms": ModelScopeSource, "hf": HFSource}


# ======================================================================
# 工具
# ======================================================================
def human(n: float) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024:
            return f"{n:.1f}{unit}"
        n /= 1024
    return f"{n:.1f}PB"


def log(msg: str) -> None:
    with _lock:
        print(f"[dl] {msg}", flush=True)


def _size_of(p: str) -> int:
    try:
        return os.path.getsize(p)
    except OSError:
        return 0


def _rm(path: str) -> None:
    try:
        os.remove(path)
    except OSError:
        pass


def _head(path: str, n: int) -> bytes:
    try:
        with open(path, "rb") as f:
            return f.read(n)
    except OSError:
        return b""


def sha256_of(path: str, chunk: int = 1 << 22) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(chunk)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def _probe(url: str, start: int, length: int) -> bytes:
    """向源站要一小段 [start, start+length)，用来核对本地片段是否对位。

    对上了 → 本地这段确实来自文件的对应偏移；对不上 → 本地这段是脏数据。
    """
    req = urllib.request.Request(url, headers={
        "User-Agent": UA, "Range": f"bytes={start}-{start + length - 1}"})
    with urllib.request.urlopen(req, timeout=60) as r:
        if r.status == 206:
            return r.read()[:length]
        data = r.read()          # 服务端忽略了 Range，返回的是整份
    return data[start:start + length]


def _heal_legacy_split(dest: str, tmp: str, url: str) -> bool:
    """修旧版 bug 留下的现场：dest 是真前缀 [0,X)，tmp 却从偏移 X 才开始。

    两段各自向源站核对，都对得上才拼成一段真前缀；否则返回 False（调用方丢弃重下）。
    """
    d = _size_of(dest)
    p = _size_of(tmp)
    if d <= 0 or p <= 0:
        return False
    try:
        if _probe(url, 0, min(64, d)) != _head(dest, min(64, d)):
            return False
        if _probe(url, d, min(64, p)) != _head(tmp, min(64, p)):
            return False
    except Exception:
        return False
    with open(dest, "rb") as fd:
        head = fd.read()
    with open(tmp, "rb") as ft:
        tail = ft.read()
    with open(tmp, "wb") as f:
        f.write(head)
        f.write(tail)
    _rm(dest)
    return True


def existing_bytes(local_dir: str, files: list[dict]) -> int:
    """已经落盘的字节数（完整文件 + 断点片段），用于让进度百分比跨次重启正确。"""
    total = 0
    for f in files:
        dest = os.path.join(local_dir, f["path"])
        tmp = dest + ".part"
        if _size_of(dest) == f["size"]:
            total += f["size"]
        else:
            total += min(_size_of(tmp), f["size"])
    return total


# ======================================================================
# 下载
# ======================================================================
def download_one(src: Source, path: str, size: int, local_dir: str,
                 retries: int = 4) -> bool:
    global _done_bytes, _net_bytes
    dest = os.path.join(local_dir, path)
    d = os.path.dirname(dest)
    if d:
        os.makedirs(d, exist_ok=True)
    url = src.file_url(path)
    tmp = dest + ".part"

    # 1) 完整文件直接跳过（幂等）
    if _size_of(dest) == size:
        with _lock:
            _done_bytes += size
        return True

    # 2) 整理磁盘上的残留状态
    have = _size_of(tmp)
    if os.path.exists(dest):
        if have > 0 and _heal_legacy_split(dest, tmp, url):
            # 旧版现场已拼成真前缀，继续用
            have = _size_of(tmp)
        else:
            # 正式文件大小对不上 = 脏数据，绝不能拿它当续传前缀
            _rm(dest)
            if have > 0:
                # tmp 也可能是错位的片段，核对它确实来自偏移 0
                try:
                    aligned = _probe(url, 0, min(64, have)) == _head(tmp, min(64, have))
                except Exception:
                    aligned = False
                if not aligned:
                    _rm(tmp)
                    have = 0
    if have > size:
        _rm(tmp)
        have = 0

    for attempt in range(1, retries + 1):
        try:
            start = have
            headers = {"User-Agent": UA}
            if start:
                headers["Range"] = f"bytes={start}-"
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=120) as r:
                if start and r.status != 206:
                    # 服务端忽略了 Range，只能整份重下
                    start = 0
                    have = 0
                mode = "ab" if start else "wb"
                written = 0
                with open(tmp, mode) as f:
                    while True:
                        chunk = r.read(1024 * 1024)
                        if not chunk:
                            break
                        f.write(chunk)
                        written += len(chunk)
                        with _lock:
                            _done_bytes += len(chunk)
                            _net_bytes += len(chunk)
                have = start + written
            if have != size:
                raise IOError(f"下载不完整：{have}/{size} 字节")
            os.replace(tmp, dest)
            return True
        except Exception as e:
            # 关键：不要把不完整的 .part 改名成正式文件 —— 那会丢掉前缀。
            # 续传状态就地保留在 .part 里，下一轮从它继续。
            have = _size_of(tmp)
            if attempt == retries:
                log(f"✘ {path} 失败：{type(e).__name__} {str(e)[:120]}")
                with _lock:
                    _errors.append(path)
                return False
            wait = 3 * attempt
            log(f"  重试 {attempt}/{retries} {path}（{type(e).__name__}），{wait}s 后再试")
            time.sleep(wait)
    return False


def safetensors_header_ok(path: str) -> tuple[bool, str]:
    """校验 safetensors 头：8 字节长度 + JSON + 最大 data offset == 文件大小。"""
    try:
        sz = _size_of(path)
        with open(path, "rb") as f:
            n = struct.unpack("<Q", f.read(8))[0]
            if n <= 0 or n + 8 > sz:
                return False, f"头长度 {n} 与文件大小 {sz} 不匹配"
            hdr = json.loads(f.read(n).decode("utf-8"))
        end = 0
        for k, v in hdr.items():
            if k == "__metadata__":
                continue
            end = max(end, v["data_offsets"][1])
        if 8 + n + end != sz:
            return False, f"数据区长度不符（按头算是 {8 + n + end}，实际 {sz}）"
        return True, f"{len(hdr) - (1 if '__metadata__' in hdr else 0)} 个张量"
    except Exception as e:
        return False, f"{type(e).__name__}: {e}"


def deep_check(dest: str, size: int, src: Source, rel_path: str) -> tuple[bool, str]:
    """比对本地文件的首尾字节与源站，能抓到"大小对但开头缺字节"的坏文件。"""
    url = src.file_url(rel_path)
    try:
        n = min(4096, size)
        want_head = _probe(url, 0, n)
        got_head = _head(dest, n)
        if want_head != got_head:
            return False, "开头字节与源站不一致（疑似续传偏移错位）"
        if size > n:
            want_tail = _probe(url, size - n, n)
            with open(dest, "rb") as f:
                f.seek(size - n)
                got_tail = f.read(n)
            if want_tail != got_tail:
                return False, "结尾字节与源站不一致"
    except Exception as e:
        return False, f"深度校验失败：{type(e).__name__} {e}"
    return True, "ok"


def verify(local_dir: str, files: list[dict], src: Source | None = None,
           deep: bool = False, hash_check: bool = False) -> int:
    """只校验本地文件，不下载。返回有问题的文件数。"""
    bad: list[str] = []
    for f in sorted(files, key=lambda x: x["path"]):
        dest = os.path.join(local_dir, f["path"])
        have = _size_of(dest)
        if have == 0:
            bad.append(f"{f['path']}：缺失（期望 {human(f['size'])}）")
            continue
        if have != f["size"]:
            bad.append(f"{f['path']}：大小 {human(have)} != 期望 {human(f['size'])}")
            continue
        if f["path"].endswith(".safetensors"):
            ok, msg = safetensors_header_ok(dest)
            if not ok:
                bad.append(f"{f['path']}：{msg}")
                continue
        if hash_check and f.get("sha256"):
            got = sha256_of(dest)
            if got != f["sha256"]:
                bad.append(f"{f['path']}：sha256 不符（本地 {got[:16]}… / 期望 {f['sha256'][:16]}…）")
                continue
            log(f"    ✔ sha256 {f['path']}")
        if deep and src is not None:
            ok, msg = deep_check(dest, f["size"], src, f["path"])
            if not ok:
                bad.append(f"{f['path']}：{msg}")
    total = sum(f["size"] for f in files)
    have_total = sum(min(_size_of(os.path.join(local_dir, f["path"])), f["size"]) for f in files)
    have_total += sum(min(_size_of(os.path.join(local_dir, f["path"]) + ".part"), f["size"])
                      for f in files if _size_of(os.path.join(local_dir, f["path"])) != f["size"])
    log(f"清单 {len(files)} 个文件，期望 {human(total)}，本地已有 {human(have_total)}")
    if deep:
        log("深度校验：逐个文件比对首尾字节与源站")
    if hash_check:
        log("哈希校验：逐个文件比对 sha256")
    if bad:
        log(f"✘ 发现 {len(bad)} 个问题：")
        for b in bad:
            log(f"    - {b}")
        return len(bad)
    log("✔ 全部文件校验通过")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--local-dir", required=True)
    ap.add_argument("--provider", default="ms", choices=sorted(SOURCES),
                    help="ms=ModelScope  hf=HuggingFace 镜像")
    ap.add_argument("--base-url", default=None, help="站点根（默认按 provider 选）")
    ap.add_argument("--revision", default=None, help="分支/版本（HF 默认 main，ModelScope 默认 master）")
    ap.add_argument("--workers", type=int, default=8)
    ap.add_argument("--list-only", action="store_true")
    ap.add_argument("--verify", action="store_true", help="只校验本地文件完整性，不下载")
    ap.add_argument("--deep", action="store_true",
                    help="配合 --verify：逐个文件比对首尾字节与源站（能抓出静默损坏）")
    ap.add_argument("--hash-check", action="store_true",
                    help="配合 --verify：逐个文件比对 sha256（仅 HF 源提供 LFS sha256）")
    args = ap.parse_args()

    cls = SOURCES[args.provider]
    base = args.base_url.rstrip("/") if args.base_url else cls.default_base
    revision = args.revision or ("main" if args.provider == "hf" else "master")
    src = cls(base, args.repo, revision)

    try:
        files = src.list_files()
    except Exception as e:
        log(f"✘ 拿文件列表失败：{type(e).__name__} {e}")
        return 2
    if not files:
        log("✘ 文件列表是空的")
        return 2

    total = sum(f["size"] for f in files)
    n_sha = sum(1 for f in files if f.get("sha256"))
    log(f"源 {src.name} {args.repo}@{revision}：{len(files)} 个文件，共 {human(total)}"
        + (f"，其中 {n_sha} 个带 sha256" if n_sha else ""))
    if args.list_only:
        for f in files:
            print(f"  {human(f['size']):>10}  {f['path']}"
                  + (f"  sha256={f['sha256'][:16]}…" if f.get("sha256") else ""))
        return 0

    os.makedirs(args.local_dir, exist_ok=True)

    if args.verify:
        return 1 if verify(args.local_dir, files, src, args.deep, args.hash_check) else 0

    global _total_bytes
    _total_bytes = total

    with _lock:
        _done_bytes = existing_bytes(args.local_dir, files)
    if _done_bytes:
        log(f"本地已有 {human(_done_bytes)}，只补缺失的部分")

    def progress():
        while True:
            time.sleep(15)
            with _lock:
                done = _done_bytes
                net = _net_bytes
            el = max(time.time() - _start, 1)
            rate = net / el                       # 用"本次新下载"的字节算速率
            left = max(total - done, 0)
            eta = left / rate if rate > 0 else 0
            log(f"进度 {human(done)}/{human(total)}  本次速率 {human(rate)}/s  "
                f"剩余约 {eta/60:.0f} 分钟")

    t = threading.Thread(target=progress, daemon=True)
    t.start()

    from concurrent.futures import ThreadPoolExecutor
    ok = 0
    with ThreadPoolExecutor(max_workers=args.workers) as ex:
        futs = {ex.submit(download_one, src, f["path"], f["size"], args.local_dir): f
                for f in files}
        for fut in futs:
            if fut.result():
                ok += 1

    with _lock:
        done = _done_bytes
    log(f"完成：{ok}/{len(files)} 个文件，本地 {human(done)}，"
        f"本次下载 {human(_net_bytes)}，用时 {(time.time()-_start)/60:.1f} 分钟")
    if _errors:
        log(f"✘ 失败 {len(_errors)} 个：{_errors[:5]}")
        return 1
    # 落地后统一复验一遍，防止出现"大小对但内容缺字节"的坏文件
    log("开始复验本地文件完整性……")
    bad = verify(args.local_dir, files, src, args.deep, args.hash_check)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
