#!/usr/bin/env python3
"""Restore a replica datadir snapshot, drain the CDC backlog and report.

Runs on the replica as root. The Ansible drain action creates the snapshot
with apply_hold=ON, then calls this script once per run.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time


def run(argv, check=True, stdin=None):
    proc = subprocess.run(argv, capture_output=True, text=True, input=stdin)
    if check and proc.returncode != 0:
        raise RuntimeError(f"{' '.join(argv)} failed: {proc.stderr.strip()}")
    return proc


def query(sql):
    return run(["mariadb", "-N", "-B", "-e", sql], check=False).stdout.strip()


def status():
    result = {}
    for line in query("SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'").splitlines():
        if "\t" in line:
            key, value = line.split("\t", 1)
            result[key] = value
    return result


def cpu_seconds(pid):
    with open(f"/proc/{pid}/stat", encoding="utf-8") as handle:
        fields = handle.read().rsplit(")", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")


def wait_service(timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if run(["mariadb", "-N", "-B", "-e", "SELECT 1"], check=False).returncode == 0:
            return
        time.sleep(1)
    raise RuntimeError("MariaDB did not start")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--name", required=True)
    parser.add_argument("--target-records", type=int, required=True)
    parser.add_argument("--snapshot", required=True, help="directory with mysql/ inside")
    parser.add_argument("--datadir", default="/var/lib/mysql")
    parser.add_argument("--config-dir", default="/etc/mysql/mariadb.conf.d")
    parser.add_argument("--service", default="mariadb")
    parser.add_argument("--extra-cnf", default="")
    parser.add_argument("--timeout", type=int, default=3600)
    args = parser.parse_args()

    result = {"name": args.name}
    try:
        run(["systemctl", "stop", args.service])
        if os.path.exists(args.datadir):
            shutil.rmtree(args.datadir)
        shutil.copytree(os.path.join(args.snapshot, "mysql"), args.datadir, symlinks=True)

        cnf_lines = ["[mariadbd]", "duckdb-cdc-apply-hold=ON"]
        cnf_lines.extend(line for line in args.extra_cnf.split(";") if line)
        os.makedirs(args.config_dir, exist_ok=True)
        with open(os.path.join(args.config_dir, "z95-drain.cnf"), "w", encoding="utf-8") as handle:
            handle.write("\n".join(cnf_lines) + "\n")

        run(["sh", "-c", "sync; echo 3 > /proc/sys/vm/drop_caches"], check=False)
        run(["sh", "-c", "cat " + args.datadir + "/__duckdb.db* " + args.datadir + "/duckdb_cdc/* > /dev/null 2>&1"], check=False)
        run(["systemctl", "start", args.service])
        wait_service(180)
        query("SET GLOBAL duckdb_cdc_enabled=ON")

        deadline = time.time() + args.timeout
        last_received = -1
        stable = 0
        state = {}
        while time.time() < deadline:
            state = status()
            if state.get("Duckdb_cdc_state") == "ERROR":
                raise RuntimeError(state.get("Duckdb_cdc_error", "CDC error"))
            received = int(state.get("Duckdb_cdc_received", 0) or 0)
            if received >= args.target_records and received == last_received:
                stable += 1
                if stable >= 10:
                    break
            else:
                stable = 0
            last_received = received
            time.sleep(1)
        else:
            raise RuntimeError(f"reader did not reach {args.target_records} records in {args.timeout}s")

        pid = run(["pidof", "mariadbd"]).stdout.split()[0]
        received = int(state.get("Duckdb_cdc_received", 0) or 0)
        applied0 = int(state.get("Duckdb_cdc_applied", 0) or 0)
        cpu0 = cpu_seconds(pid)
        started = time.monotonic()
        query("SET GLOBAL duckdb_cdc_apply_hold=OFF")

        samples = []
        while time.time() < deadline:
            state = status()
            if state.get("Duckdb_cdc_state") == "ERROR":
                raise RuntimeError(state.get("Duckdb_cdc_error", "CDC error"))
            applied = int(state.get("Duckdb_cdc_applied", 0) or 0)
            samples.append((round(time.monotonic() - started, 2), applied))
            if applied >= received:
                break
            time.sleep(0.5)
        else:
            raise RuntimeError(f"apply did not drain {received - applied0} records in {args.timeout}s")

        finished = time.monotonic()
        cpu1 = cpu_seconds(pid)
        count = received - applied0
        elapsed = max(finished - started, 0.001)
        half = next((point for point in samples if point[1] - applied0 >= count / 2), None)
        longest = current = 0.0
        for (ta, aa), (tb, ab) in zip(samples, samples[1:]):
            if ab == aa:
                current += tb - ta
                longest = max(longest, current)
            else:
                current = 0.0
        result.update({
            "records": count,
            "secs": round(elapsed, 1),
            "records_per_s": round(count / elapsed),
            "first_half_records_per_s": round(count / 2 / half[0]) if half else None,
            "second_half_records_per_s": round(count / 2 / max(finished - started - half[0], 0.001)) if half else None,
            "cpu_us_per_record": round((cpu1 - cpu0) / count * 1e6, 1) if count else None,
            "longest_no_progress_s": round(longest, 1),
            "compactions": state.get("Duckdb_cdc_compactions"),
            "background_checkpoints": state.get("Duckdb_cdc_background_checkpoints"),
            "max_compaction_swap_s": round(int(state.get("Duckdb_cdc_max_compaction_swap_us", 0) or 0) / 1e6, 1),
            "max_vacuum_checkpoint_s": round(int(state.get("Duckdb_cdc_max_vacuum_checkpoint_us", 0) or 0) / 1e6, 1),
            "state": state.get("Duckdb_cdc_state"),
        })
    except Exception as exc:  # noqa: BLE001 - the JSON error is the contract
        result["error"] = str(exc)
        print(json.dumps(result))
        return 1

    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
