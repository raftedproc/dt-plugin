#!/usr/bin/env python3
import argparse
import glob
import json
import os
import re
import sys

COUNTERS = (
    "applied", "commit_us", "flush_us", "merge_us", "merge_cpu_us", "delete_us", "insert_us", "selection_us",
    "clear_us", "apply_us", "decode_us", "injection_us", "injection_wait_us", "injection_cpu_us", "wait_committer_us",
    "spool_read_us", "wait_batch_us", "reclaim_us", "idle_wait_us", "process_cpu_us", "apply_thread_cpu_us",
    "flushes", "flushed_batches", "flush_keys_total", "commit_calls", "background_checkpoints",
    "background_checkpoint_failures", "vacuum_checkpoints", "compactions", "rows_deleted", "rows_inserted",
    "staged_statement_bytes", "batches",
)

CATEGORIES = (
    ("compaction", r"Checkpointer::Compact|CompactOnce|Checkpointer::CopyTable|Vacuum"),
    ("checkpoint", r"CheckpointManager|CheckpointWriter|CheckpointTask|RowGroupCollection::Checkpoint|ColumnDataCheckpointer|SingleFileCheckpoint|Checkpointer::|BackgroundCheckpoint"),
    ("sql_plan", r"CreatePreparedStatement|Planner::|Optimizer::|Binder::|Parser::|PEGTransformer|Transformer::|ParseStatement|MYSQLparse|parse_sql"),
    ("log_records", r"WriteAheadLog::Write(Delete|Insert|Update|RowGroupData|SetTable)|WALWriteState|WriteAheadLogSerializer|ChecksumWriter"),
    ("commit", r"DuckTransaction::Commit|DuckTransactionManager::CommitTransaction|LocalStorage::Commit|LocalStorage::Flush|UndoBuffer::Commit|CommitState::|WriteAheadLog::Flush|DuckTransaction::WriteToWAL|fdatasync|fsync"),
    ("clear", r"CdcStage::Clear|StageClear|DropStageTables|DropKeysTables|RetainRotate"),
    ("merge_prepare", r"myduck::PrepareRows|myduck::MaterializeRows|myduck::GatherRows|ApplyMaterialized|BaseAppender|Appender::"),
    ("delete_scan", r"PhysicalDelete|PhysicalHashJoin|JoinHashTable|PhysicalTableScan|TableScan|RowGroup::Scan|ColumnData::Scan|ColumnSegment::Scan|DataTable::Delete|RowGroup::Delete|ChunkVectorInfo|VersionDelete|RowGroupCollection::Delete"),
    ("insert", r"PhysicalInsert|LocalStorage::Append|DataTable::LocalAppend|LocalTableStorage|ColumnData::Append"),
    ("stage_inject", r"NativeBatch::Inject|NativeBatch::Prepare|Sink::WriteRow|Sink::Emit|JoinInject|EffectViews|CdcStage::Register"),
    ("decode", r"DecodeEffects|DecodeSelected|EventLength|CountRows|CountRowEvent|BuildRowShape|SkipImage|RowShapeCache|CheckRow"),
    ("spool_read", r"Spool::|crc32"),
    ("memory", r"malloc|cfree|\bfree\b|operator new|operator delete|_int_malloc|_int_free|madvise|munmap|mmap|clear_page"),
    ("kernel", r"\[kernel\.kallsyms\]|entry_SYSCALL|do_syscall"),
)
ROLES = (
    ("committer", re.compile(r"Link::Sql|CdcStage::Merge|MergeStage|flush_appenders")),
    ("compactor", re.compile(r"Checkpointer::Compact|CompactOnce")),
    ("applier", re.compile(r"myduck::cdc::Loop")),
    ("inject_worker", re.compile(r"cdc::Worker::Main")),
    ("duckdb_worker", re.compile(r"TaskScheduler|ExecuteForever")),
    ("receiver", re.compile(r"[Rr]eceiver|Spool::Write|ReadBinlog|cli_safe_read")),
)
ROOT_FRAMES = ("__clone", "clone", "start_thread", "_start", "__libc_start")
COMPILED = [(name, re.compile(pattern)) for name, pattern in CATEGORIES]
SYSTEM_FRAME = re.compile(r"^(__|_dl_|pthread|futex|syscall|clone|start_thread|std::|epoll|poll|nanosleep|\?\?|<|0x|\[)")


def load_jsonl(path):
    rows = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    return rows


def num(status, name):
    try:
        return int(status.get("Duckdb_cdc_" + name, 0) or 0)
    except (TypeError, ValueError):
        return 0


def ratio(a, b, digits=3):
    return round(a / b, digits) if b else None


def interval(a, b, clk, ncpu):
    dt = b["t"] - a["t"]
    if dt <= 0:
        return None
    d = {name: num(b["status"], name) - num(a["status"], name) for name in COUNTERS}
    us = dt * 1e6
    applied = d["applied"]
    flushes = d["flushes"] or d["commit_calls"]
    committer_busy = d["flush_us"] + d["commit_us"] + d["clear_us"]
    merge_other = d["merge_us"] - d["delete_us"] - d["insert_us"]
    result = {
        "start": a["t"],
        "end": b["t"],
        "seconds": round(dt, 2),
        "applied": applied,
        "tps": round(applied / dt),
        "cpu_cores": ratio(d["process_cpu_us"], us, 2),
        "cpu_us_per_tx": ratio(d["process_cpu_us"], applied, 1),
        "apply_thread_cpu_share": ratio(d["apply_thread_cpu_us"], us),
        "committer": {
            "busy": ratio(committer_busy, us),
            "flush": ratio(d["flush_us"], us),
            "merge": ratio(d["merge_us"], us),
            "delete": ratio(d["delete_us"], us),
            "insert": ratio(d["insert_us"], us),
            "merge_other": ratio(merge_other, us),
            "position_and_other_flush": ratio(d["flush_us"] - d["merge_us"], us),
            "commit": ratio(d["commit_us"], us),
            "clear": ratio(d["clear_us"], us),
            "merge_nested_in_flush": d["merge_us"] <= d["flush_us"] * 1.05 if d["flush_us"] else None,
        },
        "applying": {
            "apply": ratio(d["apply_us"], us),
            "decode": ratio(d["decode_us"], us),
            "injection_wait": ratio(d["injection_wait_us"], us),
            "wait_committer": ratio(d["wait_committer_us"], us),
            "spool_read": ratio(d["spool_read_us"], us),
            "wait_batch": ratio(d["wait_batch_us"], us),
            "reclaim": ratio(d["reclaim_us"], us),
            "idle": ratio(d["idle_wait_us"], us),
        },
        "per_flush": {
            "flushes": flushes,
            "tx": ratio(applied, flushes, 0),
            "batches": ratio(d["flushed_batches"], flushes, 2),
            "keys": ratio(d["flush_keys_total"], flushes, 0),
            "commit_ms": ratio(d["commit_us"], flushes * 1000, 1),
            "flush_ms": ratio(d["flush_us"], flushes * 1000, 1),
            "delete_ms": ratio(d["delete_us"], flushes * 1000, 1),
            "insert_ms": ratio(d["insert_us"], flushes * 1000, 1),
        },
        "per_tx_us": {name: ratio(d[name + "_us"], applied, 2) for name in ("commit", "flush", "merge", "delete", "insert", "decode", "spool_read")},
        "background_checkpoints": d["background_checkpoints"],
        "background_checkpoint_failures": d["background_checkpoint_failures"],
        "compactions": d["compactions"],
        "rows_deleted": d["rows_deleted"],
    }
    if a.get("host_cpu") and b.get("host_cpu"):
        ticks = [y - x for x, y in zip(a["host_cpu"], b["host_cpu"])]
        total = sum(ticks) or 1
        result["host_cpu_busy"] = round(1 - (ticks[3] + ticks[4]) / total, 3)
        result["host_cpu_steal"] = round((ticks[7] if len(ticks) > 7 else 0) / total, 4)
    if a.get("proc_ticks") is not None and b.get("proc_ticks") is not None:
        result["proc_cpu_cores"] = round((b["proc_ticks"] - a["proc_ticks"]) / clk / dt, 2)
    if a.get("proc_write_bytes") is not None and b.get("proc_write_bytes") is not None:
        result["proc_write_mb_s"] = round((b["proc_write_bytes"] - a["proc_write_bytes"]) / dt / 1e6, 1)
    disks = {}
    for name, now in (b.get("disks") or {}).items():
        before = (a.get("disks") or {}).get(name)
        if before:
            disks[name] = {
                "write_mb_s": round((now[1] - before[1]) * 512 / dt / 1e6, 1),
                "read_mb_s": round((now[0] - before[0]) * 512 / dt / 1e6, 1),
                "util": round(min((now[2] - before[2]) / (dt * 1000), 1.0), 3),
            }
    if disks:
        busiest = max(disks, key=lambda k: disks[k]["util"])
        result["disk"] = dict(disks[busiest], name=busiest)
    threads = []
    started = []
    before = a.get("threads") or {}
    for tid, (comm, ticks) in (b.get("threads") or {}).items():
        if tid not in before:
            started.append({"tid": tid, "comm": comm, "core_share_at_least": round(ticks / clk / dt, 3)})
            continue
        start = before[tid][1]
        threads.append({"tid": tid, "comm": comm, "core_share": round((ticks - start) / clk / dt, 3)})
    started.sort(key=lambda t: -t["core_share_at_least"])
    result["threads_started_inside"] = started[:8]
    threads.sort(key=lambda t: -t["core_share"])
    result["threads_top"] = threads[:8]
    result["hottest_thread_share"] = threads[0]["core_share"] if threads else None
    result["threads_over_90pct"] = sum(1 for t in threads if t["core_share"] >= 0.9)
    return result


def span(samples, start, end):
    inside = [s for s in samples if start - 0.01 <= s["t"] <= end + 0.01]
    if len(inside) < 2:
        return None
    return inside[0], inside[-1]


def parse_stacks(path):
    text = open(path, encoding="utf-8", errors="replace").read()
    threads = {}
    current = None
    for line in text.splitlines():
        m = re.match(r"^TID (\d+):", line) or re.match(r"^Thread \d+ \(.*?LWP (\d+)\)", line)
        if m:
            current = m.group(1)
            threads[current] = []
            continue
        if current is None:
            continue
        m = re.match(r"^#\d+\s+(?:0x[0-9a-f]+\s+)?(?:in\s+)?(.+?)(?:\s+\(|\s+at\s+|\s+from\s+|\s+-\s+|$)", line.strip())
        if m:
            name = m.group(1).strip().replace("(anonymous namespace)", "{anon}")
            threads[current].append(re.sub(r"\(.*$", "", name) or name)
    return threads


def thread_roles(directory, episode):
    roles = {}
    for stack in episode.get("stacks", []):
        path = os.path.join(directory, stack["file"])
        if not stack.get("usable", stack.get("rc") == 0) or not os.path.exists(path):
            continue
        for tid, frames in parse_stacks(path).items():
            useful = [f for f in frames if not SYSTEM_FRAME.match(f)]
            entry = roles.setdefault(tid, {"top": [], "base": [], "seen": 0})
            entry["seen"] += 1
            if useful:
                entry["top"].append(" < ".join(useful[:3]))
                entry["base"] = useful[-2:]
    out = {}
    for tid, entry in roles.items():
        tops = {}
        for top in entry["top"]:
            tops[top] = tops.get(top, 0) + 1
        out[tid] = {
            "base": " > ".join(reversed(entry["base"])),
            "top": sorted(tops.items(), key=lambda kv: -kv[1])[:2],
            "snapshots": entry["seen"],
        }
    return out


def categorize(stack):
    for name, pattern in COMPILED:
        if pattern.search(stack):
            return name
    return "other"


def perf_profile(path):
    counts = {}
    tids = {}
    leaves = {}
    total = 0
    by_tid_category = {}
    unwound = 0
    roles = {}
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            stack, _, count = line.rstrip("\n").rpartition(" ")
            if not count.isdigit():
                continue
            n = int(count)
            frames = stack.split(";")
            tid, body = frames[0], frames[1:]
            joined = ";".join(body)
            category = categorize(joined)
            if body and body[0].startswith(ROOT_FRAMES):
                unwound += n
            counts[category] = counts.get(category, 0) + n
            tids[tid] = tids.get(tid, 0) + n
            leaf = body[-1] if body else "?"
            leaves[leaf] = leaves.get(leaf, 0) + n
            per = by_tid_category.setdefault(tid, {})
            per[category] = per.get(category, 0) + n
            role = next((name for name, pattern in ROLES if pattern.search(joined)), None)
            if role:
                seen = roles.setdefault(tid, {})
                seen[role] = seen.get(role, 0) + n
            total += n
    if not total:
        return None
    top_tids = sorted(tids.items(), key=lambda kv: -kv[1])[:6]
    return {
        "samples": total,
        "unwound": round(unwound / total, 3),
        "categories": {k: round(v / total, 3) for k, v in sorted(counts.items(), key=lambda kv: -kv[1])},
        "top_threads": [
            {"tid": t[4:], "share": round(n / total, 3),
             "role": max(roles[t], key=roles[t].get) if roles.get(t) else None,
             "categories": {k: round(v / n, 3) for k, v in sorted(by_tid_category[t].items(), key=lambda kv: -kv[1])[:5]}}
            for t, n in top_tids
        ],
        "top_self": [{"symbol": k, "share": round(v / total, 3)} for k, v in sorted(leaves.items(), key=lambda kv: -kv[1])[:15]],
    }


def table_summary(tables):
    stored = tables.get("stored") or {}
    live = tables.get("live") or {}
    names = sorted(set(stored) & set(live))
    if not names:
        return {"stored_rows": sum(stored.values()) or None, "live_rows": sum(live.values()) or None, "dead_pct": None}
    s = sum(stored[n] for n in names)
    lv = sum(live[n] for n in names)
    worst = max(((stored[n] - live[n]) / stored[n] for n in names if stored[n]), default=0.0)
    return {
        "stored_rows": s,
        "live_rows": lv,
        "dead_pct": round(100 * (s - lv) / s, 1) if s else None,
        "worst_table_dead_pct": round(100 * worst, 1),
    }


def window_dead_pct(stored, live):
    names = sorted(set(stored or {}) & set(live or {}))
    s = sum(stored[n] for n in names)
    lv = sum(live[n] for n in names)
    return round(100 * (s - lv) / s, 1) if s else None


def live_rows(episode):
    return (episode.get("tables_before") or {}).get("live") or (episode.get("tables_after") or {}).get("live") or {}


def tables_start(episode):
    before = dict(episode.get("tables_before") or {})
    if not before.get("live"):
        before["live"] = live_rows(episode)
    return before


def outside_stacks(samples, stacks):
    applied, seconds = 0, 0.0
    for a, b in zip(samples, samples[1:]):
        if any(st["start"] < b["t"] and st["end"] > a["t"] for st in stacks):
            continue
        applied += num(b["status"], "applied") - num(a["status"], "applied")
        seconds += b["t"] - a["t"]
    return round(applied / seconds) if seconds > 0 else None


def source_phase(samples, clk, ncpu):
    last = None
    for a, b in zip(samples, samples[1:]):
        if num(b["status"], "received") > num(a["status"], "received"):
            last = b
    if last is None or last["t"] - samples[0]["t"] < 3:
        return None
    stats = interval(samples[0], last, clk, ncpu)
    stats["reader_tps"] = round((num(last["status"], "received") - num(samples[0]["status"], "received")) / stats["seconds"])
    stats["pending_at_end"] = num(last["status"], "pending_records")
    return stats


def dead_curve(samples, episode, clk, ncpu):
    live = live_rows(episode)
    points = []
    first = (episode.get("tables_before") or {}).get("stored")
    if samples and first:
        points.append((samples[0], first))
    points += [(s, s["stored"]) for s in samples if s.get("stored")]
    curve = []
    for (a, sa), (b, _) in zip(points, points[1:]):
        if b["t"] - a["t"] < 3:
            continue
        stats = interval(a, b, clk, ncpu)
        if not stats:
            continue
        curve.append({
            "start": a["t"],
            "seconds": stats["seconds"],
            "dead_pct": window_dead_pct(sa, live),
            "tps": stats["tps"],
            "cpu_us_per_tx": stats["cpu_us_per_tx"],
            "committer_busy": stats["committer"]["busy"],
            "commit_ms_per_flush": stats["per_flush"]["commit_ms"],
            "delete_ms_per_flush": stats["per_flush"]["delete_ms"],
            "tx_per_flush": stats["per_flush"]["tx"],
        })
    return curve


def curve_text(items):
    buckets = {}
    for r in items:
        for point in r.get("curve") or []:
            if point["dead_pct"] is None or not point["tps"]:
                continue
            key = min(int(point["dead_pct"] // 5) * 5, 40)
            buckets.setdefault(key, []).append(point)
    if not buckets:
        return "no deleted-row curve"
    parts = []
    for key in sorted(buckets):
        points = buckets[key]
        seconds = sum(p["seconds"] for p in points)
        tps = sum(p["tps"] * p["seconds"] for p in points) / seconds
        busy = mean([p["committer_busy"] for p in points])
        us = mean([p["cpu_us_per_tx"] for p in points])
        label = "%d%%+" % key if key == 40 else "%d-%d%%" % (key, key + 5)
        parts.append("%s %s (%ds, committer %s, %s us/tx)" % (label, k(tps), seconds, pct(busy), fmt(us, "%.0f")))
    return "tx/s by deleted share: " + "; ".join(parts)


def analyse_episode(directory, run):
    episode = json.load(open(os.path.join(directory, "episode.json"), encoding="utf-8"))
    samples = load_jsonl(os.path.join(directory, "samples.jsonl"))
    clk = episode.get("clk_tck") or 100
    ncpu = episode.get("ncpu") or 1
    live = live_rows(episode)
    if run and run.get("start_ts") and not episode.get("live_records") and len(samples) >= 2 and run["start_ts"] < samples[1]["t"]:
        samples[0]["t"] = run["start_ts"]
    result = {
        "episode": os.path.basename(directory),
        "end_reason": episode.get("end_reason"),
        "release_t": episode["release_t"],
        "anchor_t": samples[0]["t"] if samples else None,
        "release_seen_late": episode.get("release_seen_late"),
        "live_records": episode.get("live_records") or 0,
        "pending0": episode["pending0"],
        "cnf": (episode.get("cnf") or "").strip().splitlines(),
        "tables_before": table_summary(tables_start(episode)),
        "samples": len(samples),
        "max_sample_gap_s": round(max((b["t"] - a["t"] for a, b in zip(samples, samples[1:])), default=0), 2),
        "stack_tool": episode.get("stack_tool"),
        "stacks": episode.get("stacks", []),
        "stack_pause_s": round(sum(s["end"] - s["start"] for s in episode.get("stacks", [])), 2),
        "tps_outside_stacks": outside_stacks(samples, episode.get("stacks", [])),
        "windows": [],
    }
    if result["live_records"]:
        result["source_phase"] = source_phase(samples, clk, ncpu)
    if len(samples) >= 2:
        result["drain"] = interval(samples[0], samples[-1], clk, ncpu)
        walls = [s.get("wal_bytes") or 0 for s in samples]
        result["wal_max_mb"] = round(max(walls) / 1e6, 1)
        if samples[0].get("db_bytes") and samples[-1].get("db_bytes"):
            result["db_growth_mb"] = round((samples[-1]["db_bytes"] - samples[0]["db_bytes"]) / 1e6, 1)
    result["curve"] = dead_curve(samples, episode, clk, ncpu)
    roles = thread_roles(directory, episode)
    result["thread_roles"] = roles
    for window in episode.get("windows", []):
        entry = {"name": window["name"], "fraction": window.get("fraction"), "planned_fraction": window.get("planned_fraction"),
                 "dead_pct": window_dead_pct(window.get("stored_rows"), live), "cut_at_end": bool(window.get("cut_at_end"))}
        bounds = span(samples, window["start"], window.get("end", window["start"]))
        if bounds:
            stats = interval(bounds[0], bounds[1], clk, ncpu)
            entry.update(stats)
            entry["reader_growing"] = num(bounds[1]["status"], "received") > num(bounds[0]["status"], "received")
            for t in entry.get("threads_top", []):
                role = roles.get(t["tid"])
                if role:
                    t["role"] = role["base"]
                    t["top"] = role["top"][0][0] if role["top"] else ""
            near = []
            for lo, hi in ((window["start"] - 10, window["start"]), (window.get("end", window["start"]), window.get("end", window["start"]) + 10)):
                b = span(samples, lo, hi)
                if b and b[1]["t"] - b[0]["t"] >= 3:
                    near.append(interval(b[0], b[1], clk, ncpu)["tps"])
            if near and stats["tps"] and window.get("file"):
                entry["tps_next_to_window"] = round(sum(near) / len(near))
                entry["perf_overhead_estimate"] = round(1 - stats["tps"] / entry["tps_next_to_window"], 3)
        if window.get("file"):
            folded = os.path.join(directory, window["file"].replace(".perf.data", ".folded"))
            if os.path.exists(folded):
                entry["perf"] = perf_profile(folded)
        result["windows"].append(entry)
    if run:
        result["role_run"] = {
            "name": run.get("name"),
            "variant": run.get("variant"),
            "round": run.get("round"),
            "position": run.get("position"),
            "records": run.get("records"),
            "secs": run.get("secs"),
            "records_per_s": run.get("records_per_s"),
            "first_half_records_per_s": run.get("first_half_records_per_s"),
            "second_half_records_per_s": run.get("second_half_records_per_s"),
            "cpu_us_per_record": run.get("cpu_us_per_record"),
            "checkpoint_secs": run.get("checkpoint_secs"),
            "longest_no_progress_s": run.get("longest_no_progress_s"),
            "compactions": run.get("compactions"),
            "error": run.get("error"),
        }
        for key in ("from_source", "reader_secs", "reader_records_per_s", "source_phase_records_per_s", "source_phase_share"):
            if key in run:
                result["role_run"][key] = run[key]
    return result


def step(directory):
    runs = []
    for path in sorted(glob.glob(os.path.join(directory, "run_*.json"))):
        try:
            runs.append(json.load(open(path, encoding="utf-8")))
        except (OSError, ValueError):
            continue
    episodes = sorted(glob.glob(os.path.join(directory, "ceiling", "node", "ep-*")))
    releases = {}
    for ep in episodes:
        try:
            meta = json.load(open(os.path.join(ep, "episode.json"), encoding="utf-8"))
            releases[ep] = (meta["armed_t"], meta["release_t"])
        except (OSError, ValueError, KeyError):
            continue
    used = set()
    results = []
    unmatched = []
    for run in runs:
        best = None
        if run.get("start_ts"):
            for ep, (armed_t, t) in releases.items():
                gap = 0.0 if armed_t <= run["start_ts"] <= t else abs(t - run["start_ts"])
                if ep not in used and gap <= 10 and (best is None or gap < best[1]):
                    best = (ep, gap)
        if best is None:
            unmatched.append(run.get("name") or "?")
            continue
        used.add(best[0])
        res = analyse_episode(best[0], run)
        res["match_gap_s"] = round(best[1], 2)
        res["step"] = os.path.basename(os.path.normpath(directory))
        results.append(res)
    extra = [os.path.basename(ep) for ep in releases if ep not in used]
    return results, unmatched, extra


def pct(value):
    return "-" if value is None else "%d%%" % round(100 * value)


def k(value):
    return "-" if value is None else "%.1fk" % (value / 1000)


def last_window(res, reader_growing=None):
    windows = [w for w in res["windows"] if w.get("tps")]
    if reader_growing is not None:
        windows = [w for w in windows if w.get("reader_growing") == reader_growing]
    return windows[-1] if windows else None


def first_window(res):
    windows = [w for w in res["windows"] if w.get("tps")]
    return windows[0] if windows else None


def mean(values):
    values = [v for v in values if v is not None]
    return sum(values) / len(values) if values else None


def breakdown(variant, items):
    live = any(r.get("live_records") for r in items)
    phase = None
    if live:
        phase = True if any(last_window(r, True) for r in items) else False
    chosen = [(r, last_window(r, phase)) for r in items]
    lw = [w for _, w in chosen if w]
    if not lw:
        return "- %s: no window with samples" % variant
    phase_text = {None: "", True: " while the reader still read the source", False: " in the spool tail (no window fell while the reader still read the source)"}[phase]
    used = "; ".join(
        "round %s: %s" % ((r.get("role_run") or {}).get("round"),
                          "%s at %s of the backlog, %s%% deleted rows" % (w["name"], fmt(w.get("fraction"), "%.2f"), fmt(w.get("dead_pct"), "%.1f")) if w else "no such window")
        for r, w in chosen)
    m = lambda path: mean([eval_path(w, path) for w in lw])
    perf = [w.get("perf") for w in lw if w.get("perf")]
    cats = {}
    for p in perf:
        for name, share in p["categories"].items():
            cats[name] = cats.get(name, 0) + share / len(perf)
    cat_text = ", ".join("%s %s" % (n, pct(v)) for n, v in sorted(cats.items(), key=lambda kv: -kv[1])[:7]) if cats else "no perf data"
    if perf:
        cat_text += " (%s of samples unwound to the thread start)" % pct(mean([p.get("unwound") for p in perf]))
        threads = perf[-1].get("top_threads") or []
        cat_text += "; busiest threads in perf: " + ", ".join(
            "%s %s" % (t.get("role") or "tid " + t["tid"], pct(t["share"])) for t in threads[:4])
    busy = m("committer.busy")
    verdict = ""
    if busy is not None and busy >= 0.9:
        verdict = " The committer thread is busy almost all the time: the ordered flush and commit set the rate."
    elif busy is not None and m("applying.apply") is not None and m("applying.apply") >= 0.9:
        verdict = " The applying thread is busy almost all the time: decode and staging set the rate."
    hottest = mean([w.get("hottest_thread_share") for w in lw])
    drains = [(r.get("role_run") or {}).get("records_per_s") for r in items]
    drain_text = "drain %s tx/s (runs: %s); %s" % (k(mean(drains)), ", ".join(k(v) for v in drains), curve_text(items))
    phases = [r.get("source_phase") for r in items if r.get("source_phase")]
    if phases:
        drain_text = "while the reader still read the source binlog: applied %s tx/s with the reader at %s tx/s over %ss (runs: %s), then the spool tail; %s" % (
            k(mean([p["tps"] for p in phases])), k(mean([p["reader_tps"] for p in phases])),
            fmt(mean([p["seconds"] for p in phases]), "%.0f"), ", ".join(k(p["tps"]) for p in phases), drain_text)
    return (
        "- %s: %s. Last window%s (%d run(s); used: %s): %s tx/s; CPU %s cores, %s us/tx; hottest thread %s of a core. "
        "Committer thread busy %s: merge %s (delete %s, insert %s), position write and other flush %s, commit %s, clear %s. "
        "Applying thread in Apply %s (decode %s, waits for workers %s, waits for committer %s), spool read %s. "
        "Per flush: %s tx, commit %s ms, delete %s ms. perf: %s. Disk %s MB/s, util %s.%s"
        % (
            variant, drain_text, phase_text, len(lw), used, k(m("tps")), fmt(m("cpu_cores"), "%.1f"),
            fmt(m("cpu_us_per_tx"), "%.0f"), pct(hottest),
            pct(busy), pct(m("committer.merge")), pct(m("committer.delete")), pct(m("committer.insert")),
            pct(m("committer.position_and_other_flush")), pct(m("committer.commit")), pct(m("committer.clear")),
            pct(m("applying.apply")), pct(m("applying.decode")), pct(m("applying.injection_wait")), pct(m("applying.wait_committer")),
            pct(m("applying.spool_read")), fmt(m("per_flush.tx"), "%.0f"), fmt(m("per_flush.commit_ms"), "%.0f"),
            fmt(m("per_flush.delete_ms"), "%.0f"), cat_text, fmt(m("disk.write_mb_s"), "%.0f"), pct(m("disk.util")), verdict,
        )
    )


def fmt(value, pattern):
    return "-" if value is None else pattern % value


def eval_path(obj, path):
    for part in path.split("."):
        if not isinstance(obj, dict):
            return None
        obj = obj.get(part)
    return obj


def markdown(results):
    lines = [
        "| step | variant | round | dead % at start | drain tx/s (outside stack snapshots) | first / second half | window | dead % | tx/s | perf overhead | CPU cores | us/tx | hottest thread | committer busy | commit | merge | apply | wait committer | tx/flush | log rec | commit (perf) | delete scan | sql plan | full stacks | disk MB/s |",
        "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    for r in results:
        role = r.get("role_run") or {}
        windows = [w for w in r["windows"] if w.get("tps")] or [{}]
        for w in windows:
            cats = (w.get("perf") or {}).get("categories") or {}
            lines.append("| %s |" % " | ".join(str(x) for x in (
                r.get("step"), role.get("variant") or "-", role.get("round"),
                fmt(r["tables_before"].get("dead_pct"), "%.1f"), "%s (%s)" % (k(role.get("records_per_s")), k(r.get("tps_outside_stacks"))),
                "%s / %s" % (k(role.get("first_half_records_per_s")), k(role.get("second_half_records_per_s"))),
                w.get("name", "-") + ((" reading source" if w.get("reader_growing") else " spool tail") if r.get("live_records") and w else ""), fmt(w.get("dead_pct"), "%.1f"), k(w.get("tps")), pct(w.get("perf_overhead_estimate")),
                fmt(w.get("cpu_cores"), "%.1f"), fmt(w.get("cpu_us_per_tx"), "%.0f"), pct(w.get("hottest_thread_share")),
                pct(eval_path(w, "committer.busy")), pct(eval_path(w, "committer.commit")), pct(eval_path(w, "committer.merge")),
                pct(eval_path(w, "applying.apply")), pct(eval_path(w, "applying.wait_committer")), fmt(eval_path(w, "per_flush.tx"), "%.0f"),
                pct(cats.get("log_records")), pct(cats.get("commit")), pct(cats.get("delete_scan")), pct(cats.get("sql_plan")), pct((w.get("perf") or {}).get("unwound")), fmt(eval_path(w, "disk.write_mb_s"), "%.0f"),
            )))
    groups = {}
    for r in results:
        key = "%s/%s" % (r.get("step"), (r.get("role_run") or {}).get("variant") or "-")
        groups.setdefault(key, []).append(r)
    lines.append("")
    lines.append("Where the time goes (shares of wall time in the last window of each run, mean over rounds):")
    lines.append("")
    for key, items in groups.items():
        lines.append(breakdown(key, items))
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description="Summarise ceiling_profile.sh step directories")
    parser.add_argument("dirs", nargs="+")
    parser.add_argument("--json", default=None, help="where to write the combined JSON (default: DIR/ceiling/summary.json for one DIR)")
    args = parser.parse_args()
    results, problems = [], []
    for directory in args.dirs:
        res, unmatched, extra = step(directory)
        results.extend(res)
        if unmatched:
            problems.append("%s: drain runs without a profile: %s" % (directory, ", ".join(unmatched)))
        if extra:
            problems.append("%s: profiles without a drain run: %s" % (directory, ", ".join(extra)))
        runs_dir = os.path.join(directory, "ceiling", "runs")
        os.makedirs(runs_dir, exist_ok=True)
        for r in res:
            role = r.get("role_run") or {}
            name = "%s_%s" % (role.get("variant") or "run", role.get("round"))
            with open(os.path.join(runs_dir, name + ".json"), "w", encoding="utf-8") as handle:
                json.dump(r, handle, indent=1)
    out = args.json or (os.path.join(args.dirs[0], "ceiling", "summary.json") if len(args.dirs) == 1 else None)
    if out:
        with open(out, "w", encoding="utf-8") as handle:
            json.dump({"runs": results, "problems": problems}, handle, indent=1)
    sys.stdout.write(markdown(results))
    for problem in problems:
        sys.stdout.write("\nPROBLEM: %s\n" % problem)
    unmatched_any = any("without a profile" in p for p in problems)
    return 1 if unmatched_any or not results else 0


if __name__ == "__main__":
    sys.exit(main())
