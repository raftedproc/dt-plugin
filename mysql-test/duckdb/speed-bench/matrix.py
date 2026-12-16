#!/usr/bin/env python3
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import statistics as st
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
DRAIN = HERE / "drain.py"
REPO = HERE.parents[2]

# The counter whose movement proves that a mechanism's code ran. A switch that is on and a counter
# that stays at zero measured the OFF path, not the mechanism.
EVIDENCE = {
    "key_table_reuse": "duckdb_cdc_key_table_reuse_runs",
    "sort_keys": "duckdb_cdc_sort_keys_runs",
    "dedup_map": "duckdb_cdc_dedup_map_runs",
    "key_arena": "duckdb_cdc_key_arena_runs",
    "int_key": "duckdb_cdc_int_key_runs",
    "dedup_batch": "duckdb_cdc_dedup_batch_rows",
    "chunk_rows": "duckdb_cdc_chunk_rows_runs",
    "stage_clear_batch": "duckdb_cdc_stage_clear_batch_runs",
    "spool_read_buffer": "duckdb_cdc_spool_read_buffer_reuses",
    "crc32_hw": "duckdb_cdc_crc32_hw_runs",
    "count_single_pass": "duckdb_cdc_count_single_pass_runs",
    "known_once": "duckdb_cdc_known_once_runs",
    "read_ahead": "duckdb_cdc_read_ahead_runs",
}


def load(path):
    return json.loads(Path(path).read_text())


def expand(config):
    experiments = config.get("experiments", [])
    values = config.get("experiment_values", {})
    base = config.get("base_variant", "exp-off")
    off_values = config.get("experiment_off", {})
    all_on = config.get("all_variant", "all-on")
    variants = {}
    settings = config.get("variant_settings", {})
    for name, spec in config["variants"].items():
        entry = {"name": name, "engine": str(resolve(spec["engine"])), "cdc": str(resolve(spec["cdc"])),
                 "flags": spec.get("flags", "")}
        entry["settings"] = dict(spec.get("settings", {}))
        variants[name] = entry
    for experiment in experiments:
        name = "on:" + experiment
        if name not in variants:
            merged = dict(variants[base]["settings"])
            merged["duckdb-cdc-exp-" + experiment] = str(values.get(experiment, "ON"))
            variants[name] = {"name": name, "engine": variants[base]["engine"],
                              "cdc": variants[base]["cdc"], "flags": variants[base]["flags"],
                              "settings": merged}
    if all_on in variants:
        for experiment in experiments:
            name = "off:" + experiment
            merged = dict(variants[all_on]["settings"])
            merged["duckdb-cdc-exp-" + experiment] = str(off_values.get(experiment, "OFF"))
            variants[name] = {"name": name, "engine": variants[all_on]["engine"],
                              "cdc": variants[all_on]["cdc"], "flags": variants[all_on]["flags"],
                              "settings": merged}
    return variants


def resolve(path):
    path = Path(path)
    return path if path.is_absolute() else (REPO / path)


def spec(variant):
    flags = variant["flags"]
    settings = " ".join("--" + key + "=" + str(value) for key, value in variant["settings"].items())
    if settings:
        flags = (flags + " " + settings).strip()
    return "|".join([variant["name"], variant["engine"], variant["cdc"], flags]).rstrip("|")


def drain_command(config, scenario, variants, runs, series, out, mode="drain", extra=None,
                  rate=0, seconds=0):
    fixture = config["fixtures"][scenario]
    command = [sys.executable, str(DRAIN), mode,
               "--root", str(fixture["root"]),
               "--variants", ",".join(spec(v) for v in variants),
               "--series", series,
               "--resume"]
    command += ["--runs", str(runs),
                "--rows", str(fixture.get("rows", 200000)),
                "--tables", str(fixture.get("tables", 8))]
    if mode == "live":
        command += ["--rate", str(rate), "--seconds", str(seconds)]
    if fixture.get("text-rows"):
        command += ["--text-rows", str(fixture["text-rows"]),
                    "--text-rate", str(fixture.get("text-rate", 400))]
    if extra:
        command += [str(value) for value in extra]
    return command


def prepare_command(config, scenario):
    fixture = config["fixtures"][scenario]
    command = [sys.executable, str(DRAIN), "prepare", "--root", str(fixture["root"]),
               "--rows", str(fixture.get("rows", 200000)),
               "--tables", str(fixture.get("tables", 8)),
               "--backlog-seconds", str(fixture.get("backlog-seconds", 60)),
               "--load-threads", str(fixture.get("load-threads", 32))]
    if fixture.get("workload"):
        command += ["--workload", fixture["workload"]]
    if fixture.get("decimal-table"):
        command += ["--decimal-table"]
    if fixture.get("text-rows"):
        command += ["--text-rows", str(fixture["text-rows"]),
                    "--text-rate", str(fixture.get("text-rate", 400))]
    return command


def prepare_fixtures(config, out, dry):
    for name in config["fixtures"]:
        fixture = config["fixtures"][name]
        root = Path(fixture["root"])
        if (root / "meta.json").exists():
            print("fixture", name, "ready")
            continue
        command = prepare_command(config, name)
        if fixture.get("engine"):
            command = ["env", "CDC_TEST_PLUGIN=" + fixture["engine"],
                       "CDC_TEST_CDC_PLUGIN=" + fixture["cdc"]] + command
        if config.get("sudo", True):
            command = ["sudo"] + command
        print("prepare", name)
        if dry:
            print(" ".join(command))
            continue
        with (out / ("prepare-" + name + ".log")).open("w") as log_file:
            result = subprocess.run(command, stdout=log_file, stderr=subprocess.STDOUT)
        if result.returncode:
            raise SystemExit("prepare failed for " + name + ", see " + str(out / ("prepare-" + name + ".log")))


def plan_runs(config):
    variants = expand(config)
    runs = []
    for entry in config["matrix"]:
        kind = entry["kind"]
        scenario = entry["scenario"]
        repeats = entry.get("repeats", 3)
        if kind == "baseline":
            pairs = [[variants[config.get("baseline_variant", "baseline")], variants[config.get("base_variant", "exp-off")]]]
        elif kind == "singles":
            base = variants[config.get("base_variant", "exp-off")]
            pairs = [[base, variants["on:" + e]] for e in config["experiments"]]
        elif kind == "leave-one-out":
            whole = variants[config.get("all_variant", "all-on")]
            pairs = [[whole, variants["off:" + e]] for e in config["experiments"]]
        elif kind == "compare":
            pairs = [[variants[a], variants[b]] for a, b in entry["pairs"]]
        elif kind == "single":
            pairs = [[variants[name]] for name in entry["variants"]]
        else:
            raise SystemExit("unknown matrix kind " + kind)
        for pair in pairs:
            run = {"kind": kind, "scenario": scenario, "variants": pair, "repeats": repeats}
            for key in ("mode", "rate", "seconds", "args"):
                if key in entry:
                    run[key] = entry[key]
            runs.append(run)
    return runs


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def module_hashes(variants):
    # The build identity of a run: two modules, hashed. A finished run is only reusable while these
    # are the modules it was measured with, so a rebuild invalidates it instead of silently keeping it.
    return {str(path): (sha256_file(path) if Path(path).is_file() else None)
            for variant in variants for path in (variant["engine"], variant["cdc"])}


def run_id(entry, repeat):
    left = entry["variants"][0]["name"].replace(":", "_")
    right = entry["variants"][1]["name"].replace(":", "_") if len(entry["variants"]) > 1 else "single"
    return "%s__%s__%s__%s__r%d" % (entry["scenario"], entry.get("mode", "drain"), left, right, repeat)


def finished(out, run_id, modules):
    marker = out / run_id / "done.json"
    if not marker.exists():
        return False
    try:
        record = json.loads(marker.read_text())
    except ValueError:
        return False
    return record.get("exit") == 0 and record.get("modules") == modules


def execute(config, entry, out, dry):
    modules = module_hashes(entry["variants"])
    for repeat in range(entry["repeats"]):
        rid = run_id(entry, repeat)
        if finished(out, rid, modules):
            print("skip", rid)
            continue
        directory = out / rid
        directory.mkdir(parents=True, exist_ok=True)
        variants = (list(reversed(entry["variants"]))
                    if repeat % 2 and len(entry["variants"]) == 2 else entry["variants"])
        command = drain_command(config, entry["scenario"], variants, 1, rid, out,
                                entry.get("mode", "drain"), entry.get("args", []),
                                entry.get("rate", 0), entry.get("seconds", 0))
        if config.get("sudo", True):
            command = ["sudo"] + command
        (directory / "command.txt").write_text(" ".join(command) + "\n")
        print("run", rid)
        if dry:
            print(" ".join(command))
            continue
        started = time.time()
        with (directory / "stdout.log").open("w") as out_file, (directory / "stderr.log").open("w") as err_file:
            result = subprocess.run(command, stdout=out_file, stderr=err_file)
        record = {"run_id": rid, "command": command, "exit": result.returncode,
                  "modules": modules,
                  "seconds": round(time.time() - started, 3)}
        if result.returncode == 0:
            copy_results(config, entry["scenario"], directory, rid)
        (directory / "done.json").write_text(json.dumps(record, indent=1))
        if config.get("sudo", True) and os.environ.get("SUDO_UID"):
            uid, gid = int(os.environ["SUDO_UID"]), int(os.environ.get("SUDO_GID", "0"))
            for path in directory.rglob("*"):
                try:
                    os.chown(path, uid, gid)
                except OSError:
                    pass
            os.chown(directory, uid, gid)
        if result.returncode:
            print("failed", rid, "see", directory / "stderr.log")
            if not config.get("keep_going"):
                raise SystemExit(1)


def copy_results(config, scenario, directory, rid):
    runs_dir = Path(config["fixtures"][scenario]["root"]) / "runs"
    target = directory / "results"
    target.mkdir(exist_ok=True)
    if not runs_dir.exists():
        return
    for path in runs_dir.glob("*.json"):
        if not path.name.startswith(rid + "-"):
            continue
        try:
            payload = json.loads(path.read_text())
        except ValueError:
            continue
        shutil.copy2(path, target / path.name)


COUNTERS = ("merge_us", "selection_us", "keys_create_us", "keys_shape_us", "keys_drop_us",
            "keys_fill_us", "keys_clear_us", "keys_release_us", "delete_us", "insert_us",
            "flush_only_us", "commit_us", "materialize_us", "stage_rows", "flush_keys_total",
            "dedup_cross_hits", "stage_chunk_allocs", "rows_deleted", "rows_inserted")


def plan_repeat(rid):
    """The repeat a run belongs to. drain.py appends its own command, variant and run to the series
    the matrix gave it, so only the field before that suffix belongs to the plan."""
    parts = rid.split("__")
    if len(parts) < 5:
        return None
    return parts[4].split("-", 1)[0]


def collect(out):
    rows = []
    seen = set()
    for path in sorted(out.glob("*/results/*.json")):
        try:
            payload = json.loads(path.read_text())
        except ValueError:
            continue
        rid = payload.get("run_id", path.stem)
        if rid in seen:
            continue
        seen.add(rid)
        fingerprint = payload.get("fingerprint", {}) or {}
        for result in payload.get("results", []):
            live = "applied_during" in result
            row = {"run_id": rid, "variant": result.get("variant", "").split("|")[0],
                   "scenario": rid.split("__")[0], "mode": "live" if live else "drain",
                   "repeat": plan_repeat(rid), "order": result.get("run"),
                   "engine": fingerprint.get("engine_sha256", ""),
                   "cdc": fingerprint.get("cdc_sha256", ""),
                   "fingerprint": fingerprint}
            if live:
                row.update({"applied_during": result.get("applied_during"),
                            "cpu_us_per_tx": result.get("cpu_us_per_tx"),
                            "age_p50": result.get("age_p50"), "age_max": result.get("age_max"),
                            "source_tps": result.get("source_tps")})
            else:
                counters = result.get("stage_counters", {})
                flushes = int(result.get("flushes") or 0)
                per_flush = {}
                if flushes:
                    per_flush = {name: counters.get("duckdb_cdc_" + name, 0) / flushes
                                 for name in COUNTERS}
                row.update({"seconds": result.get("seconds"), "tx_per_s": result.get("tx_per_s"),
                            "cpu_us_per_tx": result.get("cpu_us_per_tx"),
                            "hash_ok": result.get("hash_ok"), "flushes": flushes,
                            "per_flush": per_flush})
            rows.append(row)
    return rows


def verify(out, config):
    problems = 0
    checked = 0
    expected_zero = set(config.get("expected_zero", []))
    for path in sorted(out.glob("*/results/*.json")):
        try:
            payload = json.loads(path.read_text())
        except ValueError:
            print("unreadable", path)
            problems += 1
            continue
        for result in payload.get("results", []):
            label = result.get("variant", "").split("|")[0]
            live = "applied_during" in result
            if "epoch_after" in result and "epoch_before" in result:
                if int(result["epoch_after"]) < int(result["epoch_before"]):
                    print("reconnected", payload.get("run_id"), label)
                    problems += 1
            if "hash_ok" in result and result["hash_ok"] is not True:
                print("hash mismatch", payload.get("run_id"), label)
                problems += 1
            counters = result.get("stage_counters", {})
            settings = result.get("settings", {})
            for experiment, counter in EVIDENCE.items():
                key = "duckdb_cdc_exp_" + experiment
                if key not in settings or (live and not counters):
                    continue
                value = str(settings[key])
                switched = value.upper() == "ON" or (value.isdigit() and int(value) > 0)
                moved = int(counters.get(counter, 0) or 0) > 0
                checked += 1
                if switched and not moved and experiment not in expected_zero:
                    print("no evidence", payload.get("run_id"), label, experiment, counter, "= 0")
                    problems += 1
                elif not switched and moved:
                    print("leak", payload.get("run_id"), label, experiment, counter,
                          "= " + str(counters.get(counter)))
                    problems += 1
    print("verified", checked, "switch readings,", problems, "problems")
    return problems


def aggregate(out):
    rows = collect(out)
    groups = {}
    for row in rows:
        groups.setdefault((row["scenario"], row["variant"], row["mode"], row["engine"], row["cdc"]),
                          []).append(row)
    summary = []
    for (scenario, variant, mode, engine, cdc), members in sorted(groups.items()):
        entry = {"scenario": scenario, "variant": variant, "mode": mode,
                 "engine": engine[:12], "cdc": cdc[:12], "runs": len(members)}
        if mode == "drain":
            good = [m for m in members if m.get("hash_ok")]
            entry["verified"] = len(good)
            entry["tx_per_s_median"] = st.median([m["tx_per_s"] for m in good]) if good else None
            entry["cpu_us_per_tx_median"] = (st.median([m["cpu_us_per_tx"] for m in good])
                                             if good else None)
            names = set()
            for m in good:
                names.update(m["per_flush"])
            entry["per_flush_median"] = {
                name: st.median([m["per_flush"][name] for m in good if name in m["per_flush"]])
                for name in sorted(names)}
        else:
            entry["applied_median"] = st.median([m["applied_during"] for m in members])
            entry["cpu_us_per_tx_median"] = st.median([m["cpu_us_per_tx"] for m in members])
            ages = [m["age_p50"] for m in members if m["age_p50"] is not None]
            entry["age_p50_median"] = st.median(ages) if ages else None
            worst = [m["age_max"] for m in members if m["age_max"] is not None]
            entry["age_max_max"] = max(worst) if worst else None
        summary.append(entry)
    repeats = {}
    for m in rows:
        parts = m["run_id"].split("__")
        if len(parts) < 5 or m.get("repeat") is None:
            continue
        scenario, mode, left, right, repeat = parts[0], parts[1], parts[2], parts[3], m["repeat"]
        group = repeats.setdefault((scenario, mode, left, right, repeat), {"pair": (left, right), "sides": {}})
        group["sides"][m["variant"]] = m
    pairs = []
    for (scenario, mode, left, right, repeat), group in sorted(repeats.items()):
        sides = group["sides"]
        if left not in sides or right not in sides:
            continue
        l, r = sides[left], sides[right]
        first = left if (l.get("order") or 0) <= (r.get("order") or 0) else right
        record = {"scenario": scenario, "mode": mode, "repeat": repeat,
                  "left": left, "right": right, "first": first,
                  "order": "AB" if first == left else "BA"}
        if mode == "drain" and l.get("tx_per_s") and r.get("tx_per_s"):
            record["tx_per_s_ratio"] = r["tx_per_s"] / l["tx_per_s"]
            for name in sorted(set(l["per_flush"]) & set(r["per_flush"])):
                if l["per_flush"][name]:
                    record.setdefault("per_flush_ratio", {})[name] = (
                        r["per_flush"][name] / l["per_flush"][name])
        elif mode == "live" and l.get("applied_during") and r.get("applied_during"):
            record["applied_ratio"] = r["applied_during"] / l["applied_during"]
            if l.get("age_p50") and r.get("age_p50"):
                record["age_p50_ratio"] = r["age_p50"] / l["age_p50"]
        pairs.append(record)
    (out / "aggregate.json").write_text(json.dumps({"groups": summary, "pairs": pairs}, indent=1))
    print(json.dumps({"groups": summary, "pairs": pairs}, indent=1))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["plan", "dry-run", "prepare", "run", "aggregate", "verify"])
    parser.add_argument("--config")
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    if args.command in ("plan", "dry-run", "prepare", "run") and not args.config:
        raise SystemExit("--config is required for " + args.command)
    config = load(args.config) if args.config else {}
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    if os.environ.get("SUDO_UID"):
        os.chown(out, int(os.environ["SUDO_UID"]), int(os.environ.get("SUDO_GID", "0")))
    if args.command == "aggregate":
        aggregate(out)
        return
    if args.command == "verify":
        raise SystemExit(verify(out, config))
    if args.command == "prepare":
        missing = sorted({str(path)
                          for fixture in config.get("fixtures", {}).values()
                          for path in (fixture.get("engine"), fixture.get("cdc"))
                          if path and not Path(path).is_file()})
        if missing:
            raise SystemExit("missing fixture modules: " + ", ".join(missing))
        prepare_fixtures(config, out, False)
        return
    entries = plan_runs(config)
    if args.command in ("run", "dry-run"):
        missing = sorted({str(path)
                          for entry in entries
                          for variant in entry["variants"]
                          for path in (variant["engine"], variant["cdc"])
                          if not Path(path).is_file()})
        if missing:
            raise SystemExit("missing modules: " + ", ".join(missing))
    if args.command == "plan":
        for entry in entries:
            for repeat in range(entry["repeats"]):
                print(run_id(entry, repeat))
        return
    dry = args.command == "dry-run"
    if dry:
        prepare_fixtures(config, out, True)
    for entry in entries:
        execute(config, entry, out, dry)


if __name__ == "__main__":
    main()
