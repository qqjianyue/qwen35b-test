#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""API 快照的读写原语（被 23_sync_api_snapshot.sh 调用，不单独给用户跑）。

文件命名约定（由需求固定）：
    app/config/active-api-{ip}.json    实例 Running 且（尽量）服务在跑
    app/config/offline-api-{ip}.json   实例已停机 / 已销毁

子命令：
    write    把一次探测结果写成 active-api-{ip}.json（保留 first_seen_at）
    offline  把 active-api-{ip}.json 改名为 offline-api-{ip}.json
    list     列出目录里的快照（--json 供 bash 消费，否则打印表格）
    ips      输出 active 快照的 "ip<TAB>instance_id"，供 bash 逐个查实例状态
"""

import argparse
import datetime
import glob
import json
import os
import re
import sys

SCHEMA = "qwen4-api-snapshot/v1"
CUR_DIR = os.path.dirname(os.path.abspath(__file__))


def now_iso():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def read_text(path):
    if not path or not os.path.isfile(path):
        return ""
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def parse_probe(path):
    """解析 ssh/curl 探测输出里的 @@NAME@@ 分段。"""
    text = read_text(path)
    out = {}
    parts = re.split(r"@@([A-Z_]+)@@", text)
    for i in range(1, len(parts) - 1, 2):
        out[parts[i].strip().upper()] = parts[i + 1].strip()
    return out


def as_json(text):
    try:
        return json.loads(text)
    except Exception:
        return None


def parse_instance(path):
    """解析 `aliyun ecs DescribeInstances` 的原始 JSON。"""
    raw = as_json(read_text(path)) or {}
    items = ((raw.get("Instances") or {}).get("Instance")) or []
    if not items:
        return {}
    i = items[0]
    ips = ((i.get("PublicIpAddress") or {}).get("IpAddress")) or []
    eips = ((i.get("EipAddress") or {}).get("IpAddress")) or ""
    public_ip = (eips or (ips[0] if ips else "")) or ""
    return {
        "id": i.get("InstanceId") or "",
        "name": i.get("InstanceName") or "",
        "type": i.get("InstanceType") or "",
        "zone": i.get("ZoneId") or "",
        "status": i.get("Status") or "",
        "charge_type": i.get("InstanceChargeType") or "",
        "spot_strategy": i.get("SpotStrategy") or "",
        "public_ip": public_ip,
        "private_ip": ((i.get("VpcAttributes") or {}).get("PrivateIpAddress") or {}).get("IpAddress", [""])[0]
        if isinstance(((i.get("VpcAttributes") or {}).get("PrivateIpAddress") or {}).get("IpAddress"), list)
        else "",
        "vswitch_id": i.get("VSwitchId") or "",
        "expired_time": i.get("ExpiredTime") or "",
    }


def parse_models(text):
    d = as_json(text) or {}
    data = d.get("data") or []
    return d, data


def model_summary(data):
    if not data:
        return {}
    m = data[0]
    return {
        "id": m.get("id") or "",
        "max_model_len": m.get("max_model_len") or m.get("max_model_length") or None,
        "owned_by": m.get("owned_by") or "",
        "root": m.get("root") or "",
        "parent": m.get("parent") or None,
    }


def parse_gpu(text):
    """nvidia-smi --query-gpu=name,memory.total,memory.used --format=csv,noheader"""
    line = (text or "").strip().splitlines()[0] if (text or "").strip() else ""
    if not line:
        return {}
    cells = [c.strip() for c in line.split(",")]

    def mib(v):
        mm = re.search(r"(\d+)", v or "")
        return int(mm.group(1)) if mm else None

    return {
        "name": cells[0] if len(cells) > 0 else "",
        "memory_total_mib": mib(cells[1]) if len(cells) > 1 else None,
        "memory_used_mib": mib(cells[2]) if len(cells) > 2 else None,
    }


def parse_kv(text):
    mm = re.search(r"([\d,]+)\s*tokens", text or "")
    return int(mm.group(1).replace(",", "")) if mm else None


def parse_version(text):
    d = as_json(text)
    if isinstance(d, dict):
        return d.get("version") or ""
    return (text or "").strip().splitlines()[0] if (text or "").strip() else ""


def snapshot_paths(config_dir, ip):
    return (
        os.path.join(config_dir, "active-api-%s.json" % ip),
        os.path.join(config_dir, "offline-api-%s.json" % ip),
    )


def load_json(path):
    d = as_json(read_text(path))
    return d if isinstance(d, dict) else {}


def dump_json(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(obj, f, indent=2, ensure_ascii=False, sort_keys=False)
        f.write("\n")
    os.replace(tmp, path)
    try:
        os.chmod(path, 0o644)
    except Exception:
        pass


# ------------------------------------------------------------------ write
def cmd_write(a):
    probe = parse_probe(a.probe)
    inst = parse_instance(a.instance)
    models_raw, models_data = parse_models(probe.get("MODELS", ""))
    gpu = parse_gpu(probe.get("GPU", ""))
    kv = parse_kv(probe.get("KV", ""))
    ver = parse_version(probe.get("VERSION", ""))
    health = (probe.get("HEALTH") or "").strip()
    model = model_summary(models_data)

    reachable = bool(models_data) and health in ("200", "")
    if health not in ("200", "") and models_data:
        reachable = True          # /health 不通但 /v1/models 有内容，仍算可用
    if health == "200" and not models_data:
        reachable = False

    ip = a.ip or inst.get("public_ip") or ""
    if not ip:
        print("ERROR: 没有 IP，无法命名快照文件", file=sys.stderr)
        return 2

    active, offline = snapshot_paths(a.config_dir, ip)
    prev = load_json(active) or load_json(offline)
    first_seen = prev.get("first_seen_at") or now_iso()

    base = "http://%s:%d" % (ip, a.port)
    auth = {"mode": a.auth, "api_key_env": a.api_key_env or None}
    snap = {
        "schema": SCHEMA,
        "state": "active",
        "reachable": reachable,
        "endpoint": {
            "base_url": base + "/v1",
            "host": ip,
            "port": a.port,
            "models_url": base + "/v1/models",
            "chat_completions_url": base + "/v1/chat/completions",
            "health_url": base + "/health",
            "auth": auth,
            "ssh": "root@%s" % ip,
        },
        "model": model,
        "server": {
            "vllm_version": ver,
            "health_http": health or None,
            "kv_cache_tokens": kv,
        },
        "gpu": gpu,
        "instance": {
            "id": inst.get("id") or a.instance_id or "",
            "name": inst.get("name") or "",
            "type": inst.get("type") or "",
            "zone": inst.get("zone") or "",
            "region": a.region,
            "status": inst.get("status") or a.status or "",
            "charge_type": inst.get("charge_type") or "",
            "spot_strategy": inst.get("spot_strategy") or "",
            "public_ip": ip,
            "private_ip": inst.get("private_ip") or "",
        },
        "first_seen_at": first_seen,
        "fetched_at": now_iso(),
        "offline_at": None,
        "offline_reason": None,
        "models_raw": models_raw if models_raw else None,
    }
    dump_json(active, snap)
    if os.path.isfile(offline):
        os.remove(offline)        # 复活：旧的 offline 记录作废
        print("note: 已删除旧的 %s（实例重新可用）" % os.path.basename(offline), file=sys.stderr)
    print(active)
    return 0


# ---------------------------------------------------------------- offline
def cmd_offline(a):
    active, offline = snapshot_paths(a.config_dir, a.ip)
    if not os.path.isfile(active):
        if os.path.isfile(offline):
            print("already-offline", file=sys.stderr)
            return 0
        print("missing: %s" % active, file=sys.stderr)
        return 3
    snap = load_json(active)
    snap["state"] = "offline"
    snap["reachable"] = False
    snap["offline_at"] = now_iso()
    snap["offline_reason"] = a.reason
    if a.note:
        snap["offline_note"] = a.note
    if a.reason in ("stopped", "destroyed"):
        snap["instance_status_at_offline"] = snap["instance"].get("status")
        snap["instance"]["status"] = "Stopped" if a.reason == "stopped" else "Deleted"
    dump_json(offline, snap)
    os.remove(active)
    print(offline)
    return 0


# ------------------------------------------------------------------- list
def collect(config_dir):
    rows = []
    for path in sorted(glob.glob(os.path.join(config_dir, "[ao]*-api-*.json"))):
        name = os.path.basename(path)
        mm = re.match(r"^(active|offline)-api-(.+)\.json$", name)
        if not mm:
            continue
        d = load_json(path)
        model = d.get("model") or {}
        inst = d.get("instance") or {}
        rows.append({
            "file": name,
            "state": d.get("state") or mm.group(1),
            "ip": mm.group(2),
            "model_id": model.get("id") or "",
            "max_model_len": model.get("max_model_len"),
            "instance_id": inst.get("id") or "",
            "instance_status": inst.get("status") or "",
            "reachable": d.get("reachable"),
            "fetched_at": d.get("fetched_at") or "",
            "offline_at": d.get("offline_at") or "",
            "offline_reason": d.get("offline_reason") or "",
            "kv_cache_tokens": (d.get("server") or {}).get("kv_cache_tokens"),
        })
    return rows


def cmd_list(a):
    rows = collect(a.config_dir)
    if a.json:
        print(json.dumps(rows, ensure_ascii=False, indent=2))
        return 0
    if not rows:
        print("  （%s 下还没有快照）" % a.config_dir)
        return 0
    for r in rows:
        tag = "●" if r["state"] == "active" else "○"
        print("  %s %-34s %-13s %-18s len=%-7s %s" % (
            tag, r["file"], r["ip"], r["model_id"] or "-",
            r["max_model_len"] if r["max_model_len"] else "-",
            ("抓取 " + r["fetched_at"]) if r["state"] == "active" else ("下线 %s (%s)" % (r["offline_at"], r["offline_reason"])),
        ))
    return 0


def cmd_ips(a):
    for r in collect(a.config_dir):
        if r["state"] == "active":
            print("%s\t%s" % (r["ip"], r["instance_id"]))
    return 0


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)

    w = sub.add_parser("write")
    w.add_argument("--config-dir", default=os.path.join(CUR_DIR, "../../../app/config"))
    w.add_argument("--ip", default="")
    w.add_argument("--port", type=int, default=8000)
    w.add_argument("--probe", default="")
    w.add_argument("--instance", default="")
    w.add_argument("--instance-id", default="")
    w.add_argument("--status", default="")
    w.add_argument("--region", default="cn-hangzhou")
    w.add_argument("--auth", default="none", choices=["none", "bearer"])
    w.add_argument("--api-key-env", default="")
    w.set_defaults(func=cmd_write)

    o = sub.add_parser("offline")
    o.add_argument("--config-dir", default=os.path.join(CUR_DIR, "../../../app/config"))
    o.add_argument("--ip", required=True)
    o.add_argument("--reason", default="stopped", choices=["stopped", "destroyed", "unreachable", "manual"])
    o.add_argument("--note", default="")
    o.set_defaults(func=cmd_offline)

    l = sub.add_parser("list")
    l.add_argument("--config-dir", default=os.path.join(CUR_DIR, "../../../app/config"))
    l.add_argument("--json", action="store_true")
    l.set_defaults(func=cmd_list)

    i = sub.add_parser("ips")
    i.add_argument("--config-dir", default=os.path.join(CUR_DIR, "../../../app/config"))
    i.set_defaults(func=cmd_ips)

    a = ap.parse_args()
    return a.func(a)


if __name__ == "__main__":
    sys.exit(main())