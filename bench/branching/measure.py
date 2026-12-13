#!/usr/bin/env python3
"""Metric collection for the branching benchmark (bench/branching).

The shell scripts own the scenario; this file owns anything that needs
parsing, a persistent SQL session or a sub-second clock. Every subcommand
appends long-format rows to one CSV:

    timestamp,label,run,phase,metric,value,unit,fs,size_gib,note

which is what summarize.py groups by "size x filesystem x metric".

Subcommands:
  probe         one-shot space snapshot of a mount and Btrfs trees
  sample        periodic sampler: loadavg, CPU, loop-device I/O, free space
  watch         run a command and record how long the source was unavailable
  backup-stage  measure the BACKUP STAGE sequence branchctl uses online
  sysbench      parse a sysbench log into CSV rows
  lab           read branchctl status JSON and print one field
  versions      validate MariaDB binaries against branchctl rules
  meta          meta.env -> meta.json
  selfcheck     import and CSV round-trip check

Run "measure.py <subcommand> --help" for the options of one subcommand.
"""

from __future__ import annotations

import argparse
import csv
import json
import os
import pwd
import socket
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

VERSION = "0.1.0"
CSV_HEADER = [
    "timestamp", "label", "run", "phase", "metric",
    "value", "unit", "fs", "size_gib", "note",
]


def die(message: str, code: int = 1) -> "None":
    print("measure.py: " + message, file=sys.stderr)
    raise SystemExit(code)


def warn(message: str) -> None:
    print("measure.py: warning: " + message, file=sys.stderr)


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def fmt_value(value) -> str:
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if value != value or value in (float("inf"), float("-inf")):
            return ""
        return format(value, ".6f")
    return str(value)


class MetricWriter:
    """Appends rows to the run CSV; prints them when --csv is absent."""

    def __init__(self, args) -> None:
        self.path = getattr(args, "csv", None)
        self.label = getattr(args, "label", "")
        self.run = getattr(args, "run", 0)
        self.fs = getattr(args, "fs", "")
        self.size_gib = getattr(args, "size", 0)
        self.rows = 0

    def write(self, phase: str, metric: str, value, unit: str = "", note: str = "") -> None:
        text = fmt_value(value)
        if text == "":
            return
        clean_note = " ".join(str(note).replace(",", ";").split())
        if not self.path:
            print("{}\t{}\t{}\t{}\t{}".format(phase, metric, text, unit, clean_note))
            self.rows += 1
            return
        path = Path(self.path)
        new_file = not path.exists() or path.stat().st_size == 0
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, "a", encoding="utf-8", newline="") as handle:
            writer = csv.writer(handle, lineterminator="\n")
            if new_file:
                writer.writerow(CSV_HEADER)
            writer.writerow([utc_now(), self.label, self.run, phase, metric, text,
                             unit, self.fs, self.size_gib, clean_note])
        self.rows += 1

    def write_many(self, phase: str, items) -> None:
        for metric, value, unit in items:
            self.write(phase, metric, value, unit)


def run_as_user(user: str | None):
    """Return kwargs that drop privileges to a non-root account."""
    if not user:
        return {}
    if os.geteuid() != 0:
        die("--run-as " + user + " needs root", 2)
    try:
        entry = pwd.getpwnam(user)
    except KeyError:
        die("no such user: " + user, 2)

    def demote() -> None:
        os.setgroups([])
        os.setgid(entry.pw_gid)
        os.setuid(entry.pw_uid)

    return {"preexec_fn": demote}


class MissingCommand:
    """Stands in for a tool that is not installed, so optional probes degrade."""

    def __init__(self, name: str) -> None:
        self.returncode = 127
        self.stdout = ""
        self.stderr = "command not found: " + name


def run_capture(cmd, stdin_text: str | None = None, run_as: str | None = None,
                timeout: float | None = None, cwd: str = "/",
                missing_ok: bool = False):
    kwargs = run_as_user(run_as)
    try:
        return subprocess.run(
            cmd, input=stdin_text, capture_output=True, text=True,
            timeout=timeout, cwd=cwd, **kwargs,
        )
    except FileNotFoundError:
        if missing_ok:
            return MissingCommand(cmd[0])
        die("command not found: " + cmd[0])
    except subprocess.TimeoutExpired:
        return None


def first_line(text: str) -> str:
    for line in (text or "").splitlines():
        stripped = line.strip()
        if stripped:
            return stripped[:200]
    return ""


# ------------------------------------------------------------------ probe

def btrfs_du(path: str):
    """Return (total, exclusive, set_shared) bytes for a tree, or (None, why)."""
    proc = run_capture(["btrfs", "filesystem", "du", "-s", "--raw", path], missing_ok=True)
    if proc is None:
        return None, "btrfs filesystem du timed out"
    if proc.returncode != 0:
        return None, first_line(proc.stderr) or "btrfs filesystem du failed"
    for line in reversed(proc.stdout.splitlines()):
        parts = line.split()
        if len(parts) >= 3 and all(part.isdigit() for part in parts[:3]):
            return (int(parts[0]), int(parts[1]), int(parts[2])), ""
    return None, "unparsable btrfs filesystem du output"


def btrfs_usage_b(mount: str):
    """Return (used, free_estimated) bytes from "btrfs filesystem usage -b"."""
    proc = run_capture(["btrfs", "filesystem", "usage", "-b", mount], missing_ok=True)
    if proc is None or proc.returncode != 0:
        return None, ""
    used = None
    free = None
    for line in proc.stdout.splitlines():
        name, sep, rest = line.partition(":")
        if not sep:
            continue
        key = name.strip()
        digits = rest.strip().split()[0] if rest.strip() else ""
        if not digits.isdigit():
            continue
        if key == "Used" and used is None:
            used = int(digits)
        elif key.startswith("Free (estimated)") and free is None:
            free = int(digits)
    return (used, free), ""


def cmd_probe(args) -> int:
    writer = MetricWriter(args)
    mount = args.mount
    if not os.path.isdir(mount):
        die("no such mountpoint: " + mount, 2)
    stat = os.statvfs(mount)
    total = stat.f_blocks * stat.f_frsize
    free = stat.f_bfree * stat.f_frsize
    avail = stat.f_bavail * stat.f_frsize
    used = total - free
    writer.write_many(args.phase, [
        ("space_df_total_bytes", total, "bytes"),
        ("space_df_used_bytes", used, "bytes"),
        ("space_df_avail_bytes", avail, "bytes"),
        ("space_df_used_pct", round(100.0 * used / total, 3) if total else 0.0, "pct"),
        ("space_df_avail_gib", round(avail / float(1024 ** 3), 3), "GiB"),
    ])
    if args.image:
        if os.path.exists(args.image):
            info = os.stat(args.image)
            writer.write_many(args.phase, [
                ("space_image_apparent_bytes", info.st_size, "bytes"),
                ("space_image_allocated_bytes", info.st_blocks * 512, "bytes"),
            ])
        else:
            warn("image not found: " + args.image)
    for spec in args.tree or []:
        name, sep, path = spec.partition("=")
        if not sep or not name or not path:
            die("--tree expects NAME=PATH, got " + spec, 2)
        if not os.path.isdir(path):
            warn("tree {} does not exist, skipping: {}".format(name, path))
            continue
        values, why = btrfs_du(path)
        if values is None:
            writer.write(args.phase, "space_" + name + "_bytes_error", 1, "bool", why)
            continue
        total_b, exclusive_b, shared_b = values
        writer.write_many(args.phase, [
            ("space_" + name + "_total_bytes", total_b, "bytes"),
            ("space_" + name + "_exclusive_bytes", exclusive_b, "bytes"),
            ("space_" + name + "_shared_bytes", shared_b, "bytes"),
            ("space_" + name + "_total_gib", round(total_b / float(1024 ** 3), 3), "GiB"),
            ("space_" + name + "_exclusive_gib", round(exclusive_b / float(1024 ** 3), 4), "GiB"),
        ])
    if args.btrfs_usage:
        values, why = btrfs_usage_b(mount)
        if values is None:
            warn("btrfs filesystem usage failed on {}: {}".format(mount, why))
        else:
            used_b, free_b = values
            if used_b is not None:
                writer.write(args.phase, "space_inner_used_bytes", used_b, "bytes")
            if free_b is not None:
                writer.write(args.phase, "space_inner_free_bytes", free_b, "bytes")
    print("probe: {} rows -> {}".format(writer.rows, args.csv or "stdout"))
    return 0


# ----------------------------------------------------------------- sample

def read_cpu_times():
    try:
        with open("/proc/stat", encoding="utf-8") as handle:
            fields = handle.readline().split()
    except OSError:
        return None
    if not fields or fields[0] != "cpu":
        return None
    values = [int(item) for item in fields[1:]]
    while len(values) < 8:
        values.append(0)
    total = sum(values)
    return {"total": total, "idle": values[3], "iowait": values[4]}


def read_diskstats(device: str):
    name = os.path.basename(device)
    try:
        with open("/proc/diskstats", encoding="utf-8") as handle:
            for line in handle:
                fields = line.split()
                if len(fields) < 14 or fields[2] != name:
                    continue
                return {
                    "reads": int(fields[3]), "sectors_read": int(fields[5]),
                    "ms_read": int(fields[6]), "writes": int(fields[7]),
                    "sectors_written": int(fields[9]), "ms_written": int(fields[10]),
                    "inflight": int(fields[11]),
                }
    except (OSError, ValueError):
        return None
    return None


def load_avg() -> float:
    try:
        with open("/proc/loadavg", encoding="utf-8") as handle:
            return float(handle.readline().split()[0])
    except (OSError, ValueError, IndexError):
        return float("nan")


def cmd_sample(args) -> int:
    writer = MetricWriter(args)
    if not args.stop_file and args.duration <= 0 and args.samples <= 0:
        die("sample needs --stop-file, --duration or --samples", 2)
    if not args.mount and not args.device:
        warn("sample without --mount and --device only records load and CPU")
    device = args.device
    previous_cpu = read_cpu_times()
    previous_disk = read_diskstats(device) if device else None
    previous_time = time.monotonic()
    previous_space = os.statvfs(args.mount) if args.mount else None
    deadline = previous_time + args.duration if args.duration > 0 else None
    stop_file = Path(args.stop_file) if args.stop_file else None
    samples = 0
    while True:
        time.sleep(args.interval)
        now = time.monotonic()
        dt = now - previous_time
        if dt <= 0:
            continue
        writer.write(args.phase, "ts_load1", load_avg(), "load")
        cpu = read_cpu_times()
        if cpu and previous_cpu and cpu["total"] > previous_cpu["total"]:
            delta_total = cpu["total"] - previous_cpu["total"]
            delta_idle = cpu["idle"] - previous_cpu["idle"]
            delta_iowait = cpu["iowait"] - previous_cpu["iowait"]
            writer.write(args.phase, "ts_cpu_busy_pct",
                         round(100.0 * (delta_total - delta_idle) / delta_total, 3), "pct")
            writer.write(args.phase, "ts_cpu_iowait_pct",
                         round(100.0 * delta_iowait / delta_total, 3), "pct")
        if device:
            disk = read_diskstats(device)
            if disk and previous_disk:
                d_reads = disk["reads"] - previous_disk["reads"]
                d_writes = disk["writes"] - previous_disk["writes"]
                d_sectors_r = disk["sectors_read"] - previous_disk["sectors_read"]
                d_sectors_w = disk["sectors_written"] - previous_disk["sectors_written"]
                d_ms_r = disk["ms_read"] - previous_disk["ms_read"]
                d_ms_w = disk["ms_written"] - previous_disk["ms_written"]
                writer.write(args.phase, "ts_disk_read_iops", round(d_reads / dt, 3), "iops")
                writer.write(args.phase, "ts_disk_write_iops", round(d_writes / dt, 3), "iops")
                writer.write(args.phase, "ts_disk_read_kib_s",
                             round(d_sectors_r * 512 / dt / 1024.0, 3), "KiB/s")
                writer.write(args.phase, "ts_disk_write_kib_s",
                             round(d_sectors_w * 512 / dt / 1024.0, 3), "KiB/s")
                if d_reads > 0:
                    writer.write(args.phase, "ts_disk_read_await_ms",
                                 round(d_ms_r / float(d_reads), 3), "ms")
                if d_writes > 0:
                    writer.write(args.phase, "ts_disk_write_await_ms",
                                 round(d_ms_w / float(d_writes), 3), "ms")
                writer.write(args.phase, "ts_disk_inflight", disk["inflight"], "count")
            previous_disk = disk
        if args.mount:
            space = os.statvfs(args.mount)
            total = space.f_blocks * space.f_frsize
            avail = space.f_bavail * space.f_frsize
            writer.write(args.phase, "ts_df_used_bytes", total - space.f_bfree * space.f_frsize,
                         "bytes")
            if previous_space is not None:
                previous_avail = previous_space.f_bavail * previous_space.f_frsize
                writer.write(args.phase, "ts_df_avail_delta_bytes", avail - previous_avail,
                             "bytes")
            previous_space = space
        previous_cpu = cpu or previous_cpu
        previous_time = now
        samples += 1
        if stop_file is not None:
            if stop_file.exists():
                break
        elif deadline is not None and now >= deadline:
            break
        elif deadline is None and args.samples and samples >= args.samples:
            break
    print("sample: {} rows -> {}".format(writer.rows, args.csv or "stdout"))
    return 0


# ------------------------------------------------------------------ watch

def socket_up(sock_path: str, pid_file: str | None) -> bool:
    if pid_file:
        try:
            pid = int(Path(pid_file).read_text(encoding="utf-8").strip())
        except (OSError, ValueError):
            pid = None
        if pid is not None:
            try:
                os.kill(pid, 0)
            except OSError:
                return False
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(0.2)
            sock.connect(sock_path)
        return True
    except OSError:
        return False


def cmd_watch(args) -> int:
    writer = MetricWriter(args)
    command = list(args.command)
    # argparse.REMAINDER keeps the "--" separator with some versions
    while command and command[0] == "--":
        command = command[1:]
    if not command:
        die("watch needs a command after --", 2)
    stdout_path = Path(args.stdout_file) if args.stdout_file else None
    output = open(stdout_path, "w", encoding="utf-8") if stdout_path else subprocess.DEVNULL
    started = time.monotonic()
    try:
        proc = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT, cwd="/")
    except FileNotFoundError:
        if stdout_path:
            output.close()
        die("command not found: " + command[0])
    down_intervals = []
    down_started = None
    down_events = 0
    polls = 0
    try:
        while proc.poll() is None:
            polls += 1
            if socket_up(args.socket, args.pid_file):
                if down_started is not None:
                    down_intervals.append(time.monotonic() - down_started)
                    down_started = None
            else:
                if down_started is None:
                    down_started = time.monotonic()
                    down_events += 1
            time.sleep(args.interval)
    finally:
        returncode = proc.wait()
        finished = time.monotonic()
        if down_started is not None:
            down_intervals.append(finished - down_started)
        if stdout_path:
            output.close()
    prefix = args.metric_prefix
    writer.write(args.phase, prefix + "_cmd_ms", round((finished - started) * 1000.0, 1), "ms")
    writer.write(args.phase, prefix + "_downtime_ms",
                 round(sum(down_intervals) * 1000.0, 1), "ms")
    writer.write(args.phase, prefix + "_down_events", down_events, "count")
    writer.write(args.phase, prefix + "_downtime_pct_of_cmd",
                 round(100.0 * sum(down_intervals) / (finished - started), 3)
                 if finished > started else 0.0, "pct")
    writer.write(args.phase, prefix + "_polls", polls, "count")
    writer.write(args.phase, prefix + "_rc", returncode, "code")
    if args.json_file:
        payload = {
            "command": command, "rc": returncode,
            "cmd_ms": round((finished - started) * 1000.0, 1),
            "downtime_ms": round(sum(down_intervals) * 1000.0, 1),
            "down_events": down_events, "polls": polls,
            "interval_ms": args.interval * 1000.0,
        }
        Path(args.json_file).write_text(
            json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print("watch: rc={} cmd_ms={} downtime_ms={}".format(
        returncode, round((finished - started) * 1000.0, 1),
        round(sum(down_intervals) * 1000.0, 1)))
    return returncode


# ----------------------------------------------------------- backup stage

BACKUP_STAGE_SQL = [
    "SET SESSION lock_wait_timeout=3;",
    "SET SESSION max_statement_time=5;",
    "SET SESSION wait_timeout=15;",
    "SELECT ROUND(UNIX_TIMESTAMP(NOW(6)),6);",
    "BACKUP STAGE START;",
    "SELECT ROUND(UNIX_TIMESTAMP(NOW(6)),6);",
    "BACKUP STAGE BLOCK_DDL;",
    "SELECT ROUND(UNIX_TIMESTAMP(NOW(6)),6);",
    "BACKUP STAGE BLOCK_COMMIT;",
    "SELECT ROUND(UNIX_TIMESTAMP(NOW(6)),6);",
    "BACKUP STAGE END;",
    "SELECT ROUND(UNIX_TIMESTAMP(NOW(6)),6);",
]


def cmd_backup_stage(args) -> int:
    writer = MetricWriter(args)
    statements = [item for item in BACKUP_STAGE_SQL
                  if args.with_block_ddl or "BLOCK_DDL" not in item]
    sql = "\n".join(statements) + "\n"
    cmd = [args.client, "--no-defaults", "--protocol=SOCKET",
           "--socket=" + args.socket, "--user=" + args.user,
           "--batch", "--raw", "--skip-column-names", "--skip-reconnect",
           "--connect-timeout=5"]
    started = time.monotonic()
    proc = run_capture(cmd, stdin_text=sql, run_as=args.run_as, timeout=args.timeout,
                       missing_ok=True)
    elapsed_ms = (time.monotonic() - started) * 1000.0
    if proc is None:
        writer.write_many(args.phase, [
            ("backup_stage_supported", 1, "bool"),
            ("backup_stage_timeout", 1, "bool"),
            ("backup_stage_total_ms", round(elapsed_ms, 1), "ms"),
        ])
        print("backup-stage: timeout after {} ms".format(round(elapsed_ms)))
        return 3
    marks = []
    for line in proc.stdout.splitlines():
        token = line.strip()
        try:
            marks.append(float(token))
        except ValueError:
            continue
    if proc.returncode != 0 or len(marks) < 4:
        note = first_line(proc.stderr) or "BACKUP STAGE sequence did not run"
        writer.write(args.phase, "backup_stage_supported", 0, "bool", note)
        writer.write(args.phase, "backup_stage_total_ms", round(elapsed_ms, 1), "ms")
        print("backup-stage: unsupported ({}); {} marks".format(note, len(marks)))
        return 0 if not args.strict else 1
    # marks: [before START, after START, after BLOCK_DDL?, after BLOCK_COMMIT, after END]
    if args.with_block_ddl:
        if len(marks) < 5:
            writer.write(args.phase, "backup_stage_supported", 0, "bool",
                         "BACKUP STAGE returned {} marks".format(len(marks)))
            return 1 if args.strict else 0
        t_zero, t_start, t_ddl, t_block, t_end = marks[:5]
        writer.write(args.phase, "backup_stage_block_ddl_ms",
                     round((t_ddl - t_start) * 1000.0, 3), "ms")
        writer.write(args.phase, "backup_stage_block_commit_ms",
                     round((t_block - t_ddl) * 1000.0, 3), "ms")
    else:
        if len(marks) < 4:
            writer.write(args.phase, "backup_stage_supported", 0, "bool",
                         "BACKUP STAGE returned {} marks".format(len(marks)))
            return 1 if args.strict else 0
        t_zero, t_start, t_block, t_end = marks[:4]
        writer.write(args.phase, "backup_stage_block_commit_ms",
                     round((t_block - t_start) * 1000.0, 3), "ms")
    hold = t_block - t_zero
    writer.write_many(args.phase, [
        ("backup_stage_supported", 1, "bool"),
        ("backup_stage_start_ms", round((t_start - t_zero) * 1000.0, 3), "ms"),
        ("backup_stage_hold_ms", round(hold * 1000.0, 3), "ms"),
        ("backup_stage_end_ms", round((t_end - t_block) * 1000.0, 3), "ms"),
        ("backup_stage_total_ms", round((t_end - t_zero) * 1000.0, 3), "ms"),
        ("backup_stage_session_ms", round(elapsed_ms, 1), "ms"),
    ])
    print("backup-stage: hold={} ms".format(round(hold * 1000.0, 3)))
    return 0


# ---------------------------------------------------------------- sysbench


def number_after(line: str):
    _, sep, rest = line.partition(":")
    if not sep:
        return None
    token = rest.strip().split()[0] if rest.strip() else ""
    token = token.replace(",", "")
    try:
        return float(token)
    except ValueError:
        return None


def rate_after(line: str):
    """transactions: 123 (12.30 per sec.) -> (123.0, 12.30)."""
    _, sep, rest = line.partition(":")
    if not sep:
        return None, None
    rest = rest.strip()
    count_token = rest.split("(")[0].strip().replace(",", "")
    try:
        count = float(count_token)
    except ValueError:
        count = None
    rate = None
    if "(" in rest and ")" in rest:
        inside = rest.split("(", 1)[1].split(")")[0].strip()
        if inside:
            try:
                rate = float(inside.split()[0].replace(",", ""))
            except ValueError:
                rate = None
    return count, rate


def cmd_sysbench(args) -> int:
    writer = MetricWriter(args)
    try:
        text = Path(args.file).read_text(encoding="utf-8", errors="replace")
    except OSError as error:
        die("cannot read {}: {}".format(args.file, error), 2)
    prefix = args.metric_prefix
    found = {"transactions": None, "tps": None, "qps": None, "errors": None,
             "reconnects": None, "total_s": None, "lat_min": None, "lat_avg": None,
             "lat_max": None, "lat_p95": None}
    latency_seen = False
    for line in text.splitlines():
        stripped = line.strip()
        lowered = stripped.lower()
        if lowered.startswith("transactions:"):
            count, rate = rate_after(stripped)
            if count is not None:
                found["transactions"] = count
            if rate is not None:
                found["tps"] = rate
        elif lowered.startswith("queries:") and found["qps"] is None:
            _, rate = rate_after(stripped)
            if rate is not None:
                found["qps"] = rate
        elif lowered.startswith("ignored errors:"):
            found["errors"] = number_after(stripped)
        elif lowered.startswith("reconnects:"):
            found["reconnects"] = number_after(stripped)
        elif lowered.startswith("total time:"):
            token = stripped.split(":")[1].strip().rstrip("s")
            try:
                found["total_s"] = float(token)
            except ValueError:
                pass
        elif lowered.startswith("latency (ms"):
            latency_seen = True
        elif latency_seen and lowered.startswith("min:") and found["lat_min"] is None:
            found["lat_min"] = number_after(stripped)
        elif latency_seen and lowered.startswith("avg:") and found["lat_avg"] is None:
            found["lat_avg"] = number_after(stripped)
        elif latency_seen and lowered.startswith("max:") and found["lat_max"] is None:
            found["lat_max"] = number_after(stripped)
        elif latency_seen and lowered.startswith("95th percentile:") and found["lat_p95"] is None:
            found["lat_p95"] = number_after(stripped)
        elif latency_seen and lowered.startswith("sum:"):
            latency_seen = False
    rows = [
        (prefix + "_transactions", found["transactions"], "count"),
        (prefix + "_tps", found["tps"], "tps"),
        (prefix + "_qps", found["qps"], "qps"),
        (prefix + "_errors", found["errors"], "count"),
        (prefix + "_reconnects", found["reconnects"], "count"),
        (prefix + "_ms", (found["total_s"] or 0.0) * 1000.0 if found["total_s"] else None, "ms"),
        (prefix + "_lat_min_ms", found["lat_min"], "ms"),
        (prefix + "_lat_avg_ms", found["lat_avg"], "ms"),
        (prefix + "_lat_max_ms", found["lat_max"], "ms"),
        (prefix + "_lat_p95_ms", found["lat_p95"], "ms"),
    ]
    parsed = 1 if found["tps"] is not None else 0
    if parsed == 0:
        warn("no transactions line in {}: sysbench failed or the log is empty".format(args.file))
    for metric, value, unit in rows:
        if value is None:
            continue
        if unit == "ms":
            writer.write(args.phase, metric, round(float(value), 2), unit)
        else:
            writer.write(args.phase, metric, value, unit)
    writer.write(args.phase, prefix + "_parsed", parsed, "bool")
    print("sysbench: parsed={} tps={}".format(parsed, found["tps"]))
    return 0 if parsed else 1


# -------------------------------------------------------------------- lab

def cmd_lab(args) -> int:
    proc = run_capture([args.branchctl, "--root", args.lab_root, "status"])
    if proc is None:
        die("branchctl status timed out", 3)
    if proc.returncode != 0:
        die("branchctl status failed: " + (first_line(proc.stderr) or "no stderr"), 1)
    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError as error:
        die("branchctl status did not print JSON: {}".format(error), 1)
    if args.out:
        Path(args.out).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n",
                                  encoding="utf-8")
    if not args.field:
        print(json.dumps(payload, indent=2, sort_keys=True))
        return 0
    field = args.field
    if args.instance and "." not in field:
        field = "instances." + args.instance + "." + field
    elif args.instance and field.startswith("instance."):
        field = "instances." + args.instance + field[len("instance"):]
    value = payload
    for part in field.split("."):
        if isinstance(value, dict) and part in value:
            value = value[part]
        else:
            die("branchctl status has no field " + field, 1)
    if args.require_running:
        if not args.instance:
            die("--require-running needs --instance", 2)
        instances = payload.get("instances") or {}
        entry = instances.get(args.instance) or {}
        if entry.get("running") is not True:
            die("instance {} is not running ({})".format(
                args.instance, entry.get("phase") or "absent"), 1)
    if isinstance(value, bool):
        print("true" if value else "false")
    elif isinstance(value, (dict, list)):
        print(json.dumps(value, sort_keys=True))
    elif value is None:
        print("")
    else:
        print(value)
    return 0


# --------------------------------------------------------------- versions

def parse_mariadb_version(text: str):
    for raw in text.split():
        token = raw.strip("(),;\"")
        head = token.split("-")[0]
        parts = head.split(".")
        if len(parts) >= 3 and all(part.isdigit() for part in parts[:3]):
            return "{}.{}.{}".format(int(parts[0]), int(parts[1]), int(parts[2]))
    return None


def inspect_file(path: str) -> dict:
    """Ownership and executability only: mariadb-install-db has no --version."""
    result = {"path": path, "exists": False, "executable": False,
              "root_owned": False, "world_writable": False, "version": None,
              "error": ""}
    try:
        info = os.stat(path)
    except OSError as error:
        result["error"] = str(error)
        return result
    result["exists"] = True
    result["executable"] = bool(info.st_mode & 0o111)
    result["root_owned"] = info.st_uid == 0
    result["world_writable"] = bool(info.st_mode & 0o022)
    return result


def inspect_binary(path: str) -> dict:
    result = {"path": path, "exists": False, "executable": False,
              "root_owned": False, "world_writable": False, "version": None,
              "error": ""}
    try:
        info = os.stat(path)
    except OSError as error:
        result["error"] = str(error)
        return result
    result["exists"] = True
    result["executable"] = bool(info.st_mode & 0o111)
    result["root_owned"] = info.st_uid == 0
    result["world_writable"] = bool(info.st_mode & 0o022)
    proc = run_capture([path, "--no-defaults", "--version"])
    if proc is None or proc.returncode != 0:
        result["error"] = first_line(proc.stderr if proc else "") or "version command failed"
        return result
    text = proc.stdout + " " + proc.stderr
    if "mariadb" not in text.lower():
        result["error"] = "output does not look like MariaDB"
        return result
    result["version"] = parse_mariadb_version(text)
    if result["version"] is None:
        result["error"] = "cannot parse a version"
    return result


def cmd_versions(args) -> int:
    paths = [("server", args.server), ("install-db", args.install_db), ("client", args.client)]
    results = []
    failed = False
    for role, path in paths:
        # mariadb-install-db does not implement --version, so only its
        # ownership and mode are checked; branchctl ignores its version too.
        info = inspect_file(path) if role == "install-db" else inspect_binary(path)
        info["role"] = role
        results.append(info)
        reasons = []
        if not info["exists"]:
            reasons.append("missing")
        if info["exists"] and not info["executable"]:
            reasons.append("not executable")
        if info["exists"] and not info["root_owned"]:
            reasons.append("not root-owned")
        if info["world_writable"]:
            reasons.append("group/other writable")
        if role != "install-db" and info["version"] is None:
            reasons.append(info["error"] or "no version")
        info["problems"] = reasons
        if reasons:
            failed = True
    versions = {item["version"] for item in results
                if item["version"] and item["role"] != "install-db"}
    if len(versions) > 1:
        failed = True
        for item in results:
            item["problems"].append("version differs from the other binaries")
    if args.expect:
        for item in results:
            if item["version"] and item["version"] != args.expect:
                warn("{} reports {} but {} was expected".format(
                    item["path"], item["version"], args.expect))
    if args.json:
        print(json.dumps({"binaries": results, "versions": sorted(versions),
                          "online_supported": sorted(versions) == ["13.2.2"],
                          "ok": not failed}, indent=2, sort_keys=True))
        return 1 if failed else 0
    print("{:<10} {:<9} {:<40} {}".format("role", "version", "path", "verdict"))
    for item in results:
        verdict = "ok" if not item["problems"] else "; ".join(item["problems"])
        print("{:<10} {:<9} {:<40} {}".format(
            item["role"], item["version"] or "-", item["path"], verdict))
    if len(versions) == 1:
        only = sorted(versions)[0]
        print("branchctl needs equal server/client versions: {} (online mode needs 13.2.2)".format(only))
    return 1 if failed else 0


# ------------------------------------------------------------------- meta

def read_env(path: Path) -> dict:
    values = {}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        key, sep, value = stripped.partition("=")
        if not sep:
            continue
        values[key.strip()] = value.strip()
    return values


def first_existing_line(path: str) -> str:
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.readline().strip()
    except OSError:
        return ""


def cmd_meta(args) -> int:
    env_path = Path(args.env)
    if not env_path.is_file():
        die("no such env file: " + str(env_path), 2)
    payload = read_env(env_path)
    payload["generated_at"] = utc_now()
    payload["bench_version"] = VERSION
    payload["hostname"] = socket.gethostname()
    payload["kernel"] = os.uname().release
    payload["machine"] = os.uname().machine
    payload["cpu_count"] = os.cpu_count() or 0
    payload["cpu_model"] = ""
    payload["mem_total_kb"] = ""
    payload["os"] = ""
    for line in Path("/proc/cpuinfo").read_text(errors="replace").splitlines() if os.path.exists("/proc/cpuinfo") else []:
        if line.startswith("model name") and not payload["cpu_model"]:
            payload["cpu_model"] = line.split(":", 1)[1].strip()
    for line in Path("/proc/meminfo").read_text(errors="replace").splitlines() if os.path.exists("/proc/meminfo") else []:
        if line.startswith("MemTotal:"):
            payload["mem_total_kb"] = line.split(":", 1)[1].strip().split()[0]
            break
    release = Path("/etc/os-release")
    if release.exists():
        for line in release.read_text(errors="replace").splitlines():
            if line.startswith("PRETTY_NAME="):
                payload["os"] = line.split("=", 1)[1].strip().strip(chr(34))
                break
    payload["git_commit"] = ""
    if args.repo:
        proc = run_capture(["git", "-C", args.repo, "rev-parse", "HEAD"], missing_ok=True)
        if proc is not None and proc.returncode == 0:
            payload["git_commit"] = proc.stdout.strip()
    extra = args.extra or []
    for item in extra:
        key, sep, value = item.partition("=")
        if sep and key:
            payload[key] = value
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print("meta: {} fields -> {}".format(len(payload), out))
    return 0


# -------------------------------------------------------------- selfcheck

def cmd_selfcheck(args) -> int:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="mdb-measure-") as tmp:
        class FakeArgs:
            csv = os.path.join(tmp, "check.csv")
            label = "selfcheck"
            run = 1
            fs = "btrfs"
            size = 10

        writer = MetricWriter(FakeArgs)
        writer.write("test", "value_a", 1, "count")
        writer.write("test", "value_b", 2.5, "ms", "a note, with comma")
        with open(FakeArgs.csv, encoding="utf-8") as handle:
            rows = list(csv.reader(handle))
        if rows[0] != CSV_HEADER:
            die("selfcheck: csv header mismatch", 1)
        if len(rows) != 3:
            die("selfcheck: expected 3 rows, got {}".format(len(rows)), 1)
        if rows[2][9] != "a note; with comma":
            die("selfcheck: note sanitisation failed: " + rows[2][9], 1)
    if parse_mariadb_version("mariadbd  Ver 13.2.1-MariaDB for debian") != "13.2.1":
        die("selfcheck: version parser failed", 1)
    if parse_mariadb_version("mariadb from 13.2.1-MariaDB, client 15.2") != "13.2.1":
        die("selfcheck: client version parser failed", 1)
    print("measure.py {} selfcheck ok".format(VERSION))
    return 0


# -------------------------------------------------------------------- cli

def add_common_metric_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--csv", help="append rows to this CSV file (default: stdout)")
    parser.add_argument("--label", default="", help="run label, copied into every row")
    parser.add_argument("--run", type=int, default=0, help="run number, 0 for lab-level work")
    parser.add_argument("--fs", default="", help="filesystem under test")
    parser.add_argument("--size", type=int, default=0, help="lab image size in GiB")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="measure.py",
        description="Metric collection for bench/branching; rows go to one long-format CSV.",
        epilog="Every subcommand accepts --csv to append; without it rows are printed.",
    )
    parser.add_argument("--version", action="version", version="measure.py " + VERSION)
    subparsers = parser.add_subparsers(dest="command", required=True)

    probe = subparsers.add_parser("probe", help="one-shot space snapshot")
    add_common_metric_args(probe)
    probe.add_argument("--phase", required=True, help="phase name, e.g. after-fill")
    probe.add_argument("--mount", required=True, help="mountpoint to measure with statvfs")
    probe.add_argument("--image", help="loop image file to stat")
    probe.add_argument("--tree", action="append", metavar="NAME=PATH",
                       help="Btrfs tree to measure with btrfs filesystem du (repeatable)")
    probe.add_argument("--btrfs-usage", action="store_true",
                       help="also record btrfs filesystem usage -b of the mount")
    probe.set_defaults(func=cmd_probe)

    sample = subparsers.add_parser("sample", help="periodic sampler")
    add_common_metric_args(sample)
    sample.add_argument("--phase", default="ts", help="phase name for the samples")
    sample.add_argument("--mount", default="", help="mountpoint for free-space samples")
    sample.add_argument("--device", default="", help="block device, e.g. /dev/loop3")
    sample.add_argument("--interval", type=float, default=1.0, help="seconds between samples")
    sample.add_argument("--duration", type=float, default=0.0,
                        help="stop after this many seconds (0: use --stop-file)")
    sample.add_argument("--samples", type=int, default=0,
                        help="stop after this many samples (0: ignore)")
    sample.add_argument("--stop-file", help="stop when this file appears")
    sample.set_defaults(func=cmd_sample)

    watch = subparsers.add_parser("watch", help="run a command, record source downtime")
    add_common_metric_args(watch)
    watch.add_argument("--phase", required=True)
    watch.add_argument("--metric-prefix", required=True)
    watch.add_argument("--socket", required=True, help="Unix socket of the source instance")
    watch.add_argument("--pid-file", help="pid file of the source instance")
    watch.add_argument("--interval", type=float, default=0.1,
                       help="poll interval in seconds (default 0.1)")
    watch.add_argument("--stdout-file", help="capture the command output here")
    watch.add_argument("--json-file", help="write the timing summary here")
    watch.add_argument("command", nargs=argparse.REMAINDER, help="-- command to run and time")
    watch.set_defaults(func=cmd_watch)

    stage = subparsers.add_parser("backup-stage", help="measure the BACKUP STAGE sequence")
    add_common_metric_args(stage)
    stage.add_argument("--phase", default="backup-stage")
    stage.add_argument("--socket", required=True)
    stage.add_argument("--client", default="/usr/bin/mariadb")
    stage.add_argument("--user", default="mysql")
    stage.add_argument("--run-as", default="mysql",
                       help="OS user to run the client as (unix_socket auth); empty to skip")
    stage.add_argument("--timeout", type=float, default=120.0,
                       help="kill the session after this many seconds")
    stage.add_argument("--with-block-ddl", action="store_true",
                       help="also issue BACKUP STAGE BLOCK_DDL (branchctl does not)")
    stage.add_argument("--strict", action="store_true",
                       help="fail when BACKUP STAGE is unsupported")
    stage.set_defaults(func=cmd_backup_stage)

    sysbench_parser = subparsers.add_parser("sysbench", help="parse a sysbench log")
    add_common_metric_args(sysbench_parser)
    sysbench_parser.add_argument("--file", required=True)
    sysbench_parser.add_argument("--phase", required=True)
    sysbench_parser.add_argument("--metric-prefix", required=True)
    sysbench_parser.set_defaults(func=cmd_sysbench)

    lab = subparsers.add_parser("lab", help="read branchctl status JSON")
    lab.add_argument("--branchctl", required=True)
    lab.add_argument("--lab-root", required=True)
    lab.add_argument("--instance", help="instance name to prefix the field with")
    lab.add_argument("--field", help="dotted field path, e.g. instances.main.socket")
    lab.add_argument("--require-running", action="store_true")
    lab.add_argument("--out", help="also save the status JSON here")
    lab.set_defaults(func=cmd_lab)

    versions = subparsers.add_parser("versions", help="validate MariaDB binaries")
    versions.add_argument("--server", default="/usr/sbin/mariadbd")
    versions.add_argument("--install-db", default="/usr/bin/mariadb-install-db")
    versions.add_argument("--client", default="/usr/bin/mariadb")
    versions.add_argument("--expect", help="warn when a binary reports another version")
    versions.add_argument("--json", action="store_true")
    versions.set_defaults(func=cmd_versions)

    meta = subparsers.add_parser("meta", help="meta.env -> meta.json")
    meta.add_argument("--env", required=True)
    meta.add_argument("--out", required=True)
    meta.add_argument("--repo", help="repository root, used for git rev-parse HEAD")
    meta.add_argument("--extra", action="append", metavar="KEY=VALUE")
    meta.set_defaults(func=cmd_meta)

    selfcheck = subparsers.add_parser("selfcheck", help="import and CSV round-trip check")
    selfcheck.set_defaults(func=cmd_selfcheck)
    return parser


def main(argv=None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except KeyboardInterrupt:
        print("measure.py: interrupted", file=sys.stderr)
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
