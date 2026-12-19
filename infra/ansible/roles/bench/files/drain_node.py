#!/usr/bin/env python3
"""Restore a replica datadir snapshot, drain the CDC backlog and report.

Runs on the replica as root. The Ansible drain action creates the snapshot
with apply_hold=ON, then calls this script once per run.

R11: the datadir is replaced without ever leaving the replica without one.
The snapshot is copied to a staging directory first, the running server is
stopped, the old datadir is renamed aside (atomic, same filesystem) and only
then the staging copy is renamed into place. Any failure -- a full disk, a read
error, SIGTERM from the Ansible timeout -- restores the previous datadir, so an
interrupted drain cannot destroy the replica the way the old
`rmtree(datadir)` + `copytree()` sequence did.

R12: the DuckDB CDC counters are cumulative, so every wait below compares the
delta against the value read right after the server started with the restored
datadir. --target-records is the number of records this fill produced, not a
cumulative threshold.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import time

STAGING_SUFFIX = ".cdc-drain-new"
BACKUP_SUFFIX = ".cdc-drain-backup"
SPACE_MARGIN = 1 << 30  # 1 GiB of headroom on top of the snapshot size


class Terminated(Exception):
    pass


def terminate(signum, _frame):
    raise Terminated(f"terminated by signal {signal.Signals(signum).name}")


def kill_group(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    proc.wait()


def run(argv, check=True, stdin=None, timeout=None):
    proc = subprocess.Popen(
        argv,
        stdin=subprocess.PIPE if stdin is not None else None,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        out, err = proc.communicate(stdin, timeout=timeout)
    except BaseException:
        kill_group(proc)
        raise
    if check and proc.returncode != 0:
        raise RuntimeError(f"{' '.join(argv)} failed: {err.strip()}")
    return subprocess.CompletedProcess(argv, proc.returncode, out, err)


def query(sql):
    return run(["mariadb", "-N", "-B", "-e", sql], check=False).stdout.strip()


def parse_status(text):
    result = {}
    for line in text.splitlines():
        if "\t" in line:
            key, value = line.split("\t", 1)
            result[key] = value
    return result


def status():
    return parse_status(query("SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'"))


PROGRESS_SQL = "; ".join(
    f"SHOW GLOBAL STATUS LIKE '{name}'" for name in ("Duckdb_cdc_state", "Duckdb_cdc_received", "Duckdb_cdc_applied")
)


def progress():
    state = parse_status(query(PROGRESS_SQL))
    if state.get("Duckdb_cdc_state") == "ERROR":
        raise RuntimeError(status().get("Duckdb_cdc_error", "CDC error"))
    return state


def variables():
    result = {}
    for line in query("SHOW GLOBAL VARIABLES LIKE 'duckdb%'").splitlines():
        if "\t" in line:
            key, value = line.split("\t", 1)
            result[key] = value
    return result


def counter_deltas(before, after):
    deltas = {}
    for key, value in after.items():
        try:
            deltas[key] = int(value) - int(before.get(key, 0) or 0)
        except ValueError:
            continue
    return deltas


def requested_settings(extra_cnf):
    settings = {}
    for line in extra_cnf.split(";"):
        name, _, value = line.strip().partition("=")
        name = name.strip().replace("-", "_")
        if name.startswith("duckdb_"):
            settings[name] = value.strip().upper()
    return settings


FLAGS = {"ON": "ON", "TRUE": "ON", "1": "ON", "OFF": "OFF", "FALSE": "OFF", "0": "OFF"}
SIZE_UNITS = {"K": 1, "M": 2, "G": 3, "T": 4}


def normal_value(value):
    text = str(value if value is not None else "").strip().upper()
    if len(text) > 1 and text[-1] in SIZE_UNITS and text[:-1].isdigit():
        return str(int(text[:-1]) * 1024 ** SIZE_UNITS[text[-1]])
    return text


def same_value(wanted, actual):
    wanted, actual = normal_value(wanted), normal_value(actual)
    if wanted in FLAGS and actual in FLAGS:
        return FLAGS[wanted] == FLAGS[actual]
    return wanted == actual


def switch_report(requested, settings, deltas):
    report = {}
    for name, wanted in requested.items():
        if not name.startswith("duckdb_cdc_exp_"):
            continue
        short = name[len("duckdb_cdc_exp_"):]
        report[short] = {
            "requested": wanted,
            "in_effect": settings.get(name),
            "runs": deltas.get(f"Duckdb_cdc_{short}_runs"),
        }
    return report


def end_time(samples, target):
    if samples and samples[0][1] >= target:
        return samples[0][0]
    for (ta, aa), (tb, ab) in zip(samples, samples[1:]):
        if ab >= target > aa:
            return ta + (tb - ta) * (target - aa) / (ab - aa)
    return samples[-1][0]


def longest_no_progress(samples):
    longest = current = 0.0
    for (ta, aa), (tb, ab) in zip(samples, samples[1:]):
        if ab == aa:
            current += tb - ta
            longest = max(longest, current)
        else:
            current = 0.0
    return longest


def half_rates(samples, applied0, count, elapsed):
    if not count:
        return None, None, None
    half = end_time(samples, applied0 + count / 2)
    first = count / 2 / max(half, 0.001)
    second = count / 2 / max(elapsed - half, 0.001)
    return half, round(first), round(second)


def start_cdc(poll):
    query("SET GLOBAL duckdb_cdc_enabled=ON")
    ready = time.time() + 900
    while True:
        state = status()
        if state.get("Duckdb_cdc_state") == "ERROR":
            raise RuntimeError(state.get("Duckdb_cdc_error", "CDC error"))
        if state.get("Duckdb_cdc_state") in ("CONNECTING", "RUNNING", "BACKPRESSURE"):
            return state
        if time.time() > ready:
            raise RuntimeError(f"CDC did not start: state {state.get('Duckdb_cdc_state')}")
        time.sleep(poll)


def source_phase(samples, reader, applied0, count):
    first_received = reader[0][1]
    total = reader[-1][1] - first_received
    done = next((t for t, value in reader if value - first_received >= 0.99 * total), reader[-1][0]) if total > 0 else 0.0
    applied_then = max((value for t, value in samples if t <= done), default=applied0)
    return {
        "from_source": True,
        "reader_secs": round(done, 3),
        "reader_records_per_s": round(0.99 * total / done) if done > 0 else None,
        "source_phase_records_per_s": round((applied_then - applied0) / done) if done > 0 else None,
        "source_phase_share": round((applied_then - applied0) / count, 3) if count else None,
    }


def kill_checkpoint_queries():
    ids = query("SELECT id FROM information_schema.processlist WHERE info LIKE 'SELECT duckdb_checkpoint(%'").split()
    for conn in ids:
        query(f"KILL QUERY {int(conn)}")
    return ids


def checkpoint(timeout):
    try:
        proc = run(["mariadb", "-N", "-B", "-e", "SELECT duckdb_checkpoint(1)"], check=False, timeout=timeout)
    except subprocess.TimeoutExpired:
        killed = kill_checkpoint_queries()
        raise RuntimeError(
            f"duckdb_checkpoint(1) did not finish in {timeout}s; KILL QUERY sent to "
            + (f"connection {', '.join(killed)}" if killed else "no connection, none was found in the processlist")
        ) from None
    out = proc.stdout.strip()
    if proc.returncode != 0 or not out.startswith("size_before="):
        raise RuntimeError("duckdb_checkpoint(1) failed: " + (proc.stderr.strip() or out or f"rc {proc.returncode}"))
    return out


CONTENTION_COUNTERS = (
    "Duckdb_cdc_compactions",
    "Duckdb_cdc_compaction_failures",
    "Duckdb_cdc_compaction_rounds",
    "Duckdb_cdc_position_compactions",
    "Duckdb_cdc_background_checkpoints",
    "Duckdb_cdc_background_checkpoint_failures",
    "Duckdb_cdc_vacuum_checkpoints",
    "Duckdb_cdc_vacuum_checkpoint_failures",
)


def checkpoint_contention(before, after):
    deltas = {name: delta for name, delta in counter_deltas(before, after).items() if name in CONTENTION_COUNTERS}
    report = dict(deltas)
    report["compaction_phase_before"] = int(before.get("Duckdb_cdc_compaction_phase", 0) or 0)
    report["compaction_phase_after"] = int(after.get("Duckdb_cdc_compaction_phase", 0) or 0)
    contended = any(deltas.values()) or bool(report["compaction_phase_before"] or report["compaction_phase_after"])
    return contended, report


def require_healthy(held, after):
    if not after:
        raise RuntimeError("no CDC status after the checkpoint")
    if after.get("Duckdb_cdc_state") == "ERROR":
        raise RuntimeError("CDC state ERROR after the checkpoint: " + after.get("Duckdb_cdc_error", ""))
    failures = int(after.get("Duckdb_cdc_commit_failures", 0) or 0) - int(held.get("Duckdb_cdc_commit_failures", 0) or 0)
    if failures:
        raise RuntimeError(f"{failures} CDC commit failure(s) between the hold release and the end of the checkpoint")


def file_bytes(path):
    try:
        return os.path.getsize(path)
    except OSError:
        return 0


def written_bytes(pid):
    with open(f"/proc/{pid}/io", encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("write_bytes:"):
                return int(line.split()[1])
    raise RuntimeError(f"no write_bytes in /proc/{pid}/io")


IGNORED_DISKS = ("loop", "ram", "zram", "sr", "fd")


def host_sample():
    with open("/proc/stat", encoding="utf-8") as handle:
        values = [int(value) for value in handle.readline().split()[1:9]]
    disks = {}
    with open("/proc/diskstats", encoding="utf-8") as handle:
        for line in handle:
            fields = line.split()
            if len(fields) > 12 and not fields[2].startswith(IGNORED_DISKS):
                disks[fields[2]] = int(fields[12])
    return {"time": time.monotonic(), "cpu": values, "disks": disks}


def window_stats(first, last, start_ts, started):
    seconds = max(last["time"] - first["time"], 0.001)
    ticks = [b - a for a, b in zip(first["cpu"], last["cpu"])]
    total = max(sum(ticks), 1)
    idle = ticks[3] + ticks[4]
    steal = ticks[7] if len(ticks) > 7 else 0
    busy = {name: (value - first["disks"].get(name, value)) / (seconds * 1000) * 100 for name, value in last["disks"].items()}
    disk = max(busy, key=busy.get) if busy else None
    return {
        "start_ts": round(start_ts + first["time"] - started, 3),
        "end_ts": round(start_ts + last["time"] - started, 3),
        "seconds": round(seconds, 3),
        "cpu_busy_pct": round(100 * (total - idle) / total, 2),
        "cpu_steal_pct": round(100 * steal / total, 2),
        "disk_util_pct": round(min(busy[disk], 100.0), 1) if disk else 0.0,
        "disk": disk,
    }


def max_gap(samples):
    return max((tb - ta for (ta, _), (tb, _) in zip(samples, samples[1:])), default=0.0)


def cpu_seconds(pid):
    with open(f"/proc/{pid}/stat", encoding="utf-8") as handle:
        fields = handle.read().rsplit(")", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")


def thread_ticks(pid, proc_root):
    base = os.path.join(proc_root, str(pid), "task")
    threads = {}
    for tid in os.listdir(base):
        try:
            with open(os.path.join(base, tid, "stat"), encoding="utf-8") as handle:
                fields = handle.read().rsplit(")", 1)[1].split()
            with open(os.path.join(base, tid, "comm"), encoding="utf-8") as handle:
                comm = handle.read().strip()
        except (OSError, IndexError):
            continue
        threads[tid] = (comm, int(fields[11]) + int(fields[12]))
    return threads


def thread_report(first, last, alive, window_s, ticks_per_s, process_cpu_s, top=12):
    groups = {}
    appeared = 0
    for tid, (comm, ticks) in last.items():
        if tid in first:
            delta = ticks - first[tid][1]
        else:
            delta = ticks
            appeared += 1
        entry = groups.setdefault(comm, [0, 0])
        entry[0] += 1
        entry[1] += max(delta, 0)
    vanished = sum(1 for tid in last if tid not in alive)
    window = max(window_s, 0.001)
    ranked = sorted(groups.items(), key=lambda item: item[1][1], reverse=True)
    rows = [
        {
            "name": name,
            "threads": count,
            "cpu_s": round(ticks / ticks_per_s, 3),
            "share": round(ticks / ticks_per_s / window, 3),
        }
        for name, (count, ticks) in ranked[:top]
    ]
    total = sum(ticks for _count, ticks in groups.values())
    other = sum(ticks for _name, (_count, ticks) in ranked[top:])
    return {
        "window_s": round(window_s, 3),
        "clk_tck": ticks_per_s,
        "total_cpu_s": round(total / ticks_per_s, 3),
        "total_share": round(total / ticks_per_s / window, 3),
        "other_cpu_s": round(other / ticks_per_s, 3),
        "process_cpu_s": round(process_cpu_s, 3),
        "unattributed_cpu_s": round(process_cpu_s - total / ticks_per_s, 3),
        "appeared": appeared,
        "vanished": vanished,
        "top": rows,
    }


def start_profiler(profile_dir, name, pid):
    os.makedirs(profile_dir, exist_ok=True)
    data = os.path.join(profile_dir, name + ".perf.data")
    proc = subprocess.Popen(
        ["perf", "record", "-F", "499", "-g", "-p", pid, "-o", data],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    deadline = time.time() + 15
    while not os.path.exists(data):
        if proc.poll() is not None:
            raise RuntimeError("perf record exited early: " + proc.stderr.read().strip())
        if time.time() > deadline:
            proc.kill()
            raise RuntimeError("perf record did not start")
        time.sleep(0.1)
    return proc, data


def stop_profiler(proc, data, profile_dir, name):
    proc.send_signal(signal.SIGINT)
    proc.wait(timeout=180)
    reports = {
        "threads": ["--no-children", "-g", "none", "--sort", "comm"],
        "symbols": ["--no-children", "-g", "none", "--sort", "comm,dso,sym"],
        "inclusive": ["--children", "-g", "none", "--sort", "sym"],
    }
    for suffix, extra in reports.items():
        out = run(["perf", "report", "-i", data, "--stdio", "--no-inline", "--percent-limit", "0.5", *extra], check=False)
        with open(os.path.join(profile_dir, f"{name}.{suffix}.txt"), "w", encoding="utf-8") as handle:
            handle.write(out.stdout if out.returncode == 0 else out.stderr)
    os.remove(data)


def wait_service(timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if run(["mariadb", "-N", "-B", "-e", "SELECT 1"], check=False).returncode == 0:
            return
        time.sleep(1)
    raise RuntimeError("MariaDB did not start")


def dir_size(path):
    total = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += os.lstat(os.path.join(root, name)).st_size
            except OSError:
                pass
    return total


def free_bytes(path):
    probe = os.path.abspath(path)
    while not os.path.exists(probe):
        parent = os.path.dirname(probe)
        if parent == probe:
            break
        probe = parent
    return shutil.disk_usage(probe).free


def stage_datadir(snapshot, datadir):
    """Copy the snapshot datadir to <datadir>.cdc-drain-new and return its path.

    Runs while MariaDB is still up: the source of the copy is the snapshot, so
    the live datadir is not touched. Leftovers of an interrupted run are pruned
    first; a backup left behind by a run that died between the two renames is
    put back before anything else happens.
    """
    source = os.path.join(snapshot, "mysql")
    if not os.path.isdir(source) or not os.listdir(source):
        raise RuntimeError(f"snapshot datadir is missing or empty: {source}")
    staging = datadir + STAGING_SUFFIX
    backup = datadir + BACKUP_SUFFIX
    if os.path.exists(backup):
        if os.path.exists(datadir):
            shutil.rmtree(backup)
        else:
            os.rename(backup, datadir)
    if os.path.exists(staging):
        shutil.rmtree(staging)
    needed = dir_size(source)
    free = free_bytes(datadir)
    if free < needed + SPACE_MARGIN:
        raise RuntimeError(
            f"not enough free space for the snapshot: need {needed + SPACE_MARGIN} bytes, "
            f"{free} available on {os.path.dirname(datadir) or '/'}"
        )
    run(["cp", "-a", "--reflink=auto", source, staging])
    return staging


def install_datadir(datadir, staging):
    """Swap the staged copy in and return the path of the previous datadir.

    `os.rename` on the same filesystem is atomic, so the datadir path never
    points at a half-written tree.
    """
    backup = datadir + BACKUP_SUFFIX
    if os.path.exists(backup):
        shutil.rmtree(backup)
    if os.path.exists(datadir):
        os.rename(datadir, backup)
    else:
        backup = ""
    try:
        os.rename(staging, datadir)
    except OSError:
        if backup:
            os.rename(backup, datadir)
        raise
    return backup


def restore_datadir(datadir, backup):
    if not backup or not os.path.exists(backup):
        return
    if os.path.exists(datadir):
        shutil.rmtree(datadir)
    os.rename(backup, datadir)


def drop_datadir_backup(backup):
    if backup and os.path.exists(backup):
        shutil.rmtree(backup, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--name", required=True)
    parser.add_argument(
        "--target-records",
        type=int,
        required=True,
        help="records this fill should produce (a delta, not a cumulative threshold)",
    )
    parser.add_argument("--snapshot", required=True, help="directory with mysql/ inside")
    parser.add_argument("--datadir", default="/var/lib/mysql")
    parser.add_argument("--config-dir", default="/etc/mysql/mariadb.conf.d")
    parser.add_argument("--service", default="mariadb")
    parser.add_argument("--extra-cnf", default="")
    parser.add_argument("--timeout", type=int, default=3600)
    parser.add_argument("--checkpoint-timeout", type=int, default=1800)
    parser.add_argument("--profile-dir", default="")
    parser.add_argument("--poll", type=float, default=0.05)
    parser.add_argument("--proc-root", default="/proc")
    parser.add_argument("--round", type=int, default=None)
    parser.add_argument("--position", type=int, default=None)
    parser.add_argument("--variant", default=None)
    parser.add_argument("--from-source", type=int, choices=(0, 1), default=0)
    parser.add_argument("--final-checkpoint", type=int, choices=(0, 1), default=1)
    args = parser.parse_args()

    result = {"name": args.name}
    if args.round is not None:
        result["round"] = args.round
    if args.position is not None:
        result["position"] = args.position
    if args.variant is not None:
        result["variant"] = args.variant
    backup = ""
    profiler = None
    signal.signal(signal.SIGTERM, terminate)
    try:
        staging = stage_datadir(args.snapshot, args.datadir)
        run(["systemctl", "stop", args.service])
        backup = install_datadir(args.datadir, staging)

        cnf_lines = ["[mariadbd]"] if args.from_source else ["[mariadbd]", "duckdb-cdc-apply-hold=ON"]
        cnf_lines.extend(line.strip() for line in args.extra_cnf.split(";") if line.strip())
        os.makedirs(args.config_dir, exist_ok=True)
        with open(os.path.join(args.config_dir, "z95-drain.cnf"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(cnf_lines) + "\n")

        run(["sh", "-c", "sync; echo 3 > /proc/sys/vm/drop_caches"], check=False)
        run(["sh", "-c", "cat " + args.datadir + "/__duckdb.db* " + args.datadir + "/duckdb_cdc/* > /dev/null 2>&1"], check=False)
        run(["systemctl", "start", args.service])
        wait_service(180)
        previous, backup = backup, ""
        drop_datadir_backup(previous)

        # R12: baseline for the delta waits. The counters are cumulative; with
        # the old "received >= target" comparison a replica that had been
        # running for a while satisfied it immediately.
        baseline = status() if args.from_source else start_cdc(1)
        applied0 = int(baseline.get("Duckdb_cdc_applied", 0) or 0)
        deadline = time.time() + args.timeout
        last_received = -1
        stable = 0
        state = baseline
        if not args.from_source:
            while time.time() < deadline:
                state = status()
                if state.get("Duckdb_cdc_state") == "ERROR":
                    raise RuntimeError(state.get("Duckdb_cdc_error", "CDC error"))
                received = int(state.get("Duckdb_cdc_received", 0) or 0)
                if received - applied0 >= args.target_records and received == last_received:
                    stable += 1
                    if stable >= 10:
                        break
                else:
                    stable = 0
                last_received = received
                time.sleep(1)
            else:
                raise RuntimeError(
                    f"the restored spool holds {last_received - applied0} unapplied records, "
                    f"expected at least {args.target_records}"
                )

        pid = run(["pidof", "mariadbd"]).stdout.split()[0]
        received = int(state.get("Duckdb_cdc_received", 0) or 0)
        settings = variables()
        requested = requested_settings(args.extra_cnf)
        mismatched = [name for name, wanted in requested.items() if not same_value(wanted, settings.get(name))]
        if mismatched:
            raise RuntimeError("settings not in effect: " + ", ".join(f"{name}={settings.get(name)}" for name in mismatched))
        profiler = start_profiler(args.profile_dir, args.name, pid) if args.profile_dir else None
        held = start_cdc(0.05) if args.from_source else state
        applied_held = int(held.get("Duckdb_cdc_applied", 0) or 0)
        cpu0 = cpu_seconds(pid)
        io0 = written_bytes(pid)
        host0 = host_sample()
        ticks_per_s = os.sysconf("SC_CLK_TCK")
        threads0 = thread_ticks(pid, args.proc_root)
        latest = dict(threads0)
        start_ts = time.time()
        started = time.monotonic()
        if args.from_source:
            applied0 = applied_held
            received = int(held.get("Duckdb_cdc_received", 0) or 0)
        else:
            query("SET GLOBAL duckdb_cdc_apply_hold=OFF")

        samples = [(0.0, applied_held)]
        reader = [(0.0, received)]
        while time.time() < deadline:
            polled_state = progress()
            polled = time.monotonic() - started
            applied = int(polled_state.get("Duckdb_cdc_applied", 0) or 0)
            samples.append((polled, applied))
            if args.from_source:
                now_received = int(polled_state.get("Duckdb_cdc_received", 0) or 0)
                if now_received != reader[-1][1]:
                    reader.append((polled, now_received))
                received = now_received
                if received - applied0 < 0.9 * args.target_records or polled - reader[-1][0] < 5:
                    time.sleep(args.poll)
                    continue
            if applied >= received:
                cpu1 = cpu_seconds(pid)
                io1 = written_bytes(pid)
                host1 = host_sample()
                threads1_at = time.monotonic()
                alive1 = thread_ticks(pid, args.proc_root)
                latest.update(alive1)
                threads1 = dict(latest)
                break
            time.sleep(args.poll)
        else:
            raise RuntimeError(f"apply did not drain {received - applied0} records in {args.timeout}s")
        state = status()

        wal = os.path.join(args.datadir, "__duckdb.db.wal")
        wal_before = file_bytes(wal)
        checkpoint_started = time.monotonic()
        checkpoint_report = checkpoint(args.checkpoint_timeout) if args.final_checkpoint else {"skipped": True}
        checkpointed = time.monotonic()
        cpu2 = cpu_seconds(pid)
        io2 = written_bytes(pid)
        host2 = host_sample()
        threads2_at = time.monotonic()
        alive2 = thread_ticks(pid, args.proc_root)
        latest.update(alive2)
        threads2 = dict(latest)
        durable = checkpointed - started
        checkpoint_secs = checkpointed - checkpoint_started
        wal_after = file_bytes(wal)
        written = status()
        require_healthy(held, written)
        contended, contention = checkpoint_contention(state, written)
        deltas = counter_deltas(held, state)
        if profiler:
            stop_profiler(profiler[0], profiler[1], args.profile_dir, args.name)
        count = received - applied0
        elapsed = max(end_time(samples, received), 0.001)
        half, first_half, second_half = half_rates(samples, applied0, count, elapsed)
        result.update({
            "records": count,
            "start_ts": round(start_ts, 3),
            "end_ts": round(start_ts + elapsed, 3),
            "durable_end_ts": round(start_ts + durable, 3),
            "secs": round(elapsed, 2),
            "records_per_s": round(count / elapsed),
            "first_half_records_per_s": first_half,
            "second_half_records_per_s": second_half,
            "half_secs": round(half, 3) if half is not None else None,
            "cpu_window_s": round(polled, 3),
            "cpu_s": round(cpu1 - cpu0, 3),
            "cpu_us_per_record": round((cpu1 - cpu0) / count * 1e6, 1) if count else None,
            "write_bytes": io1 - io0,
            "durable_secs": round(durable, 3),
            "durable_records_per_s": round(count / max(durable, 0.001)),
            "durable_cpu_s": round(cpu2 - cpu0, 3),
            "durable_cpu_us_per_record": round((cpu2 - cpu0) / count * 1e6, 1) if count else None,
            "durable_write_bytes": io2 - io0,
            "checkpoint_secs": round(checkpoint_secs, 3),
            "checkpoint": checkpoint_report,
            "threads": thread_report(threads0, threads1, alive1, threads1_at - started, ticks_per_s, cpu1 - cpu0),
            "threads_durable": thread_report(threads0, threads2, alive2, threads2_at - started, ticks_per_s, cpu2 - cpu0),
            "wal_bytes_before_checkpoint": wal_before,
            "wal_bytes_after_checkpoint": wal_after,
            "checkpoint_counters": counter_deltas(state, written),
            "checkpoint_timeout_s": args.checkpoint_timeout,
            "checkpoint_contended": contended,
            "checkpoint_contention": contention,
            "longest_no_progress_s": round(longest_no_progress(samples), 1),
            "compactions": state.get("Duckdb_cdc_compactions"),
            "background_checkpoints": state.get("Duckdb_cdc_background_checkpoints"),
            "max_compaction_swap_s": round(int(state.get("Duckdb_cdc_max_compaction_swap_us", 0) or 0) / 1e6, 1),
            "max_vacuum_checkpoint_s": round(int(state.get("Duckdb_cdc_max_vacuum_checkpoint_us", 0) or 0) / 1e6, 1),
            "state": state.get("Duckdb_cdc_state"),
            "secs_exact": round(elapsed, 3),
            "poll_s": args.poll,
            "samples": len(samples) - 1,
            "max_poll_gap_s": round(max_gap(samples), 3),
            "windows": {
                "applied": window_stats(host0, host1, start_ts, started),
                "durable": window_stats(host0, host2, start_ts, started),
            },
            "requested": requested,
            "switches": switch_report(requested, settings, deltas),
            "experiments": state.get("Duckdb_cdc_experiments"),
            "stage_experiments": state.get("Duckdb_cdc_stage_experiments"),
            "settings": settings,
            "counters": deltas,
        })
        if args.from_source:
            result.update(source_phase(samples, reader, applied0, count))
    except Exception as exc:  # noqa: BLE001 - the JSON error is the contract
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if not backup and not os.path.exists(args.datadir) and os.path.exists(args.datadir + BACKUP_SUFFIX):
            backup = args.datadir + BACKUP_SUFFIX
        if profiler and profiler[0].poll() is None:
            profiler[0].kill()
            profiler[0].wait()
            if os.path.exists(profiler[1]):
                os.remove(profiler[1])
        if backup:
            # Put the previous datadir back before reporting: the next run (and
            # the always: block in drain.yml) must find a working replica.
            run(["systemctl", "stop", args.service], check=False)
            try:
                restore_datadir(args.datadir, backup)
                result["restored_datadir"] = True
            except Exception as restore_exc:  # noqa: BLE001 - report both failures
                result["restored_datadir"] = False
                exc = RuntimeError(f"{exc}; restoring the previous datadir failed: {restore_exc}")
        shutil.rmtree(args.datadir + STAGING_SUFFIX, ignore_errors=True)
        result["error"] = str(exc)
        print(json.dumps(result))
        return 1

    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
