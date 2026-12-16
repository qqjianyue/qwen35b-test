#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
hf-mirror 下载器（并发自适应 + 分块 Range + 断点续传）

面向本机 Windows 使用；和 scripts/server/_direct_download.py 的区别：
  - 那个是"每线程一个文件"，适合服务器上一堆小文件 + 一条粗管道；
  - 这个把每个大文件切成 chunk，**一个全局线程池抢 chunk**，
    所以并发能真正打满在少数几个 5GB 分片上，也顺带给出**测速选并发**。

实测（2026-12-12，广州，hf-mirror.com，本仓库最大的 5.37GB 分片）：
    并发  1 →  2.9 MB/s
    并发  4 →  9.9 MB/s
    并发  8 → 15.6 MB/s
    并发 16 → 17.3 MB/s   ← 8 之后基本到顶，再多是浪费
所以脚本默认先测 1/2/4/8/16，取"最快档的 93% 以上里最小的并发"，
不让你手填一个拍脑袋的数字。

安全约定（不要改）：
  * `.part` 是唯一的数据文件，正式文件名只允许出现"大小正确的完整文件"；
  * 只在 chunk **落盘并 fsync 之后**才往 `.part.done` 追加一行；
    崩在中间最多重下这个 chunk，绝不会产生"大小对、内容缺一段"的坏文件；
  * `.part` 的大小和期望不一致 → 直接重建，绝不当续传前缀。

用法：
  # 全自动：测速 → 下载 → 校验（默认就是把 Brian6145 拉到 D:\\tmp\\qwen4-35b-a3b）
  python scripts\\local\\fetch_hf_model.py

  # 只测速，落一份并发建议
  python scripts\\local\\fetch_hf_model.py --probe-only

  # 已知网速，跳过测速
  python scripts\\local\\fetch_hf_model.py --workers 8 --no-probe

  # 只校验本地文件（不动网络，hash 需要联网拿不到就跳过）
  python scripts\\local\\fetch_hf_model.py --verify-only

  # 冒烟：只下几个小文件
  python scripts\\local\\fetch_hf_model.py --include "*.json" --dest %TEMP%\\hfsmoke --chunk-mb 4
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import shutil
import struct
import sys
import threading
import time
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

DEFAULT_REPO = "Brian6145/Qwen4-35B-A3B-AWQ-INT4"
DEFAULT_DEST = r"D:\tmp\qwen4-35b-a3b"
DEFAULT_ENDPOINT = "https://hf-mirror.com"
DEFAULT_REVISION = "main"
UA = "qwen4-eval-local-fetch/1.0"


# ======================================================================
# 小工具
# ======================================================================
def hb(n: float) -> str:
    for u in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024:
            return f"{n:.1f}{u}"
        n /= 1024
    return f"{n:.1f}PB"


_t0 = time.time()


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def size_of(p: str) -> int:
    try:
        return os.path.getsize(p)
    except OSError:
        return 0


def rm(p: str) -> None:
    try:
        os.remove(p)
    except OSError:
        pass


def http_open(url: str, token: str | None, start: int | None = None,
              length: int | None = None, timeout: int = 90):
    headers = {"User-Agent": UA}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if start is not None:
        headers["Range"] = f"bytes={start}-{start + length - 1}"
    return urllib.request.urlopen(urllib.request.Request(url, headers=headers),
                                  timeout=timeout)


class Meter:
    """全局计量：已落盘字节、本次新下载字节、失败 chunk 数。"""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.done = 0
        self.net = 0
        self.failed: list[str] = []
        self.rate = 0.0

    def add_done(self, n: int) -> None:
        with self._lock:
            self.done += n

    def add_net(self, n: int) -> None:
        with self._lock:
            self.net += n

    def fail(self, what: str) -> None:
        with self._lock:
            self.failed.append(what)


# ======================================================================
# 清单：tree API
# ======================================================================
def file_url(endpoint: str, repo: str, rev: str, path: str) -> str:
    return f"{endpoint}/{repo}/resolve/{urllib.parse.quote(rev)}/{urllib.parse.quote(path)}"


def list_files(endpoint: str, repo: str, rev: str, token: str | None) -> list[dict]:
    url = f"{endpoint}/api/models/{repo}/tree/{urllib.parse.quote(rev)}?recursive=1"
    with http_open(url, token, timeout=90) as r:
        items = json.loads(r.read().decode("utf-8"))
    out = []
    for it in items:
        if it.get("type") != "file":
            continue
        path, size = it.get("path") or "", it.get("size") or 0
        if not path or size <= 0:
            continue
        lfs = it.get("lfs") or {}
        sha = lfs.get("oid") if lfs.get("size") == size else None
        out.append({"path": path, "size": size, "sha256": sha})
    return sorted(out, key=lambda f: f["path"])


# ======================================================================
# 测速：同一文件上开 C 条 Range 连接，量有效带宽
# ======================================================================
def _count_range(url: str, token: str | None, offset: int, length: int) -> int:
    with http_open(url, token, offset, length, timeout=90) as r:
        if r.status != 206:
            raise RuntimeError(f"镜像未按 Range 返回（status={r.status}）")
        n = 0
        while n < length:
            b = r.read(min(1 << 20, length - n))
            if not b:
                break
            n += len(b)
    if n != length:
        raise IOError(f"测速片段不完整 {n}/{length}")
    return n


def probe_speed(endpoint: str, repo: str, rev: str, files: list[dict],
                levels: list[int], chunk_mb: int, token: str | None) -> tuple[int, list[dict]]:
    """返回 (建议并发, 每一档的测量结果)。"""
    big = max(files, key=lambda f: f["size"])
    url = file_url(endpoint, repo, rev, big["path"])
    chunk = chunk_mb << 20
    log(f"测速对象：{big['path']}（{hb(big['size'])}），"
        f"每连接 {chunk_mb}MB，档位 {levels}")

    rows = []
    for c in levels:
        span = chunk * c
        if span > big["size"]:
            continue
        base = max(int(big["size"] * 0.30), 0)
        base = min(base, big["size"] - span - 1)
        offsets = [base + i * chunk for i in range(c)]
        t = time.time()
        got = 0
        try:
            with ThreadPoolExecutor(max_workers=c) as ex:
                for n in ex.map(lambda o: _count_range(url, token, o, chunk), offsets):
                    got += n
        except Exception as e:
            log(f"  并发 {c:>2} 测速失败：{type(e).__name__} {e}")
            continue
        dt = max(time.time() - t, 1e-6)
        rows.append({"conc": c, "bytes": got, "sec": dt, "mbps": got / dt / 1e6})
        log(f"  并发 {c:>2}：{rows[-1]['mbps']:6.2f} MB/s"
            f"（{hb(got)} / {dt:.1f}s）")

    if not rows:
        log("测速全部失败，回退并发 8")
        return 8, rows

    best = max(r["mbps"] for r in rows)
    base_mbps = rows[0]["mbps"]
    pick = next(r for r in rows if r["mbps"] >= best * 0.93)
    log("并发/带宽：" + " | ".join(
        f"{r['conc']}→{r['mbps']:.1f}" for r in rows) + "（单位 MB/s）")
    log(f"→ 选并发 {pick['conc']}（{pick['mbps']:.2f} MB/s，"
        f"单连接 {base_mbps:.2f} MB/s 的 {pick['mbps']/base_mbps:.1f} 倍）；"
        f"再往上最快也只有 {best:.2f} MB/s")
    return pick["conc"], rows


# ======================================================================
# 下载：全局线程池抢 chunk
# ======================================================================
def sha256_of(path: str, chunk: int = 1 << 22) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(chunk)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def safetensors_ok(path: str) -> tuple[bool, str]:
    try:
        sz = size_of(path)
        with open(path, "rb") as f:
            n = struct.unpack("<Q", f.read(8))[0]
            if n <= 0 or n + 8 > sz:
                return False, f"头长度 {n} 与文件大小 {sz} 不符"
            hdr = json.loads(f.read(n).decode("utf-8"))
        end = 0
        for k, v in hdr.items():
            if k == "__metadata__":
                continue
            end = max(end, v["data_offsets"][1])
        if 8 + n + end != sz:
            return False, f"数据区不符（头算 {8 + n + end}，实际 {sz}）"
        return True, f"{len(hdr) - ('__metadata__' in hdr)} 个张量"
    except Exception as e:
        return False, f"{type(e).__name__}: {e}"


def fetch_chunk(url: str, part: str, offset: int, length: int,
                token: str | None, meter: Meter, retries: int = 5) -> bool:
    for attempt in range(1, retries + 1):
        try:
            with http_open(url, token, offset, length) as r:
                # 小文件（整文件就是一个 chunk）常被镜像当成整段请求，回 200 而不是 206；
                # 只有 offset==0 时 200 才安全（等于从头给整个文件）
                if r.status == 200 and offset == 0:
                    pass
                elif r.status != 206:
                    raise RuntimeError(f"未按 Range 返回（status={r.status}）")
                got = 0
                with open(part, "r+b") as f:
                    f.seek(offset)
                    while got < length:
                        b = r.read(min(1 << 20, length - got))
                        if not b:
                            break
                        f.write(b)
                        got += len(b)
                        meter.add_net(len(b))
                    f.flush()
                    os.fsync(f.fileno())   # 先落盘，再记账（续传安全的前提）
                if got != length:
                    raise IOError(f"片段不完整 {got}/{length}")
            return True
        except Exception as e:
            if attempt == retries:
                meter.fail(f"{os.path.basename(part)}+{offset}: {type(e).__name__} {str(e)[:80]}")
                return False
            time.sleep(min(2 * attempt, 10))
    return False


def prepare(dest_root: str, files: list[dict], endpoint: str, repo: str, rev: str,
            chunk: int, meter: Meter) -> list[dict]:
    """为每个待下文件建 .part，返回待办 chunk 列表。"""
    jobs: list[dict] = []
    for f in files:
        dest = os.path.join(dest_root, f["path"])
        os.makedirs(os.path.dirname(dest) or dest_root, exist_ok=True)
        if size_of(dest) == f["size"]:
            meter.add_done(f["size"])
            continue
        part, donef = dest + ".part", dest + ".part.done"
        if size_of(part) != f["size"]:
            rm(part)
            rm(donef)
            with open(part, "wb") as fh:      # 一次性造出目标长度的空文件
                fh.truncate(f["size"])
        nchunks = (f["size"] + chunk - 1) // chunk
        done: set[int] = set()
        if os.path.exists(donef):
            with open(donef, "r", encoding="utf-8", errors="ignore") as fh:
                for line in fh:
                    line = line.strip()
                    if line.isdigit() and int(line) < nchunks:
                        done.add(int(line))
        pending = [i for i in range(nchunks) if i not in done]
        if done and len(done) < nchunks:
            log(f"  续传 {f['path']}：已完成 {len(done)}/{nchunks} 块")
        meter.add_done(min(len(done), nchunks) * chunk)
        jobs.append({"path": f["path"], "size": f["size"], "dest": dest, "part": part,
                     "donefile": donef, "sha256": f.get("sha256"), "nchunks": nchunks,
                     "url": file_url(endpoint, repo, rev, f["path"]), "pending": pending})
    return jobs


def run_download(jobs: list[dict], workers: int, chunk: int, token: str | None,
                 total: int, meter: Meter) -> None:
    tasks = [(j, i) for j in jobs for i in j["pending"]]
    if not tasks:
        log("没有待下载的块")
        return
    log(f"待下载 {len(tasks)} 块 × {chunk >> 20}MB，并发 {workers}")

    stop = threading.Event()

    def progress() -> None:
        while not stop.wait(5):
            with meter_lock:
                done, net = meter.done, meter.net
            el = max(time.time() - _t0, 1)
            rate = net / el
            left = max(total - done, 0)
            eta = left / rate / 60 if rate > 0 else 0
            pct = min(100.0 * done / total, 100.0) if total else 0
            print(f"\r  {pct:5.1f}%  {hb(done)}/{hb(total)}  "
                  f"{rate / 1e6:5.2f} MB/s  剩约 {eta:.0f} 分钟   ", end="", flush=True)

    meter_lock = threading.Lock()
    th = threading.Thread(target=progress, daemon=True)
    th.start()

    ok = fail = 0
    with ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [ex.submit(fetch_chunk, j["url"], j["part"], i * chunk,
                          min(chunk, j["size"] - i * chunk), token, meter)
                for j, i in tasks]
        for fu, (j, i) in zip(futs, tasks):
            if fu.result():
                ok += 1
                with open(j["donefile"], "a", encoding="utf-8") as fh:
                    fh.write(f"{i}\n")
                meter.add_done(min(chunk, j["size"] - i * chunk))
            else:
                fail += 1
    stop.set()
    print()
    log(f"块完成 {ok}，失败 {fail}")
    for m in meter.failed[:10]:
        log(f"  · {m}")


def finalize(jobs: list[dict]) -> int:
    bad = 0
    for j in jobs:
        # 用 done 文件对账，比在内存里数更可靠（中途 Ctrl-C 也不影响）
        done = set()
        if os.path.exists(j["donefile"]):
            with open(j["donefile"], "r", encoding="utf-8", errors="ignore") as fh:
                done = {int(x) for x in fh.read().split() if x.isdigit()}
        if len(done) < j["nchunks"]:
            log(f"  ✘ 未完成 {j['path']}（{len(done)}/{j['nchunks']} 块）")
            bad += 1
            continue
        if size_of(j["part"]) != j["size"]:
            log(f"  ✘ 大小不符 {j['path']}")
            bad += 1
            continue
        os.replace(j["part"], j["dest"])
        rm(j["donefile"])
    return bad


# ======================================================================
# 校验
# ======================================================================
def verify(dest_root: str, files: list[dict], do_hash: bool) -> int:
    bad = 0
    log(f"校验 {len(files)} 个文件" + ("（含 sha256）" if do_hash else "（大小 + safetensors 头）"))
    for f in files:
        p = os.path.join(dest_root, f["path"])
        if size_of(p) != f["size"]:
            log(f"  ✘ {f['path']}：大小 {hb(size_of(p))} != {hb(f['size'])}")
            bad += 1
            continue
        if f["path"].endswith(".safetensors"):
            ok, msg = safetensors_ok(p)
            if not ok:
                log(f"  ✘ {f['path']}：{msg}")
                bad += 1
                continue
        if do_hash and f.get("sha256"):
            got = sha256_of(p)
            if got != f["sha256"]:
                log(f"  ✘ {f['path']}：sha256 {got[:12]}… != {f['sha256'][:12]}…")
                bad += 1
                continue
    if bad:
        log(f"✘ {bad} 个文件有问题；重跑同一条命令即可续传修复")
    else:
        log("✔ 全部文件通过校验")
    return bad


# ======================================================================
# main
# ======================================================================
def main() -> int:
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

    ap = argparse.ArgumentParser(description="hf-mirror 并发下载 + 测速选并发")
    ap.add_argument("--repo", default=DEFAULT_REPO)
    ap.add_argument("--dest", default=DEFAULT_DEST, help="落盘目录")
    ap.add_argument("--endpoint", default=os.environ.get("HF_ENDPOINT", DEFAULT_ENDPOINT))
    ap.add_argument("--revision", default=DEFAULT_REVISION)
    ap.add_argument("--token", default=os.environ.get("HF_TOKEN"), help="默认读 HF_TOKEN")
    ap.add_argument("--workers", type=int, default=0, help=">0 则跳过测速，直接用这个并发")
    ap.add_argument("--no-probe", action="store_true")
    ap.add_argument("--probe-only", action="store_true")
    ap.add_argument("--probe-levels", default="1,2,4,8,16")
    ap.add_argument("--probe-chunk-mb", type=int, default=8)
    ap.add_argument("--chunk-mb", type=int, default=16, help="下载分块大小")
    ap.add_argument("--include", action="append", default=None, help="glob，可重复，如 --include '*.json'")
    ap.add_argument("--verify-only", action="store_true")
    ap.add_argument("--manifest-out", default=None,
                    help="只把文件清单（path/size/sha256）写成 JSON，不下载")
    ap.add_argument("--no-verify", action="store_true")
    args = ap.parse_args()

    endpoint = args.endpoint.rstrip("/")
    log(f"源 {endpoint}  仓库 {args.repo}@{args.revision}  目标 {args.dest}")

    try:
        files = list_files(endpoint, args.repo, args.revision, args.token)
    except Exception as e:
        log(f"✘ 取文件清单失败：{type(e).__name__} {e}")
        return 2
    if args.include:
        files = [f for f in files
                 if any(fnmatch.fnmatch(f["path"], pat) for pat in args.include)]
    if not files:
        log("✘ 清单为空（检查仓库名 / include 规则 / 镜像可达性）")
        return 2

    total = sum(f["size"] for f in files)
    have = sum(min(size_of(os.path.join(args.dest, f["path"])), f["size"]) for f in files)
    log(f"清单 {len(files)} 个文件，共 {hb(total)}，本地已有完整文件 {hb(have)}")

    if args.manifest_out:
        with open(args.manifest_out, "w", encoding="utf-8") as fh:
            json.dump({"repo": args.repo, "revision": args.revision,
                       "total_bytes": total, "files": files}, fh,
                      ensure_ascii=False, indent=1)
        log(f"清单已写入 {args.manifest_out}（{len(files)} 个文件 / {hb(total)}）")
        return 0

    if args.verify_only:
        return 1 if verify(args.dest, files, do_hash=True) else 0

    levels = [int(x) for x in args.probe_levels.split(",") if x.strip()]
    if args.probe_only:
        probe_speed(endpoint, args.repo, args.revision, files, levels,
                    args.probe_chunk_mb, args.token)
        return 0

    workers = args.workers
    if workers <= 0 and not args.no_probe:
        workers, _ = probe_speed(endpoint, args.repo, args.revision, files, levels,
                                 args.probe_chunk_mb, args.token)
    if workers <= 0:
        workers = 8
        log(f"跳过测速，用默认并发 {workers}")

    # 磁盘余量
    os.makedirs(args.dest, exist_ok=True)
    need = max(total - have, 0)
    free = shutil.disk_usage(args.dest).free
    log(f"需要 {hb(need)}，目标盘剩余 {hb(free)}")
    if free < need * 1.05 + (1 << 30):
        log("✘ 空间不足（需 5% 余量）；先腾地方再来")
        return 2

    chunk = args.chunk_mb << 20
    meter = Meter()
    jobs = prepare(args.dest, files, endpoint, args.repo, args.revision, chunk, meter)
    skipped = len(files) - len(jobs)
    if skipped:
        log(f"{skipped} 个文件已完整，跳过")
    if jobs:
        run_download(jobs, workers, chunk, args.token, total, meter)
        bad = finalize(jobs)
        if bad:
            return 1
    el = (time.time() - _t0) / 60
    log(f"下载完成，用时 {el:.1f} 分钟，本次新下载 {hb(meter.net)}，"
        f"平均 {meter.net / max(el * 60, 1) / 1e6:.2f} MB/s")

    if not args.no_verify:
        return 1 if verify(args.dest, files, do_hash=True) else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())