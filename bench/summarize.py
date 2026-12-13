#!/usr/bin/env python3
'''Aggregate bench artifacts into summary.csv, summary.json and summary.md.

The summarizer is deliberately dependency-free: it reads the CSV/JSON files
the entry scripts leave in a run directory and derives the same numbers a
reader would compute by hand. It can be called on one run directory or on a
label directory that contains run-1, run-2, ... subdirectories; in the latter
case it also writes a rollup with the spread across runs.

Statistical conventions: percentiles use linear interpolation between the two
neighbouring order statistics; stdev is the sample standard deviation; CV is
stdev / mean * 100. Per-interval rates come from consecutive 1 Hz samples and
carry a +/- one sample tolerance at the window edges.
'''

from __future__ import annotations

import argparse
import csv
import json
import math
import re
import statistics
import sys
from datetime import datetime, timezone
from pathlib import Path


# Lower-case status names as they appear in samples.csv (the sampler keeps the
# plugin's canonical case, the summarizer looks them up case-insensitively).
APPLIED = 'duckdb_cdc_applied'
SRC_TX = 'duckdb_cdc_src_transactions'
LAG = 'duckdb_cdc_apply_lag_seconds'
COMMIT_TS = 'duckdb_cdc_applied_commit_timestamp'
BACKLOG = 'duckdb_cdc_backlog_records'
BUFFERED = 'duckdb_cdc_buffered_records'
APPLY_US = 'duckdb_cdc_apply_us'
CPU_US = 'duckdb_cdc_apply_thread_cpu_us'
STATE = 'duckdb_cdc_state'
BATCHES = 'duckdb_cdc_batches'
BATCH_RECORDS = 'duckdb_cdc_batch_records'

UNITS = {
    'applied_per_s': 'tx/s',
    'source_per_s': 'tx/s',
    'batches_per_s': 'batches/s',
    'batch_size': 'records/batch',
    'apply_us_per_tx': 'us/tx',
    'apply_cpu_us_per_tx': 'us/tx',
    'apply_lag_s': 's',
    'backlog_records': 'records',
    'buffered_records': 'records',
    'commit_age_s': 's',
}

LABELS = {
    'applied_per_s': 'применено транзакций',
    'source_per_s': 'прочитано транзакций из источника',
    'batches_per_s': 'батчей применения',
    'batch_size': 'записей в батче',
    'apply_us_per_tx': 'время apply на транзакцию',
    'apply_cpu_us_per_tx': 'CPU apply-потока на транзакцию',
    'apply_lag_s': 'лаг видимости',
    'backlog_records': 'бэклог CDC',
    'buffered_records': 'внутренний буфер CDC',
    'commit_age_s': 'возраст применённого коммита',
}

SCENARIO_TITLES = {
    'live': 'Живой поток (sysbench -> source, CDC применяет)',
    'drain': 'Разбор накопленного бэклога',
    'paced': 'Paced replay бэклога (duckdb_cdc_reader_max_tps)',
    'a': 'A: sysbench -> MariaDB напрямую (baseline)',
    'b': 'B: sysbench -> ProxySQL, все правила выключены',
    'c': 'C: sysbench -> ProxySQL, правило отчётов активно (hostgroup 30)',
    'd': 'D: аналитические запросы -> DuckDB, напрямую и через ProxySQL',
    'e': 'E: аналитические запросы -> обычная InnoDB MariaDB (source)',
}

ROLLUP_KEYS = [
    ('cdc.measure.applied_per_s', 'mean', 'apply tx/s, среднее по окну'),
    ('cdc.measure.applied_per_s', 'p95', 'apply tx/s, p95 по секундам'),
    ('cdc.measure.source_per_s', 'mean', 'tx/s из источника, среднее'),
    ('cdc.measure.apply_lag_s', 'p50', 'лаг видимости, p50'),
    ('cdc.measure.apply_lag_s', 'p95', 'лаг видимости, p95'),
    ('cdc.measure.apply_lag_s', 'max', 'лаг видимости, max'),
    ('cdc.measure.apply_us_per_tx', 'mean', 'apply, мкс/транзакция'),
    ('cdc.measure.apply_cpu_us_per_tx', 'mean', 'CPU apply, мкс/транзакция'),
    ('cdc.measure.batch_size', 'mean', 'записей в батче'),
    ('cdc.drain.applied_per_s', 'mean', 'разбор бэклога, tx/s'),
    ('cdc.drain.apply_lag_s', 'p95', 'лаг при разборе, p95'),
    ('cdc.timing.catchup_s', 'value', 'догон после нагрузки, с'),
    ('cdc.timing.drain_s', 'value', 'время разбора бэклога, с'),
    ('sysbench.measure.tps', 'value', 'sysbench TPS'),
    ('sysbench.measure.latency_p95_ms', 'value', 'sysbench latency p95, ms'),
]


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description='Summarize one bench run directory or a label directory.',
    )
    parser.add_argument('path', help='run directory or label directory')
    parser.add_argument('--quiet', action='store_true')
    return parser.parse_args(argv)


def read_json(path: Path) -> dict:
    try:
        with open(path, encoding='utf-8') as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def read_events(path: Path) -> list[dict]:
    events: list[dict] = []
    if not path.exists():
        return events
    with open(path, encoding='utf-8') as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                item = json.loads(line)
            except ValueError:
                continue
            if isinstance(item, dict) and 'event' in item and 'epoch' in item:
                events.append(item)
    return events


def find_event(events: list[dict], name: str) -> float | None:
    for event in events:
        if event.get('event') == name:
            try:
                return float(event['epoch'])
            except (TypeError, ValueError):
                return None
    return None


def read_samples(path: Path) -> list[dict[str, str]]:
    if not path.exists():
        return []
    rows: list[dict[str, str]] = []
    with open(path, encoding='utf-8', newline='') as handle:
        reader = csv.DictReader(handle)
        for raw in reader:
            row = {str(key).lower(): value for key, value in raw.items() if key is not None}
            rows.append(row)
    return rows


def as_float(value: object) -> float | None:
    if value is None:
        return None
    if isinstance(value, (int, float)):
        return float(value)
    text = str(value).strip()
    if not text or text.lower() in ('null', 'none'):
        return None
    try:
        return float(text)
    except ValueError:
        return None


def percentile(sorted_values: list[float], percent: float) -> float:
    if not sorted_values:
        return float('nan')
    if len(sorted_values) == 1:
        return sorted_values[0]
    position = (len(sorted_values) - 1) * percent / 100.0
    lower = int(math.floor(position))
    upper = int(math.ceil(position))
    if lower == upper:
        return sorted_values[lower]
    fraction = position - lower
    return sorted_values[lower] + (sorted_values[upper] - sorted_values[lower]) * fraction


def describe(values: list[float]) -> dict[str, float]:
    cleaned = [float(value) for value in values if value is not None and not math.isnan(float(value))]
    if not cleaned:
        return {}
    cleaned.sort()
    count = len(cleaned)
    mean = statistics.fmean(cleaned)
    stdev = statistics.stdev(cleaned) if count > 1 else 0.0
    median = statistics.median(cleaned)
    deviations = sorted(abs(value - median) for value in cleaned)
    result: dict[str, float] = {
        'n': float(count),
        'mean': mean,
        'median': median,
        'p50': percentile(cleaned, 50),
        'p95': percentile(cleaned, 95),
        'p99': percentile(cleaned, 99),
        'min': cleaned[0],
        'max': cleaned[-1],
        'stdev': stdev,
        'mad': statistics.median(deviations),
    }
    result['cv_pct'] = (stdev / mean * 100.0) if mean else 0.0
    return result


def rows_in_window(samples: list[dict[str, str]], key: str, start: float, end: float,
                   tolerance: float = 1.5) -> list[tuple[float, float]]:
    points: list[tuple[float, float]] = []
    for row in samples:
        epoch = as_float(row.get('epoch'))
        value = as_float(row.get(key))
        if epoch is None or value is None:
            continue
        if start - tolerance <= epoch <= end + tolerance:
            points.append((epoch, value))
    points.sort()
    return points


def gauge_metrics(samples: list[dict[str, str]], key: str, start: float, end: float) -> dict[str, float]:
    return describe([value for _, value in rows_in_window(samples, key, start, end, tolerance=0.0)])


def counter_metrics(samples: list[dict[str, str]], key: str, start: float, end: float) -> dict[str, float]:
    points = rows_in_window(samples, key, start, end)
    if len(points) < 2:
        return {}
    first_epoch, first_value = points[0]
    last_epoch, last_value = points[-1]
    seconds = last_epoch - first_epoch
    delta = last_value - first_value
    if seconds <= 0 or delta < 0:
        return {}
    rates: list[float] = []
    for (left_epoch, left_value), (right_epoch, right_value) in zip(points, points[1:]):
        step = right_epoch - left_epoch
        if step > 0 and right_value >= left_value:
            rates.append((right_value - left_value) / step)
    result = describe(rates)
    if not result:
        return {}
    result['interval_mean'] = result['mean']
    result['mean'] = delta / seconds
    result['delta'] = delta
    result['window_s'] = seconds
    return result


def ratio_metrics(samples: list[dict[str, str]], numerator: str, denominator: str,
                  start: float, end: float) -> dict[str, float]:
    pairs: list[tuple[float, float, float]] = []
    for row in samples:
        epoch = as_float(row.get('epoch'))
        top = as_float(row.get(numerator))
        bottom = as_float(row.get(denominator))
        if epoch is None or top is None or bottom is None:
            continue
        if start - 1.5 <= epoch <= end + 1.5:
            pairs.append((epoch, top, bottom))
    pairs.sort()
    if len(pairs) < 2:
        return {}
    ratios: list[float] = []
    for (_, top_a, bottom_a), (_, top_b, bottom_b) in zip(pairs, pairs[1:]):
        delta_top = top_b - top_a
        delta_bottom = bottom_b - bottom_a
        if delta_bottom > 0 and delta_top >= 0:
            ratios.append(delta_top / delta_bottom)
    result = describe(ratios)
    if not result:
        return {}
    total_top = pairs[-1][1] - pairs[0][1]
    total_bottom = pairs[-1][2] - pairs[0][2]
    if total_bottom > 0:
        result['mean'] = total_top / total_bottom
    return result


def commit_age_metrics(samples: list[dict[str, str]], start: float, end: float) -> dict[str, float]:
    ages: list[float] = []
    for row in samples:
        epoch = as_float(row.get('epoch'))
        stamp = as_float(row.get(COMMIT_TS))
        if epoch is None or stamp is None or stamp <= 0:
            continue
        if not (start - 0.5 <= epoch <= end + 0.5):
            continue
        if stamp > 1e15:
            stamp = stamp / 1e6
        elif stamp > 1e12:
            stamp = stamp / 1e3
        ages.append(epoch - stamp)
    return describe(ages)


def build_windows(events: list[dict], samples: list[dict[str, str]]) -> dict[str, tuple[float, float]]:
    windows: dict[str, tuple[float, float]] = {}
    last_epoch = as_float(samples[-1].get('epoch')) if samples else None
    measure_start = find_event(events, 'measure_start')
    load_end = find_event(events, 'load_end')
    if measure_start is not None and load_end is not None and load_end > measure_start:
        windows['measure'] = (measure_start, load_end)
    caught_up = find_event(events, 'caught_up')
    if load_end is not None and caught_up is not None and caught_up > load_end:
        windows['catchup'] = (load_end, caught_up)
    fill_start = find_event(events, 'fill_start')
    fill_end = find_event(events, 'fill_end')
    if fill_start is not None and fill_end is not None and fill_end > fill_start:
        windows['fill'] = (fill_start, fill_end)
    release = find_event(events, 'release')
    if release is not None:
        cleared = find_event(events, 'cleared')
        end = cleared if cleared is not None and cleared > release else last_epoch
        if end is not None and end > release:
            windows['drain'] = (release, end)
    return windows


def collect_cdc(samples: list[dict[str, str]], events: list[dict]) -> dict:
    warnings: list[str] = []
    metrics: dict[str, dict[str, dict[str, float]]] = {}
    states: dict[str, list[str]] = {}
    windows = build_windows(events, samples)
    if not samples:
        return {'windows': {}, 'metrics': {}, 'states': {}, 'timings': {}, 'warnings': warnings}
    header = set(samples[0].keys())
    for needed in (APPLIED, SRC_TX, LAG, BACKLOG, APPLY_US, BATCHES, BATCH_RECORDS):
        if needed not in header:
            warnings.append('samples.csv has no column ' + needed + '; some CDC metrics are skipped')
            break
    for window_name, (start, end) in windows.items():
        window_metrics: dict[str, dict[str, float]] = {}
        for label, key in (('applied_per_s', APPLIED), ('source_per_s', SRC_TX), ('batches_per_s', BATCHES)):
            stats = counter_metrics(samples, key, start, end)
            if stats:
                window_metrics[label] = stats
        for label, key in (('apply_lag_s', LAG), ('backlog_records', BACKLOG), ('buffered_records', BUFFERED)):
            stats = gauge_metrics(samples, key, start, end)
            if stats:
                window_metrics[label] = stats
        stats = ratio_metrics(samples, APPLY_US, APPLIED, start, end)
        if stats:
            window_metrics['apply_us_per_tx'] = stats
        stats = ratio_metrics(samples, CPU_US, APPLIED, start, end)
        if stats:
            window_metrics['apply_cpu_us_per_tx'] = stats
        stats = ratio_metrics(samples, BATCH_RECORDS, BATCHES, start, end)
        if stats:
            window_metrics['batch_size'] = stats
        stats = commit_age_metrics(samples, start, end)
        if stats:
            window_metrics['commit_age_s'] = stats
            if stats.get('median', 0.0) < -1.0:
                warnings.append('commit_age_s is negative in window ' + window_name
                                + ': the applied commit timestamp and the sampler clock disagree')
        if window_metrics:
            metrics[window_name] = window_metrics
        window_states = sorted({str(row.get(STATE)).strip() for row in samples
                                if start <= (as_float(row.get('epoch')) or start) <= end
                                and row.get(STATE)})
        if window_states:
            states[window_name] = window_states
    timings: dict[str, float] = {}
    for name in ('measure_start', 'load_end', 'caught_up', 'fill_start', 'fill_end', 'release', 'cleared'):
        value = find_event(events, name)
        if value is not None:
            timings[name] = value
    if 'load_end' in timings and 'caught_up' in timings:
        timings['catchup_s'] = timings['caught_up'] - timings['load_end']
    if 'release' in timings and 'cleared' in timings:
        timings['drain_s'] = timings['cleared'] - timings['release']
        timings['cleared'] = 1.0
    elif 'release' in timings:
        timings['cleared'] = 0.0
    if 'fill_start' in timings and 'fill_end' in timings:
        timings['fill_s'] = timings['fill_end'] - timings['fill_start']
    if 'release' in timings:
        backlog_at_release = None
        for row in samples:
            epoch = as_float(row.get('epoch'))
            if epoch is None or epoch < timings['release'] - 1.5:
                continue
            backlog_at_release = as_float(row.get(BACKLOG))
            if backlog_at_release is not None:
                break
        if backlog_at_release is not None:
            timings['backlog_at_release'] = backlog_at_release
    return {'windows': {name: {'start': start, 'end': end, 'duration_s': end - start}
                        for name, (start, end) in windows.items()},
            'metrics': metrics, 'states': states, 'timings': timings, 'warnings': warnings}


def parse_sysbench(text: str) -> dict:
    result: dict[str, float] = {}
    intervals: list[dict[str, float]] = []
    interval_pattern = re.compile(
        r'\[\s*(\d+)s\s*\]\s+thds:\s*(\d+)\s+tps:\s*([\d.]+)\s+qps:\s*([\d.]+)'
        r'.*?lat \(ms,95%\):\s*([\d.]+).*?err/s:\s*([\d.]+)'
    )
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        match = interval_pattern.match(line)
        if not match:
            continue
        intervals.append({
            't': float(match.group(1)),
            'threads': float(match.group(2)),
            'tps': float(match.group(3)),
            'qps': float(match.group(4)),
            'lat_p95_ms': float(match.group(5)),
            'err_per_s': float(match.group(6)),
        })
    merged = ' '.join(text.split())
    def grab(pattern: str) -> float | None:
        match = re.search(pattern, merged)
        if not match:
            return None
        try:
            return float(match.group(1).replace(',', ''))
        except ValueError:
            return None
    transactions = grab(r'transactions:\s*(\d+)\s*\(([\d.]+) per sec')
    result['transactions'] = transactions
    result['tps'] = grab(r'transactions:\s*\d+\s*\(([\d.]+) per sec')
    result['queries'] = grab(r'queries:\s*(\d+)')
    result['qps'] = grab(r'queries:\s*\d+\s*\(([\d.]+) per sec')
    result['ignored_errors'] = grab(r'ignored errors:\s*(\d+)')
    result['reconnects'] = grab(r'reconnects:\s*(\d+)')
    result['total_time_s'] = grab(r'total time:\s*([\d.]+)s')
    result['latency_min_ms'] = grab(r'min:\s*([\d.]+)')
    result['latency_avg_ms'] = grab(r'avg:\s*([\d.]+)')
    result['latency_max_ms'] = grab(r'max:\s*([\d.]+)')
    result['latency_p95_ms'] = grab(r'95th percentile:\s*([\d.]+)')
    result['latency_sum_ms'] = grab(r'sum:\s*([\d.]+)')
    result['intervals'] = intervals
    return {key: value for key, value in result.items() if value is not None}


def collect_sysbench(run_dir: Path) -> dict:
    phases: dict[str, dict] = {}
    interval_rows: list[dict[str, object]] = []
    for path in sorted(run_dir.glob('sysbench-*.txt')):
        phase = path.stem.replace('sysbench-', '', 1)
        text = path.read_text(encoding='utf-8', errors='replace')
        parsed = parse_sysbench(text)
        intervals = parsed.pop('intervals', [])
        phase_entry: dict[str, object] = {'final': parsed}
        if intervals:
            phase_entry['intervals'] = {
                'tps': describe([float(item['tps']) for item in intervals]),
                'lat_p95_ms': describe([float(item['lat_p95_ms']) for item in intervals]),
                'err_per_s': describe([float(item['err_per_s']) for item in intervals]),
            }
            for item in intervals:
                interval_rows.append({'phase': phase, **item})
        if parsed or intervals:
            phases[phase] = phase_entry
    if interval_rows:
        with open(run_dir / 'sysbench-intervals.csv', 'w', encoding='utf-8', newline='') as handle:
            writer = csv.DictWriter(handle, fieldnames=['phase', 't', 'threads', 'tps', 'qps', 'lat_p95_ms', 'err_per_s'])
            writer.writeheader()
            writer.writerows(interval_rows)
    return phases


def collect_queries(run_dir: Path) -> list[dict]:
    groups: dict[tuple[str, str], dict[str, object]] = {}
    for path in sorted(run_dir.glob('queries-*.csv')):
        with open(path, encoding='utf-8', newline='') as handle:
            for row in csv.DictReader(handle):
                if (row.get('phase') or '').strip() != 'measure':
                    continue
                target = (row.get('target') or path.stem).strip()
                query = (row.get('query') or 'query').strip()
                key = (target, query)
                entry = groups.setdefault(key, {'latencies': [], 'errors': 0, 'rows': 0})
                latency = as_float(row.get('latency_ms'))
                if latency is not None:
                    entry['latencies'].append(latency)  # type: ignore[union-attr]
                if (row.get('status') or 'ok').strip() != 'ok':
                    entry['errors'] = int(entry['errors']) + 1
                rows = as_float(row.get('rows'))
                if rows is not None:
                    entry['rows'] = int(entry['rows']) + int(rows)
    result: list[dict] = []
    for (target, query), entry in sorted(groups.items()):
        stats = describe(entry['latencies'])  # type: ignore[arg-type]
        stats['errors'] = float(entry['errors'])
        stats['rows'] = float(entry['rows'])
        result.append({'target': target, 'query': query, 'stats': stats})
    return result


def collect_digests(run_dir: Path) -> list[dict]:
    rows: list[dict] = []
    for path in sorted(run_dir.glob('proxysql-digest-*.tsv')):
        with open(path, encoding='utf-8', errors='replace') as handle:
            for line in handle:
                line = line.rstrip('\n')
                if not line or line.startswith('#'):
                    continue
                parts = line.split('\t')
                if len(parts) < 3:
                    continue
                rows.append({
                    'hostgroup': parts[0],
                    'digest': parts[1],
                    'count_star': as_float(parts[2]),
                    'sum_time_us': as_float(parts[3]) if len(parts) > 3 else None,
                    'source': path.stem,
                })
    return rows


def fmt(value: object) -> str:
    if value is None:
        return '-'
    try:
        number = float(value)
    except (TypeError, ValueError):
        return str(value)
    if math.isnan(number) or math.isinf(number):
        return '-'
    if abs(number) >= 1000:
        return f'{number:.0f}'
    if abs(number) >= 10:
        return f'{number:.1f}'
    if abs(number) >= 1:
        return f'{number:.2f}'
    return f'{number:.4f}'


def fmt_epoch(value: object) -> str:
    try:
        number = float(value)
    except (TypeError, ValueError):
        return '-'
    if not math.isfinite(number):
        return '-'
    try:
        return datetime.fromtimestamp(number, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    except (OverflowError, OSError, ValueError):
        return fmt(value)


def flatten(summary: dict) -> list[dict[str, object]]:
    label = summary.get('meta', {}).get('label', '')
    scenario = summary.get('meta', {}).get('scenario', '')
    run = summary.get('meta', {}).get('run', '')
    rows: list[dict[str, object]] = []
    def add(scope: str, window: str, metric: str, stat: str, value: object, unit: str) -> None:
        if value is None:
            return
        try:
            number = float(value)
        except (TypeError, ValueError):
            return
        rows.append({'label': label, 'scenario': scenario, 'run': run, 'scope': scope,
                     'window': window, 'metric': metric, 'stat': stat,
                     'value': number, 'unit': unit})
    for window, metrics in summary.get('cdc', {}).get('metrics', {}).items():
        for metric, stats in metrics.items():
            for stat, value in stats.items():
                if stat in ('delta', 'window_s', 'interval_mean'):
                    continue
                add('cdc', window, metric, stat, value,
                    '' if stat == 'n' else UNITS.get(metric, ''))
    for metric, value in summary.get('cdc', {}).get('timings', {}).items():
        if metric.endswith('_start') or metric.endswith('_end'):
            continue
        add('cdc', 'timing', metric, 'value', value, 's' if metric.endswith('_s') else '')
    for phase, entry in summary.get('sysbench', {}).items():
        for metric, value in entry.get('final', {}).items():
            add('sysbench', phase, metric, 'value', value, 'ms' if metric.endswith('_ms') else '')
        for metric, stats in entry.get('intervals', {}).items():
            for stat, value in stats.items():
                add('sysbench', phase, metric, stat, value, 'ms' if metric.endswith('_ms') else '')
    for item in summary.get('queries', []):
        for stat, value in item.get('stats', {}).items():
            add('queries', item['target'], item['query'], stat, value, 'ms' if stat.endswith('_ms') else '')
    return rows


def write_run_summary(run_dir: Path, summary: dict) -> None:
    (run_dir / 'summary.json').write_text(json.dumps(summary, indent=2, sort_keys=True, ensure_ascii=False) + '\n', encoding='utf-8')
    rows = flatten(summary)
    with open(run_dir / 'summary.csv', 'w', encoding='utf-8', newline='') as handle:
        writer = csv.DictWriter(handle, fieldnames=['label', 'scenario', 'run', 'scope', 'window',
                                                    'metric', 'stat', 'value', 'unit'])
        writer.writeheader()
        writer.writerows(rows)
    (run_dir / 'summary.md').write_text(render_run_markdown(summary), encoding='utf-8')


def render_metric_table(metrics: dict[str, dict[str, float]]) -> list[str]:
    lines = ['| метрика | mean | p50 | p95 | p99 | max | n |',
             '|---|---:|---:|---:|---:|---:|---:|']
    for metric in sorted(metrics):
        stats = metrics[metric]
        if not stats:
            continue
        lines.append('| ' + LABELS.get(metric, metric) + ' | ' + ' | '.join(
            fmt(stats.get(key)) for key in ('mean', 'p50', 'p95', 'p99', 'max', 'n')) + ' |')
    return lines


def render_run_markdown(summary: dict) -> str:
    meta = summary.get('meta', {})
    lines: list[str] = []
    label = meta.get('label', 'benchmark')
    scenario = meta.get('scenario', '')
    title = str(meta.get('scenario_title') or SCENARIO_TITLES.get(scenario, scenario or 'Прогон'))
    lines.append('# ' + str(label) + ((' / run ' + str(meta.get('run'))) if meta.get('run') else ''))
    lines.append('')
    lines.append('**Сценарий:** ' + title)
    lines.append('')
    facts = [
        ('метка', meta.get('label')),
        ('сценарий', scenario),
        ('прогон', meta.get('run')),
        ('начало', meta.get('started_at')),
        ('окончание', meta.get('finished_at')),
        ('статус', meta.get('status')),
        ('git', meta.get('git_commit')),
        ('source', meta.get('source_version')),
        ('replica', meta.get('replica_version')),
        ('sysbench', meta.get('client_sysbench')),
        ('proxysql', meta.get('proxysql_version')),
        ('потоки', meta.get('threads')),
        ('rate', meta.get('rate')),
        ('pace', meta.get('pace')),
        ('fill_seconds', meta.get('fill_seconds')),
        ('fill_rate', meta.get('fill_rate')),
        ('длительность', meta.get('duration')),
        ('таблиц', meta.get('tables')),
        ('route_ok', meta.get('route_ok')),
        ('route', meta.get('route_detail')),
        ('hold_effective', meta.get('hold_effective')),
        ('fill_applied_delta', meta.get('fill_applied_delta')),
    ]
    lines.append('| параметр | значение |')
    lines.append('|---|---|')
    for name, value in facts:
        if value not in (None, ''):
            lines.append('| ' + name + ' | ' + str(value) + ' |')
    lines.append('')
    cdc = summary.get('cdc', {})
    windows = cdc.get('windows', {})
    if windows:
        lines.append('## Окна измерения')
        lines.append('')
        lines.append('| окно | начало | конец | длительность, с |')
        lines.append('|---|---:|---:|---:|')
        for name in sorted(windows):
            window = windows[name]
            lines.append('| ' + name + ' | ' + fmt_epoch(window.get('start')) + ' | ' + fmt_epoch(window.get('end')) + ' | ' + fmt(window.get('duration_s')) + ' |')
        lines.append('')
    metrics = cdc.get('metrics', {})
    for window in ('measure', 'fill', 'drain', 'catchup'):
        if window in metrics:
            lines.append('## CDC apply: ' + window)
            lines.append('')
            lines.extend(render_metric_table(metrics[window]))
            lines.append('')
            states = cdc.get('states', {}).get(window)
            if states:
                lines.append('Состояние CDC: ' + ', '.join(states))
                lines.append('')
    timings = cdc.get('timings', {})
    timing_keys = [key for key in ('catchup_s', 'drain_s', 'fill_s', 'backlog_at_release', 'cleared') if key in timings]
    if timing_keys:
        lines.append('## Тайминги')
        lines.append('')
        lines.append('| метрика | значение |')
        lines.append('|---|---:|')
        for key in timing_keys:
            lines.append('| ' + key + ' | ' + fmt(timings[key]) + ' |')
        lines.append('')
    sysbench = summary.get('sysbench', {})
    if sysbench:
        lines.append('## sysbench')
        lines.append('')
        lines.append('| фаза | TPS | QPS | latency avg, ms | latency p95, ms | ошибки |')
        lines.append('|---|---:|---:|---:|---:|---:|')
        for phase in sorted(sysbench):
            final = sysbench[phase].get('final', {})
            lines.append('| ' + phase + ' | ' + fmt(final.get('tps')) + ' | ' + fmt(final.get('qps')) + ' | '
                         + fmt(final.get('latency_avg_ms')) + ' | ' + fmt(final.get('latency_p95_ms')) + ' | '
                         + fmt(final.get('ignored_errors')) + ' |')
        lines.append('')
        for phase in sorted(sysbench):
            intervals = sysbench[phase].get('intervals', {})
            if not intervals:
                continue
            lines.append('Распределение по секундам (' + phase + '): TPS p50=' + fmt(intervals['tps'].get('p50'))
                         + ', p95=' + fmt(intervals['tps'].get('p95')) + ', p99=' + fmt(intervals['tps'].get('p99'))
                         + '; latency p95 p50=' + fmt(intervals['lat_p95_ms'].get('p50'))
                         + ', p95=' + fmt(intervals['lat_p95_ms'].get('p95')) + '.')
            lines.append('')
    queries = summary.get('queries', [])
    if queries:
        lines.append('## Аналитические запросы')
        lines.append('')
        targets: dict[str, list[dict]] = {}
        for item in queries:
            targets.setdefault(str(item['target']), []).append(item)
        for target in sorted(targets):
            lines.append('### ' + target)
            lines.append('')
            lines.append('| запрос | n | median, ms | p95, ms | p99, ms | max, ms | ошибок |')
            lines.append('|---|---:|---:|---:|---:|---:|---:|')
            for item in targets[target]:
                stats = item.get('stats', {})
                lines.append('| ' + str(item['query']) + ' | ' + fmt(stats.get('n')) + ' | ' + fmt(stats.get('median'))
                             + ' | ' + fmt(stats.get('p95')) + ' | ' + fmt(stats.get('p99')) + ' | ' + fmt(stats.get('max'))
                             + ' | ' + fmt(stats.get('errors')) + ' |')
            lines.append('')
    digests = summary.get('digests', [])
    if digests:
        lines.append('## Маршрутизация ProxySQL')
        lines.append('')
        lines.append('| hostgroup | count | sum_time, ms | digest |')
        lines.append('|---|---:|---:|---|')
        for row in digests[:15]:
            digest = str(row.get('digest', ''))
            if len(digest) > 90:
                digest = digest[:87] + '...'
            sum_time = row.get('sum_time_us')
            sum_time_ms = (float(sum_time) / 1000.0) if sum_time is not None else None
            lines.append('| ' + str(row.get('hostgroup')) + ' | ' + fmt(row.get('count_star')) + ' | '
                         + fmt(sum_time_ms) + ' | ' + digest + ' |')
        lines.append('')
    warnings = summary.get('warnings', [])
    if warnings:
        lines.append('## Предупреждения')
        lines.append('')
        for warning in warnings:
            lines.append('- ' + str(warning))
        lines.append('')
    return '\n'.join(lines)


def summarize_run(run_dir: Path) -> dict:
    meta = read_json(run_dir / 'meta.json')
    events = read_events(run_dir / 'events.jsonl')
    samples = read_samples(run_dir / 'samples.csv')
    cdc = collect_cdc(samples, events)
    summary = {
        'meta': meta,
        'cdc': cdc,
        'sysbench': collect_sysbench(run_dir),
        'queries': collect_queries(run_dir),
        'digests': collect_digests(run_dir),
        'warnings': cdc.get('warnings', []),
    }
    write_run_summary(run_dir, summary)
    return summary


def rollup(label_dir: Path, summaries: list[dict]) -> None:
    flat = [flatten(summary) for summary in summaries]
    with open(label_dir / 'summary.csv', 'w', encoding='utf-8', newline='') as handle:
        writer = csv.DictWriter(handle, fieldnames=['label', 'scenario', 'run', 'scope', 'window',
                                                    'metric', 'stat', 'value', 'unit'])
        writer.writeheader()
        for rows in flat:
            writer.writerows(rows)
    keyed: list[dict[str, float]] = []
    for rows in flat:
        values: dict[str, float] = {}
        for row in rows:
            key = str(row['scope']) + '.' + str(row['window']) + '.' + str(row['metric']) + '.' + str(row['stat'])
            values[key] = float(row['value'])
        keyed.append(values)
    lines: list[str] = []
    meta = summaries[0].get('meta', {}) if summaries else {}
    lines.append('# ' + str(meta.get('label', label_dir.name)) + ': сводка по прогонам')
    lines.append('')
    lines.append('Прогонов: ' + str(len(summaries)))
    lines.append('')
    lines.append('| метрика | ' + ' | '.join('run-' + str(index + 1) for index in range(len(summaries)))
                 + ' | медиана | min..max | CV, % |')
    lines.append('|---|' + '---:|' * len(summaries) + '---:|---:|---:|')
    for prefix, stat, title in ROLLUP_KEYS:
        key = prefix + '.' + stat
        run_values = [values[key] for values in keyed if key in values]
        if not run_values:
            continue
        cells = [fmt(values.get(key)) for values in keyed]
        median = statistics.median(run_values)
        spread = fmt(min(run_values)) + '..' + fmt(max(run_values))
        cv = (statistics.stdev(run_values) / statistics.fmean(run_values) * 100.0) if len(run_values) > 1 and statistics.fmean(run_values) else 0.0
        lines.append('| ' + title + ' | ' + ' | '.join(cells) + ' | ' + fmt(median) + ' | ' + spread + ' | ' + fmt(cv) + ' |')
    query_keys = sorted({key for values in keyed for key in values
                         if key.startswith('queries.') and (key.endswith('.median') or key.endswith('.p95'))})
    for key in query_keys:
        run_values = [values[key] for values in keyed if key in values]
        if not run_values:
            continue
        cells = [fmt(values.get(key)) for values in keyed]
        median = statistics.median(run_values)
        spread = fmt(min(run_values)) + '..' + fmt(max(run_values))
        cv = (statistics.stdev(run_values) / statistics.fmean(run_values) * 100.0) if len(run_values) > 1 and statistics.fmean(run_values) else 0.0
        lines.append('| ' + key + ' | ' + ' | '.join(cells) + ' | ' + fmt(median) + ' | ' + spread + ' | ' + fmt(cv) + ' |')
    lines.append('')
    lines.append('Одинаковые условия между прогонами: одинаковые параметры в meta.json;'
                 ' разброс (CV) считается по значениям метрики в отдельных прогонах.')
    lines.append('')
    (label_dir / 'summary.md').write_text('\n'.join(lines), encoding='utf-8')
    (label_dir / 'summary.json').write_text(json.dumps({
        'label': meta.get('label', label_dir.name),
        'runs': [summary.get('meta', {}) for summary in summaries],
        'rollup': keyed,
    }, indent=2, sort_keys=True, ensure_ascii=False) + '\n', encoding='utf-8')


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    target = Path(args.path)
    if not target.exists():
        print('no such directory: ' + str(target), file=sys.stderr)
        return 2
    run_dirs = sorted(path for path in target.glob('run-*')
                      if path.is_dir() and (path / 'meta.json').exists())
    label_mode = bool(run_dirs)
    if not run_dirs and (target / 'meta.json').exists():
        run_dirs = [target]
    if not run_dirs:
        print('no meta.json in ' + str(target) + ' or its run-* subdirectories', file=sys.stderr)
        return 2
    summaries: list[dict] = []
    for run_dir in run_dirs:
        summaries.append(summarize_run(run_dir))
    if label_mode:
        rollup(target, summaries)
    if not args.quiet:
        print(str((target / 'summary.md' if label_mode else run_dirs[0] / 'summary.md').resolve()))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
