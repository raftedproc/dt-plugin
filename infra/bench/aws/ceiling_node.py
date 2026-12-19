#!/usr/bin/env python3

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time

IGNORED_DISKS = ("loop", "ram", "zram", "sr", "fd", "dm-", "md")
RUNNING_STATES = ("RUNNING", "BACKPRESSURE", "CONNECTING")
STOP = {"flag": False}
CHILDREN = set()
CHILDREN_LOCK = threading.Lock()


def on_signal(_signum, _frame):
    STOP["flag"] = True


def mariadb(sql, timeout=20):
    try:
        proc = subprocess.run(
            ["mariadb", "-N", "-B", "-e", sql],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return None
    if proc.returncode != 0:
        return None
    return proc.stdout


def read_cdc():
    out = mariadb("SELECT 'hold', @@global.duckdb_cdc_apply_hold; SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'")
    if out is None:
        return None
    status = {}
    for line in out.splitlines():
        key, sep, value = line.partition("\t")
        if sep:
            status[key] = value
    if "hold" not in status:
        return None
    return status


def as_int(status, key):
    try:
        return int(status.get(key, 0) or 0)
    except ValueError:
        return 0


def hold_on(status):
    return str(status.get("hold", "")).upper() in ("1", "ON", "TRUE")


def mariadbd_pid():
    try:
        out = subprocess.run(["pidof", "mariadbd"], stdout=subprocess.PIPE, text=True, timeout=10).stdout.split()
    except (OSError, subprocess.TimeoutExpired):
        return None
    return out[0] if out else None


def proc_threads(pid):
    base = f"/proc/{pid}/task"
    threads = {}
    try:
        tids = os.listdir(base)
    except OSError:
        return threads
    for tid in tids:
        try:
            with open(f"{base}/{tid}/stat", encoding="utf-8") as handle:
                fields = handle.read().rsplit(")", 1)[1].split()
            with open(f"{base}/{tid}/comm", encoding="utf-8") as handle:
                comm = handle.read().strip()
        except (OSError, IndexError):
            continue
        threads[tid] = [comm, int(fields[11]) + int(fields[12])]
    return threads


def proc_cpu_ticks(pid):
    try:
        with open(f"/proc/{pid}/stat", encoding="utf-8") as handle:
            fields = handle.read().rsplit(")", 1)[1].split()
        return int(fields[11]) + int(fields[12])
    except (OSError, IndexError):
        return None


def proc_write_bytes(pid):
    try:
        with open(f"/proc/{pid}/io", encoding="utf-8") as handle:
            for line in handle:
                if line.startswith("write_bytes:"):
                    return int(line.split()[1])
    except OSError:
        return None
    return None


def host_cpu():
    with open("/proc/stat", encoding="utf-8") as handle:
        return [int(value) for value in handle.readline().split()[1:9]]


def disks():
    result = {}
    with open("/proc/diskstats", encoding="utf-8") as handle:
        for line in handle:
            fields = line.split()
            if len(fields) > 12 and not fields[2].startswith(IGNORED_DISKS):
                result[fields[2]] = [int(fields[5]), int(fields[9]), int(fields[12])]
    return result


def file_size(path):
    try:
        return os.path.getsize(path)
    except OSError:
        return None


def expected_tables(args):
    stored = stored_rows()
    return {"stored": stored, "live": {name: args.table_rows for name in stored}, "live_source": "table_size"}


def table_state(database):
    state = {"stored": stored_rows(), "live": {}}
    names = mariadb(
        "SELECT table_name FROM information_schema.tables WHERE table_schema='%s' AND table_name LIKE 'sbtest%%' ORDER BY table_name"
        % database
    )
    for name in (names or "").split():
        value = mariadb(f"SELECT COUNT(*) FROM `{database}`.`{name}`", timeout=120)
        if value and value.strip().isdigit():
            state["live"][name] = int(value.strip())
    return state


def stored_rows():
    out = mariadb(
        "SELECT run_in_duckdb('SELECT string_agg(table_name || ''='' || estimated_size, '','') "
        "FROM duckdb_tables() WHERE table_name LIKE ''sbtest%''')"
    )
    if not out:
        return {}
    return {name: int(value) for name, value in re.findall(r"(sbtest\d+)=(\d+)", out)}


def variables():
    out = mariadb("SHOW GLOBAL VARIABLES LIKE 'duckdb%'") or ""
    result = {}
    for line in out.splitlines():
        key, sep, value = line.partition("\t")
        if sep and "password" not in key:
            result[key] = value
    return result


def read_text(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read()
    except OSError:
        return None


def which(name):
    return shutil.which(name)


def stack_tool(choice):
    if choice in ("gdb", "eu-stack"):
        return choice if which(choice) else None
    if choice == "none":
        return None
    return "eu-stack" if which("eu-stack") else None


def take_stack(tool, pid, path, timeout):
    if tool == "eu-stack":
        argv = ["eu-stack", "-p", str(pid)]
    else:
        argv = ["gdb", "-batch", "-nx", "-p", str(pid), "-ex", "set pagination off", "-ex", "thread apply all bt 40"]
    started = time.time()
    try:
        proc = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout)
        output, rc = proc.stdout, proc.returncode
    except subprocess.TimeoutExpired as exc:
        output = (exc.stdout or "") if isinstance(exc.stdout, str) else ""
        rc = "timeout"
    usable = stack_usable(tool, rc, output)
    if rc != 0:
        try:
            os.kill(int(pid), signal.SIGCONT)
        except (OSError, ValueError):
            pass
    ended = time.time()
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(output)
    return {"tool": tool, "file": os.path.basename(path), "start": round(started, 3), "end": round(ended, 3), "rc": rc, "usable": usable}


def stack_usable(tool, rc, output):
    if rc == 0:
        return True
    if tool == "eu-stack" and rc == 1:
        return len(re.findall(r"^TID \d+:", output, re.M)) >= 2
    return False


class Perf:
    def __init__(self, args, path, pid, seconds):
        argv = [args.perf_bin, "record", "--no-buildid", "-e", args.perf_event, "-F", str(args.perf_hz), "-p", str(pid), "-o", path]
        if args.callgraph == "dwarf":
            argv[2:2] = ["--call-graph", f"dwarf,{args.dwarf_stack}"]
        elif args.callgraph == "fp":
            argv[2:2] = ["-g"]
        argv += ["--", "sleep", str(seconds)]
        self.path = path
        self.started = time.time()
        self.log = open(path + ".log", "w", encoding="utf-8")
        self.proc = subprocess.Popen(argv, stdout=self.log, stderr=subprocess.STDOUT)
        self.ended = None

    def poll(self):
        if self.ended is None and self.proc.poll() is not None:
            self.ended = time.time()
            self.log.close()
        return self.ended is not None

    def kill(self):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGINT)
            try:
                self.proc.wait(timeout=60)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        self.poll()


def sample(pid, status, args):
    return {
        "t": round(time.time(), 3),
        "status": status,
        "threads": proc_threads(pid),
        "proc_ticks": proc_cpu_ticks(pid),
        "proc_write_bytes": proc_write_bytes(pid),
        "host_cpu": host_cpu(),
        "disks": disks(),
        "wal_bytes": file_size(os.path.join(args.datadir, "__duckdb.db.wal")),
        "db_bytes": file_size(os.path.join(args.datadir, "__duckdb.db")),
    }


def run_episode(args, index, armed, release_t):
    directory = os.path.join(args.out, "ep-%03d" % index)
    os.makedirs(directory, exist_ok=True)
    pid = armed["pid"]
    applied0 = as_int(armed["status"], "Duckdb_cdc_applied")
    live = args.live_records > 0
    pending0 = args.live_records if live else max(as_int(armed["status"], "Duckdb_cdc_pending_records"), 1)
    episode = {
        "index": index,
        "pid": pid,
        "release_t": round(release_t, 3),
        "armed_t": armed["t"],
        "applied0": applied0,
        "pending0": pending0,
        "cnf": armed["cnf"],
        "settings": armed["settings"],
        "tables_before": armed["tables"],
        "release_seen_late": bool(armed.get("late")),
        "live_records": args.live_records,
        "windows": [],
        "stacks": [],
        "clk_tck": os.sysconf("SC_CLK_TCK"),
        "ncpu": os.cpu_count(),
        "end_reason": None,
        "config": {
            "windows": args.windows,
            "perf_s": args.perf_s,
            "perf_hz": args.perf_hz,
            "callgraph": args.callgraph,
            "perf_event": args.perf_event,
            "stacks": args.stacks,
            "stack_at": args.stack_at,
            "stack_gap": args.stack_gap,
            "tables_every": args.tables_every,
        },
    }
    tool = stack_tool(args.stack_tool)
    pending_windows = sorted(args.windows)
    perf = None
    current = None
    last_stack = 0.0
    last_tables = 0.0
    lost_since = None
    stopped_since = None
    last_applied = (applied0, release_t)
    samples_path = os.path.join(directory, "samples.jsonl")
    with open(samples_path, "w", encoding="utf-8") as samples:
        armed_sample = sample(pid, armed["status"], args)
        armed_sample["t"] = round(release_t, 3)
        armed_sample["phase"] = "release"
        samples.write(json.dumps(armed_sample) + "\n")
        next_tick = time.time()
        while True:
            next_tick += args.interval
            if perf is not None and perf.poll():
                current["end"] = round(perf.ended, 3)
                current["perf_rc"] = perf.proc.returncode
                episode["windows"].append(current)
                perf, current = None, None
            status = read_cdc()
            now = time.time()
            if status is None or mariadbd_pid() != pid:
                lost_since = lost_since or now
                if now - lost_since > args.lost_after:
                    episode["end_reason"] = "server_lost"
                    break
            else:
                lost_since = None
                record = sample(pid, status, args)
                if args.tables_every and perf is None and now - last_tables >= args.tables_every:
                    record["stored"] = stored_rows()
                    last_tables = now
                samples.write(json.dumps(record) + "\n")
                samples.flush()
                applied = as_int(status, "Duckdb_cdc_applied")
                fraction = (applied - applied0) / pending0
                if status.get("Duckdb_cdc_state") == "ERROR":
                    episode["end_reason"] = "cdc_error: " + status.get("Duckdb_cdc_error", "")
                    break
                pending = as_int(status, "Duckdb_cdc_pending_records")
                if applied != last_applied[0]:
                    last_applied = (applied, now)
                if live:
                    if status.get("Duckdb_cdc_state") not in RUNNING_STATES:
                        stopped_since = stopped_since or now
                        if now - stopped_since > args.lost_after:
                            episode["end_reason"] = "cdc_stopped"
                            break
                    else:
                        stopped_since = None
                    if pending == 0 and applied - applied0 >= 0.9 * pending0:
                        episode["end_reason"] = "drained"
                        break
                    if pending == 0 and now - last_applied[1] > args.live_idle:
                        episode["end_reason"] = "idle"
                        break
                elif pending == 0 or applied - applied0 >= pending0:
                    episode["end_reason"] = "drained"
                    break
                if perf is None and pending_windows and fraction >= pending_windows[0]:
                    start_fraction = pending_windows.pop(0)
                    name = "w%d" % (len(episode["windows"]) + 1)
                    current = {
                        "name": name,
                        "planned_fraction": start_fraction,
                        "fraction": round(fraction, 4),
                        "file": None,
                        "stored_rows": stored_rows() if args.window_tables else {},
                    }
                    if args.perf:
                        path = os.path.join(directory, name + ".perf.data")
                        current["file"] = os.path.basename(path)
                        perf = Perf(args, path, pid, args.perf_s)
                        current["start"] = round(perf.started, 3)
                    else:
                        current["start"] = round(time.time(), 3)
                        current["end"] = round(time.time() + args.perf_s, 3)
                        episode["windows"].append(current)
                        current = None
                if (
                    tool
                    and perf is None
                    and not pending_windows
                    and len(episode["stacks"]) < args.stacks
                    and fraction >= args.stack_at
                    and now - last_stack >= args.stack_gap
                ):
                    path = os.path.join(directory, "stack-%d.txt" % (len(episode["stacks"]) + 1))
                    entry = take_stack(tool, pid, path, args.stack_timeout)
                    entry["fraction"] = round(fraction, 4)
                    episode["stacks"].append(entry)
                    last_stack = time.time()
                    next_tick = time.time()
            if now - release_t > args.episode_max:
                episode["end_reason"] = "episode_max"
                break
            if STOP["flag"] or os.path.exists(os.path.join(args.out, "stop")):
                episode["end_reason"] = "stopped"
                break
            delay = next_tick - time.time()
            if delay > 0:
                time.sleep(delay)
            else:
                next_tick = time.time()
    if perf is not None:
        perf.kill()
        current["cut_at_end"] = True
        current["end"] = round(perf.ended or time.time(), 3)
        current["perf_rc"] = perf.proc.returncode
        episode["windows"].append(current)
    episode["end_t"] = round(time.time(), 3)
    episode["stack_tool"] = tool
    with open(os.path.join(directory, "episode.json"), "w", encoding="utf-8") as handle:
        json.dump(episode, handle, indent=1)
    return episode


def watch(args):
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    os.makedirs(args.out, exist_ok=True)
    stop_file = os.path.join(args.out, "stop")
    log = open(os.path.join(args.out, "watch.events"), "a", encoding="utf-8")

    def note(text):
        log.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), text))
        log.flush()

    note("watching min_backlog=%d live_records=%d windows=%s perf=%s stacks=%d tool=%s" % (
        args.min_backlog, args.live_records, args.windows, args.perf, args.stacks, stack_tool(args.stack_tool)))
    index = 0
    armed = None
    previous = {"active": None, "pid": None}
    while not STOP["flag"] and not os.path.exists(stop_file) and index < args.max_episodes:
        status = read_cdc()
        if status is None:
            if armed:
                note("server unreachable, disarmed")
            armed = None
            previous["active"] = False
            time.sleep(args.idle_poll)
            continue
        pid = mariadbd_pid()
        pending = as_int(status, "Duckdb_cdc_pending_records")
        if args.live_records > 0:
            active = bool(pid) and not hold_on(status) and status.get("Duckdb_cdc_state") in RUNNING_STATES
            started = active and (previous["active"] is False or (previous["active"] is True and pid != previous["pid"]))
            previous["active"], previous["pid"] = active, pid
            if started:
                armed = {"pid": pid, "t": round(time.time(), 3), "status": status, "cnf": read_text(args.drain_cnf),
                         "settings": variables(), "tables": expected_tables(args) if args.tables else {}}
                index += 1
                note("episode %d started pid=%s applied=%s" % (index, pid, status.get("Duckdb_cdc_applied")))
                episode = run_episode(args, index, armed, armed["t"])
                if episode["end_reason"] in ("idle", "cdc_stopped", "server_lost", "stopped") and episode["windows"] == []:
                    shutil.rmtree(os.path.join(args.out, "ep-%03d" % index), ignore_errors=True)
                    note("episode %d discarded: %s before the first window" % (index, episode["end_reason"]))
                    index -= 1
                else:
                    note("episode %d ended: %s" % (index, episode["end_reason"]))
                armed = None
                continue
            time.sleep(args.idle_poll)
            continue
        if hold_on(status) and pending >= args.min_backlog and status.get("Duckdb_cdc_state") in RUNNING_STATES:
            if armed is None or armed["pid"] != pid:
                armed = {
                    "pid": pid,
                    "t": round(time.time(), 3),
                    "cnf": read_text(args.drain_cnf),
                    "settings": variables(),
                    "tables": table_state(args.database) if args.tables else {},
                    "status": status,
                }
                note("armed pid=%s pending=%d" % (pid, pending))
                after = read_cdc()
                if after is not None and not hold_on(after) and mariadbd_pid() == pid:
                    armed["late"] = True
                    index += 1
                    note("episode %d released while the tables were read, pid=%s" % (index, pid))
                    episode = run_episode(args, index, armed, time.time())
                    note("episode %d ended: %s" % (index, episode["end_reason"]))
                    armed = None
                    continue
                if after is not None and hold_on(after):
                    armed["status"] = after
                time.sleep(args.armed_poll)
                continue
            armed["status"] = status
            time.sleep(args.armed_poll)
            continue
        if armed is not None and not hold_on(status) and armed["pid"] == pid:
            index += 1
            note("episode %d released pid=%s pending=%s" % (index, pid, armed["status"].get("Duckdb_cdc_pending_records")))
            episode = run_episode(args, index, armed, time.time())
            note("episode %d ended: %s" % (index, episode["end_reason"]))
            armed = None
            continue
        if armed is not None and armed["pid"] != pid:
            armed = None
        time.sleep(args.idle_poll)
    note("watcher exits")
    return 0


def short_symbol(sym):
    sym = sym.replace("(anonymous namespace)", "{anon}")
    depth = 0
    for index, char in enumerate(sym):
        if char == "<":
            depth += 1
        elif char == ">":
            depth = max(0, depth - 1)
        elif char == "(" and depth == 0 and index > 0:
            return sym[:index]
    return sym


def fold(script_text_lines):
    counts = {}
    header = None
    frames = []

    def flush():
        if header is not None and frames:
            key = ";".join([header] + list(reversed(frames)))
            counts[key] = counts.get(key, 0) + 1

    for line in script_text_lines:
        if not line.strip():
            flush()
            header, frames = None, []
            continue
        if line[0] not in " \t":
            flush()
            frames = []
            digits = [token for token in line.split() if token.isdigit()]
            header = "tid-" + (digits[-1] if digits else "unknown")
            continue
        body = line.strip()
        match = re.match(r"^[0-9a-fA-F]+\s+(.*?)\s+\((.*)\)$", body)
        if match:
            sym, dso = match.group(1), match.group(2)
        else:
            sym, dso = body, ""
        sym = re.sub(r"\+0x[0-9a-fA-F]+$", "", sym)
        sym = short_symbol(sym)
        if sym in ("[unknown]", ""):
            sym = "[%s]" % os.path.basename(dso) if dso else "[unknown]"
        frames.append(sym.replace(";", ":"))
    flush()
    return counts


def kill_group(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except OSError:
        pass


def child(argv, stderr=subprocess.PIPE):
    proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=stderr, text=True, errors="replace", start_new_session=True)
    with CHILDREN_LOCK:
        CHILDREN.add(proc)
    return proc


def release(proc):
    with CHILDREN_LOCK:
        CHILDREN.discard(proc)


def kill_children():
    with CHILDREN_LOCK:
        procs = list(CHILDREN)
    for proc in procs:
        kill_group(proc)


def on_finalize_signal(signum, _frame):
    kill_children()
    os._exit(128 + signum)


def finalize_file(args, entry, data):
    base = data[: -len(".perf.data")]
    item = {"episode": entry, "file": os.path.basename(data), "bytes": file_size(data)}
    started = time.time()
    proc = child([args.perf_bin, "report", "-i", data, "--stdio", "--no-inline", "--no-children",
                  "--sort", "dso,sym", "-g", "none", "--percent-limit", "0.3"])
    try:
        out, err = proc.communicate(timeout=args.file_timeout)
        with open(base + ".self.txt", "w", encoding="utf-8") as handle:
            handle.write(out if proc.returncode == 0 else err)
        item["report"] = proc.returncode
    except subprocess.TimeoutExpired:
        kill_group(proc)
        proc.communicate()
        item["report"] = "timeout"
    finally:
        release(proc)
    proc = child([args.perf_bin, "script", "-i", data, "--no-inline", "-F", "comm,tid,ip,sym,dso"], subprocess.DEVNULL)
    timer = threading.Timer(args.file_timeout, kill_group, (proc,))
    timer.start()
    try:
        counts = fold(proc.stdout)
        proc.wait()
    finally:
        timer.cancel()
        release(proc)
    if proc.returncode == 0:
        with open(base + ".folded", "w", encoding="utf-8") as handle:
            for key, value in sorted(counts.items(), key=lambda kv: -kv[1]):
                handle.write(f"{key} {value}\n")
        item["folded_stacks"] = len(counts)
        item["folded_samples"] = sum(counts.values())
    item["script"] = proc.returncode
    item["seconds"] = round(time.time() - started, 1)
    if not args.keep_data and proc.returncode == 0 and item.get("folded_samples"):
        os.remove(data)
        item["data_removed"] = True
    return item


def finalize(args):
    signal.signal(signal.SIGTERM, on_finalize_signal)
    signal.signal(signal.SIGINT, on_finalize_signal)
    try:
        return finalize_all(args)
    finally:
        kill_children()


def finalize_all(args):
    jobs = []
    for entry in sorted(os.listdir(args.out)):
        directory = os.path.join(args.out, entry)
        if entry.startswith("ep-") and os.path.isdir(directory):
            for name in sorted(os.listdir(directory)):
                if name.endswith(".perf.data"):
                    jobs.append((entry, os.path.join(directory, name)))
    started = time.time()
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        items = list(pool.map(lambda job: finalize_file(args, *job), jobs))
    report = {"files": items, "seconds": round(time.time() - started, 1), "jobs": args.jobs}
    with open(os.path.join(args.out, "finalize.json"), "w", encoding="utf-8") as handle:
        json.dump(report, handle, indent=1)
    failed = [i["file"] for i in items if i.get("script") != 0]
    print(json.dumps({"finalized": len(items), "failed": failed, "seconds": report["seconds"]}))
    return 1 if failed else 0


def fractions(text):
    values = [float(v) for v in text.replace(",", " ").split()]
    for value in values:
        if not 0 <= value < 1:
            raise argparse.ArgumentTypeError(f"window fraction {value} is not in [0, 1)")
    return values


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    w = sub.add_parser("watch")
    w.add_argument("--out", required=True)
    w.add_argument("--min-backlog", type=int, required=True)
    w.add_argument("--windows", type=fractions, default=[0.1, 0.55])
    w.add_argument("--perf", type=int, default=1)
    w.add_argument("--perf-s", type=int, default=20)
    w.add_argument("--perf-hz", type=int, default=99)
    w.add_argument("--perf-event", default="cpu-clock")
    w.add_argument("--perf-bin", default="perf")
    w.add_argument("--callgraph", choices=["dwarf", "fp", "none"], default="dwarf")
    w.add_argument("--dwarf-stack", type=int, default=16384)
    w.add_argument("--stacks", type=int, default=3)
    w.add_argument("--stack-at", type=float, default=0.85)
    w.add_argument("--stack-gap", type=float, default=5.0)
    w.add_argument("--stack-tool", choices=["auto", "gdb", "eu-stack", "none"], default="auto")
    w.add_argument("--stack-timeout", type=int, default=120)
    w.add_argument("--tables", type=int, default=1)
    w.add_argument("--window-tables", type=int, default=1)
    w.add_argument("--tables-every", type=float, default=10.0)
    w.add_argument("--database", default="cdc_bench")
    w.add_argument("--datadir", default="/var/lib/mysql")
    w.add_argument("--drain-cnf", default="/etc/mysql/mariadb.conf.d/z95-drain.cnf")
    w.add_argument("--interval", type=float, default=1.0)
    w.add_argument("--idle-poll", type=float, default=0.5)
    w.add_argument("--armed-poll", type=float, default=0.2)
    w.add_argument("--lost-after", type=float, default=10.0)
    w.add_argument("--episode-max", type=float, default=3600.0)
    w.add_argument("--max-episodes", type=int, default=64)
    w.add_argument("--live-records", type=int, default=0)
    w.add_argument("--live-idle", type=float, default=30.0)
    w.add_argument("--table-rows", type=int, default=10000000)
    f = sub.add_parser("finalize")
    f.add_argument("--out", required=True)
    f.add_argument("--file-timeout", type=int, default=900)
    f.add_argument("--keep-data", type=int, default=0)
    f.add_argument("--jobs", type=int, default=4)
    f.add_argument("--perf-bin", default="perf")
    args = parser.parse_args()
    if args.command == "watch":
        return watch(args)
    return finalize(args)


if __name__ == "__main__":
    sys.exit(main())
