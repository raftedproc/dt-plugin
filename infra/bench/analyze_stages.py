#!/usr/bin/env python3
"""Per-stage wall-clock time per applied transaction, computed from sampler rows.

Wall-clock throughput on this host swings by 20-30 % between identical runs,
which hides the effects the toggles are supposed to have. The engine counts
the elapsed microseconds of every apply stage; the difference of two counter
snapshots divided by the number of applied transactions is far more stable
than tx/s. These stage counters are elapsed time, not CPU time: the only CPU
counter is Duckdb_cdc_apply_thread_cpu_us, reported as
apply_thread_cpu_per_tx_us when the build has it.

The window is release..cleared from events.jsonl, the same as in paired_ab.py:
during the fill the reader keeps moving the binlog into the spool, so the whole
samples.csv would add the fill to the reader stages. A run without that window,
or with a counter that went backwards inside it, is left out and named on
stderr and under "_dropped" in the report.

Usage: analyze_stages.py <artifacts-root> <label>...
"""
import csv, glob, json, os, statistics, sys

STAGES = [
    'apply_us', 'decode_us', 'injection_us', 'merge_us', 'delete_us',
    'selection_us', 'insert_us',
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


def window(run_dir):
    path = os.path.join(run_dir, 'events.jsonl')
    if not os.path.exists(path):
        return None
    start = end = None
    with open(path, encoding='utf-8') as handle:
        for line in handle:
            try:
                event = json.loads(line)
                epoch = float(event.get('epoch'))
            except (ValueError, TypeError, AttributeError):
                continue
            if event.get('event') == 'release':
                start = epoch
            elif event.get('event') == 'cleared':
                end = epoch
    if start is None or end is None or end <= start:
        return None
    return start, end


def examine(run_dir):
    path = os.path.join(run_dir, "samples.csv")
    if not os.path.exists(path):
        return None, 'no samples.csv'
    bounds = window(run_dir)
    if bounds is None:
        return None, 'no release..cleared window in events.jsonl'
    rows = []
    for row in load(path):
        epoch = number(row, 'epoch')
        if epoch is not None and bounds[0] <= epoch <= bounds[1]:
            rows.append((epoch, row))
    rows.sort(key=lambda item: item[0])
    if len(rows) < 3:
        return None, 'fewer than 3 samples between release and cleared'
    columns = ['Duckdb_cdc_applied', 'Duckdb_cdc_apply_thread_cpu_us'] + ['Duckdb_cdc_' + s for s in STAGES]
    for col in columns:
        values = [v for v in (number(row, col) for _, row in rows) if v is not None]
        if any(right < left for left, right in zip(values, values[1:])):
            return None, 'counter reset inside the window: ' + col
    first, last = rows[0][1], rows[-1][1]
    first_applied = number(first, 'Duckdb_cdc_applied')
    last_applied = number(last, 'Duckdb_cdc_applied')
    if first_applied is None or last_applied is None:
        return None, 'Duckdb_cdc_applied is not readable'
    applied = last_applied - first_applied
    if applied <= 0:
        return None, 'the applied counter did not move inside the window'
    out = {'applied': applied, 'seconds': round(rows[-1][0] - rows[0][0], 3)}
    for stage in STAGES:
        col = 'Duckdb_cdc_' + stage
        a, b = number(first, col), number(last, col)
        if a is None or b is None:
            continue
        out[stage + '_per_tx_us'] = round((b - a) / applied, 3)
    out['apply_wall_per_tx_us'] = out.get('apply_us_per_tx_us')
    out['cpu_per_tx_us'] = out.get('apply_us_per_tx_us')
    a, b = number(first, 'Duckdb_cdc_apply_thread_cpu_us'), number(last, 'Duckdb_cdc_apply_thread_cpu_us')
    if a is not None and b is not None:
        out['apply_thread_cpu_per_tx_us'] = round((b - a) / applied, 3)
    return out, ''


def profile(run_dir):
    return examine(run_dir)[0]


def series(root, prefix):
    """Collect baseline and ON profiles for one toggle prefix."""
    picks = {'base': [], 'on': [], 'dropped': []}
    for arm in ('base', 'on'):
        for run_dir in sorted(glob.glob(os.path.join(root, prefix + '-' + arm + '-*', 'run-1'))):
            p, reason = examine(run_dir)
            if p:
                picks[arm].append(p)
            else:
                picks['dropped'].append({'run': os.path.relpath(run_dir, root), 'reason': reason})
    return picks


def main():
    root = sys.argv[1]
    prefixes = sys.argv[2:]
    report = {}
    dropped = []
    for prefix in prefixes:
        picks = series(root, prefix)
        dropped.extend(picks['dropped'])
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
    for item in dropped:
        print('dropped %s: %s' % (item['run'], item['reason']), file=sys.stderr)
    if dropped:
        report['_dropped'] = dropped
    print(json.dumps(report, indent=1))


if __name__ == '__main__':
    main()
