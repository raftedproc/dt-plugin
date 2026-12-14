#!/usr/bin/env python3
"""Per-stage CPU time per applied transaction, computed from sampler rows.

Wall-clock throughput on this host swings by 20-30 % between identical runs,
which hides the effects the toggles are supposed to have. The engine already
counts CPU microseconds per stage; the difference of two counter snapshots
divided by the number of applied transactions is far more stable, because it
does not include scheduling, page cache or disk jitter.

Usage: analyze_stages.py <artifacts-root> <label>...
"""
import csv, glob, json, os, statistics, sys

STAGES = [
    'apply_us', 'decode_us', 'injection_us', 'merge_us', 'delete_us',
    'selection_us', 'sort_keys_us', 'insert_us', 'keys_clear_us',
    'keys_create_us', 'keys_drop_us', 'keys_fill_us', 'keys_release_us',
    'commit_us', 'flush_us', 'materialize_us', 'spool_read_us', 'reclaim_us',
]


def load(path):
    with open(path, newline='', encoding='utf-8') as handle:
        rows = list(csv.DictReader(handle))
    return rows


def number(row, name):
    raw = (row.get(name) or '').strip()
    if not raw:
        return None
    try:
        return float(raw)
    except ValueError:
        return None


def profile(run_dir):
    path = os.path.join(run_dir, "samples.csv")
    if not os.path.exists(path):
        return None
    rows = load(path)
    if len(rows) < 3:
        return None
    first, last = rows[0], rows[-1]
    first_applied = number(first, 'Duckdb_cdc_applied')
    last_applied = number(last, 'Duckdb_cdc_applied')
    if first_applied is None or last_applied is None:
        return None
    applied = last_applied - first_applied
    if not applied or applied <= 0:
        return None
    out = {'applied': applied, 'seconds': len(rows)}
    for stage in STAGES:
        col = 'Duckdb_cdc_' + stage
        a, b = number(first, col), number(last, col)
        if a is None or b is None:
            continue
        delta = b - a
        if delta < 0:
            # counters reset between runs; fall back to the last value
            delta = b
        out[stage + '_per_tx_us'] = round(delta / applied, 3)
    out['cpu_per_tx_us'] = out.get('apply_us_per_tx_us')
    return out


def series(root, prefix):
    """Collect baseline and ON profiles for one toggle prefix."""
    picks = {'base': [], 'on': []}
    for run_dir in sorted(glob.glob(os.path.join(root, prefix + '-base-*', 'run-1'))):
        p = profile(run_dir)
        if p:
            picks['base'].append(p)
    for run_dir in sorted(glob.glob(os.path.join(root, prefix + '-on-*', 'run-1'))):
        p = profile(run_dir)
        if p:
            picks['on'].append(p)
    return picks


def main():
    root = sys.argv[1]
    prefixes = sys.argv[2:]
    report = {}
    for prefix in prefixes:
        picks = series(root, prefix)
        if not picks['base'] or not picks['on']:
            continue
        stages = sorted(set().union(*[set(p) for p in picks['base'] + picks['on']]))
        row = {}
        for stage in stages:
            if not stage.endswith('_per_tx_us'):
                continue
            b = [p[stage] for p in picks['base'] if stage in p and p[stage]]
            o = [p[stage] for p in picks['on'] if stage in p and p[stage]]
            if not b or not o:
                continue
            mb, mo = statistics.median(b), statistics.median(o)
            row[stage] = {
                'base': mb, 'on': mo,
                'ratio': round(mo / mb, 3) if mb else None,
                'base_runs': b, 'on_runs': o,
            }
        report[prefix] = row
    print(json.dumps(report, indent=1))


if __name__ == '__main__':
    main()
