#!/usr/bin/env python3
import csv
import statistics
import sys
from collections import defaultdict
from pathlib import Path


def rows(path):
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def num(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


def mmm(values):
    v = [x for x in (num(x) for x in values) if x is not None]
    if not v:
        return "—"
    med = statistics.median(v)
    if len(v) == 1:
        return f"{med:.0f}"
    return f"{med:.0f} [{min(v):.0f}–{max(v):.0f}]"


def mib(values):
    v = [x / 1048576 for x in (num(x) for x in values) if x is not None]
    return mmm(v)


def copy(root):
    for d in sorted(root.glob("copy-*")):
        f = d / "copy.csv"
        if not f.exists():
            continue
        g = defaultdict(list)
        for r in rows(f):
            g[r["method"]].append(r)
        meta = dict(l.split("=", 1) for l in (d / "meta.txt").read_text().splitlines() if "=" in l)
        gib = int(meta["bytes"]) / 2**30
        print(f"\n## {d.name}: {gib:.2f} GiB, {meta['files']} files")
        print("| method | n | cmd ms | sync ms | total ms | MiB/s | used MiB | ready ms |")
        print("|---|---:|---:|---:|---:|---:|---:|---:|")
        for m, rs in g.items():
            tot = [num(r["total_ms"]) for r in rs]
            rate = [int(r["bytes"]) / 1048576 / (t / 1000) for r, t in zip(rs, tot) if t]
            print(f"| {m} | {len(rs)} | {mmm(r['cmd_ms'] for r in rs)} | {mmm(r['sync_ms'] for r in rs)} | {mmm(tot)} | {mmm(rate)} | {mib(r['used_delta'] for r in rs)} | {mmm(r['ready_ms'] for r in rs)} |")


def delete(root):
    for d in sorted(root.glob("delete-*")):
        f = d / "delete.csv"
        if not f.exists():
            continue
        g = defaultdict(list)
        for r in rows(f):
            g[r["tables"]].append(r)
        print(f"\n## {d.name}")
        print("| tables rewritten | n | diverged MiB | call ms | free ms | left at free MiB | cleaner done ms | left MiB | alter ms |")
        print("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
        for t, rs in g.items():
            print(f"| {t} | {len(rs)} | {mib(r['diverged_bytes'] for r in rs)} | {mmm(r['call_ms'] for r in rs)} | {mmm(r['free_ms'] for r in rs)} | {mib(r['left_at_free_bytes'] for r in rs)} | {mmm(r['sync_done_ms'] for r in rs)} | {mib(r['left_bytes'] for r in rs)} | {mmm(r['alter_ms'] for r in rs)} |")


def chain(root):
    for d in sorted(root.glob("chain-*")):
        rs = [r for f in sorted(d.glob("chain-*.csv")) for r in rows(f)]
        if not rs:
            continue
        g = defaultdict(list)
        for r in rs:
            g[int(r["depth"])].append(r)
        print(f"\n## {d.name}: {len(set(r.get('tag', '') for r in rs))} chains")
        print("| depth | n | snap ms | ready ms | scan ms | point avg ms | used MiB | rss MiB | markers | sums | check |")
        print("|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|")
        for k in sorted(g):
            if k not in (1, 2, 4, 8, 16, 24, 32):
                continue
            x = g[k]
            flag = lambda c: "".join(r[c] or "·" for r in x)
            print(f"| {k} | {len(x)} | {mmm(r.get('snap_ms') or r.get('cmd_ms') for r in x)} | {mmm(r.get('ready_ms') or r.get('ready_check_ms') for r in x)} | {mmm(r['scan_ms'] for r in x)} | {statistics.median([num(r['point_avg_ms']) for r in x]) if 'point_avg_ms' in x[0] else '—'} | {mib(r['used_bytes'] for r in x)} | {mmm([num(r['rss_kib']) / 1024 for r in x])} | {flag('markers_ok')} | {flag('sums_ok')} | {flag('check_ok')} |")


def concurrent(root):
    for d in sorted(root.glob("conc-*")):
        f = d / "jobs.csv"
        if not f.exists():
            continue
        g = defaultdict(list)
        for r in rows(f):
            g[(int(r["k"]), r["run"])].append(r)
        print(f"\n## {d.name}")
        print("| k | runs | snapshot ms (all jobs) | ready ms (all jobs) | makespan ms | rss total MiB | failed |")
        print("|---:|---:|---:|---:|---:|---:|---:|")
        for k in sorted({k for k, _ in g}):
            runs = [g[(k, r)] for kk, r in g if kk == k]
            jobs = [j for run in runs for j in run]
            span = [max(num(j["end_ms"]) for j in run) for run in runs]
            rss = [sum(num(j["rss_kib"]) for j in run) / 1024 for run in runs]
            fail = sum(1 for j in jobs if j["ok"] != "1")
            print(f"| {k} | {len(runs)} | {mmm(j['snap_ms'] for j in jobs)} | {mmm(j['ready_ms'] for j in jobs)} | {mmm(span)} | {mmm(rss)} | {fail} |")


def queued(root):
    for f in sorted(root.glob("bctl-*/queued-*.csv")):
        g = defaultdict(list)
        for r in rows(f):
            g[(int(r["k"]), r["run"])].append(r)
        print(f"\n## {f.parent.name}/{f.name}")
        print("| k | runs | per-call ms | wait+call ms (last) | makespan ms | rss total MiB | failed |")
        print("|---:|---:|---:|---:|---:|---:|---:|")
        for k in sorted({k for k, _ in g}):
            runs = [g[(k, r)] for kk, r in g if kk == k]
            jobs = [j for run in runs for j in run]
            span = [max(num(j["end_ms"]) for j in run) for run in runs]
            rss = [sum(num(j["rss_kib"]) for j in run) / 1024 for run in runs]
            fail = sum(1 for j in jobs if j["rc"] != "0")
            print(f"| {k} | {len(runs)} | {mmm(j['cmd_ms'] for j in jobs)} | {mmm(span)} | {mmm(span)} | {mmm(rss)} | {fail} |")


if __name__ == "__main__":
    root = Path(sys.argv[1] if len(sys.argv) > 1 else "bench/branching/artifacts/e4")
    for fn in (copy, delete, chain, concurrent, queued):
        fn(root)
