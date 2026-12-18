#!/usr/bin/env python3
'''Aggregate bench artifacts into summary.csv, summary.json and summary.md.

The summarizer is deliberately dependency-free: it reads the CSV/JSON files
the entry scripts leave in a run directory and derives the same numbers a
reader would compute by hand. It can be called on one run directory or on a
label directory that contains run-1, run-2, ... subdirectories; in the latter
case it also writes a rollup with the spread across runs.

Statistical conventions: percentiles use linear interpolation between the two
neighbouring order statistics; stdev is the sample standard deviation; CV is
stdev / mean * 100. Counter rates use the exact window: the counter is
interpolated at the window start and end, and the mean is the counter delta
divided by the window length. The drain window ends where the applied counter
reaches its final value, not where the polling gate logged "cleared".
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

# The plugin API differs between builds: 2.0.1-2 exposes the backlog as
# Duckdb_cdc_pending_records and the source counter as Duckdb_cdc_received,
# while the build reviewed in 2026-12 (2.0.1-3) has Duckdb_cdc_backlog_records
# and Duckdb_cdc_src_transactions. The summarizer accepts either spelling and
# records which one it used instead of silently reporting nothing.
SRC_TX_FALLBACK = 'duckdb_cdc_received'
BACKLOG_FALLBACK = 'duckdb_cdc_pending_records'

# There is no CPU counter in the plugin status array. When the build has the
# wall-clock stage counters, the fallback metric is the stage time per applied
# record (injection + flush + commit), which is labelled as such.
INJECTION_US = 'duckdb_cdc_injection_us'
FLUSH_US = 'duckdb_cdc_flush_us'
COMMIT_US = 'duckdb_cdc_commit_us'
STAGE_US = (INJECTION_US, FLUSH_US, COMMIT_US)

TIMESTAMP_RESOLUTION_S = 1.0
COMMIT_TS_HALF_SECOND = TIMESTAMP_RESOLUTION_S / 2.0

UNITS = {
    'applied_per_s': 'tx/s',
    'source_per_s': 'tx/s',
    'batches_per_s': 'batches/s',
    'batch_size': 'records/batch',
    'apply_us_per_tx': 'us/tx',
    'apply_cpu_us_per_tx': 'us/tx',
    'apply_stage_us_per_tx': 'us/record',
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
    'apply_stage_us_per_tx': 'время стадий apply (injection+flush+commit) на запись',
    'apply_lag_s': 'лаг видимости (счётчик в целых секундах, истинный лаг < значение + 1 с)',
    'backlog_records': 'бэклог CDC',
    'buffered_records': 'внутренний буфер CDC',
    'commit_age_s': 'возраст применённого коммита (метка коммита в целых секундах, разрешение 1 с, поправка +0.5 с)',
}

SCENARIO_TITLES = {
    'live': 'Живой поток (sysbench -> source, CDC применяет)',
    'drain': 'Разбор накопленного бэклога',
    'steady': 'Устойчивый темп: источник ниже лимита чтения',
    'paced': 'Paced replay бэклога (duckdb_cdc_reader_max_tps)',
    'a': 'A: sysbench -> MariaDB напрямую (baseline)',
    'b': 'B: sysbench -> ProxySQL, все правила выключены',
    'c': 'C: sysbench -> ProxySQL, правило отчётов активно (hostgroup 30)',
    'f': 'F: sysbench -> ProxySQL, правила выключены, отчёты идут в InnoDB source (hostgroup 10)',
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
    ('cdc.measure.commit_age_s', 'p50', 'возраст применённого коммита, p50'),
    ('cdc.measure.commit_age_s', 'p99', 'возраст применённого коммита, p99'),
    ('cdc.measure.apply_us_per_tx', 'mean', 'apply, мкс/транзакция'),
    ('cdc.measure.apply_cpu_us_per_tx', 'mean', 'CPU apply, мкс/транзакция'),
    ('cdc.measure.apply_stage_us_per_tx', 'mean', 'стадии apply, мкс/запись'),
    ('cdc.measure.batch_size', 'mean', 'записей в батче'),
    ('cdc.drain.applied_per_s', 'mean', 'разбор бэклога, tx/s'),
    ('cdc.drain.apply_lag_s', 'p95', 'лаг при разборе, p95'),
    ('cdc.timing.catchup_s', 'value', 'догон после нагрузки по samples.csv (оценка, разрешение = период сэмплера), с'),
    ('cdc.timing.catchup_upper_s', 'value', 'догон после нагрузки, верхняя граница, с'),
    ('cdc.timing.gate_wait_s', 'value', 'ожидание гейта опроса (не время догона), с'),
    ('cdc.timing.drain_s', 'value', 'время разбора бэклога, с'),
    ('cdc.timing.drain_upper_s', 'value', 'время разбора бэклога, верхняя граница, с'),
    ('cdc.timing.drain_gate_s', 'value', 'release..cleared по гейту опроса (не время разбора), с'),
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
    # Later occurrences win: an appended events.jsonl (a reused run directory)
    # must not define the window with the previous run's timestamps.
    for event in reversed(events):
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


def counter_points(samples: list[dict[str, str]], key: str) -> list[tuple[float, float]]:
    points: list[tuple[float, float]] = []
    for row in samples:
        epoch = as_float(row.get('epoch'))
        value = as_float(row.get(key))
        if epoch is None or value is None:
            continue
        points.append((epoch, value))
    points.sort()
    return points


def counter_at(points: list[tuple[float, float]], moment: float, edge: str = 'linear') -> float | None:
    before = after = None
    for point in points:
        if point[0] <= moment:
            before = point
        if point[0] >= moment:
            after = point
            break
    if before is not None and before[0] == moment:
        return before[1]
    if edge == 'previous':
        return before[1] if before is not None else None
    if edge == 'next':
        return after[1] if after is not None else None
    if before is None or after is None:
        return None
    return before[1] + (after[1] - before[1]) * (moment - before[0]) / (after[0] - before[0])


def counter_metrics(samples: list[dict[str, str]], key: str, start: float, end: float,
                    start_edge: str = 'linear', end_edge: str = 'linear') -> dict[str, float]:
    points = counter_points(samples, key)
    first_value = counter_at(points, start, start_edge)
    last_value = counter_at(points, end, end_edge)
    series: list[tuple[float, float]] = []
    if first_value is not None:
        series.append((start, first_value))
    series.extend(point for point in points if start < point[0] < end)
    if last_value is not None:
        series.append((end, last_value))
    if len(series) < 2:
        return {}
    seconds = series[-1][0] - series[0][0]
    delta = series[-1][1] - series[0][1]
    if seconds <= 0 or delta < 0:
        return {}
    rates: list[float] = []
    for (left_epoch, left_value), (right_epoch, right_value) in zip(series, series[1:]):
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
    result['window_edges'] = float((first_value is not None) + (last_value is not None))
    return result


def drain_completion(samples: list[dict[str, str]], key: str | None, release: float,
                     gate_end: float | None) -> dict[str, float]:
    if key is None or gate_end is None or gate_end <= release:
        return {}
    points = [point for point in counter_points(samples, key) if point[0] <= gate_end + 1.5]
    before = [point for point in points if point[0] <= release]
    track = [point for point in points if point[0] > release]
    if not track:
        return {}
    target = track[-1][1]
    if before:
        track.insert(0, (release, before[-1][1]))
    index = next(i for i, point in enumerate(track) if point[1] >= target)
    if index == 0:
        return {'end': track[0][0], 'lower': release, 'upper': track[0][0]}
    left_epoch, left_value = track[index - 1]
    right_epoch, right_value = track[index]
    end = right_epoch
    if right_value > target:
        end = left_epoch + (right_epoch - left_epoch) * (target - left_value) / (right_value - left_value)
    elif index >= 2:
        earlier_epoch, earlier_value = track[index - 2]
        if left_epoch > earlier_epoch and left_value > earlier_value:
            rate = (left_value - earlier_value) / (left_epoch - earlier_epoch)
            end = min(max(left_epoch + (target - left_value) / rate, left_epoch), right_epoch)
    return {'end': end, 'lower': left_epoch, 'upper': right_epoch}


def ratio_metrics(samples: list[dict[str, str]], numerators: str | list[str],
                  denominator: str, start: float, end: float) -> dict[str, float]:
    keys = [numerators] if isinstance(numerators, str) else list(numerators)
    pairs: list[tuple[float, float, float]] = []
    for row in samples:
        epoch = as_float(row.get('epoch'))
        values = [as_float(row.get(key)) for key in keys]
        bottom = as_float(row.get(denominator))
        if epoch is None or bottom is None or any(value is None for value in values):
            continue
        if start - 1.5 <= epoch <= end + 1.5:
            pairs.append((epoch, sum(values), bottom))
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
        ages.append(epoch - (stamp + COMMIT_TS_HALF_SECOND))
    result = describe(ages)
    if result:
        result['resolution_s'] = TIMESTAMP_RESOLUTION_S
    return result


def catchup_from_samples(samples: list[dict[str, str]], load_end: float, gate_end: float | None,
                         applied: str | None, backlog: str | None,
                         buffered: str | None) -> dict[str, float]:
    if applied is None or backlog is None or buffered is None:
        return {}
    points: list[tuple[float, float, float, float]] = []
    for row in samples:
        epoch = as_float(row.get('epoch'))
        values = (as_float(row.get(applied)), as_float(row.get(backlog)), as_float(row.get(buffered)))
        if epoch is None or any(value is None for value in values):
            continue
        points.append((epoch, values[0], values[1], values[2]))
    points.sort()
    if gate_end is not None:
        points = [point for point in points if point[0] <= gate_end + 1.5]
    if len(points) < 2:
        return {}
    steps = [points[i][0] - points[i - 1][0] for i in range(1, len(points)) if points[i][0] > points[i - 1][0]]
    if not steps:
        return {}
    resolution = statistics.median(steps)

    def quiet(index: int) -> bool:
        return points[index][2] == 0 and points[index][3] == 0

    settled = len(points)
    for index in range(len(points) - 1, -1, -1):
        if quiet(index) and points[index][1] == points[-1][1]:
            settled = index
        else:
            break
    if settled == len(points):
        return {}
    candidate = None
    for index in range(settled, len(points)):
        if points[index][0] >= load_end:
            candidate = index
            break
    if candidate is None:
        return {}
    upper = points[candidate][0] - load_end
    if candidate == 0:
        lower = 0.0
    else:
        previous = points[candidate - 1]
        if candidate - 1 >= settled:
            return {'catchup_s': 0.0, 'catchup_lower_s': 0.0, 'catchup_upper_s': 0.0,
                    'catchup_resolution_s': resolution}
        lower = max(previous[0] - load_end, 0.0)
    return {'catchup_s': (lower + upper) / 2.0, 'catchup_lower_s': lower,
            'catchup_upper_s': upper, 'catchup_resolution_s': resolution}


def build_windows(events: list[dict], samples: list[dict[str, str]],
                  drain_end: float | None = None) -> dict[str, tuple[float, float]]:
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
        if drain_end is not None:
            end = drain_end
        if end is not None and end > release:
            windows['drain'] = (release, end)
    return windows


def numeric_count(samples: list[dict[str, str]], key: str) -> int:
    '''How many samples actually carry a number in this column.'''
    return sum(1 for row in samples if as_float(row.get(key)) is not None)


def non_numeric_count(samples: list[dict[str, str]], key: str | None) -> int:
    if key is None:
        return 0
    count = 0
    for row in samples:
        raw = row.get(key)
        if raw is None or str(raw).strip() == '':
            continue
        if as_float(raw) is None:
            count += 1
    return count


def choose_metric_column(samples: list[dict[str, str]], columns: set[str],
                         names: tuple[str, ...], metric: str) -> tuple[str | None, list[str]]:
    '''Pick the first candidate column that actually carries data.

    A build can expose a status variable without filling it in (empty or
    UNKNOWN values), and samples.csv always contains every Duckdb_cdc*
    variable of the build that produced it. Choosing by header presence alone
    therefore made a metric disappear silently whenever the preferred name
    existed but was empty - the exact case the fallback exists for. The
    returned warnings name the column that was used and say why.
    '''
    present = [name for name in names if name in columns]
    if not present:
        return None, ['samples.csv has none of ' + ', '.join(names) + '; ' + metric + ' is skipped']
    usable = [name for name in present if numeric_count(samples, name) > 0]
    if not usable:
        return None, ['samples.csv has ' + ', '.join(present) + ' but no numeric values in them; '
                      + metric + ' is skipped']
    chosen = usable[0]
    if chosen == names[0]:
        return chosen, []
    if names[0] in present:
        return chosen, ['samples.csv has ' + names[0] + ' but it is empty; '
                        + metric + ' uses ' + chosen]
    return chosen, ['samples.csv has ' + chosen + ' instead of ' + names[0] + '; '
                    + metric + ' uses ' + chosen]


def collect_cdc(samples: list[dict[str, str]], events: list[dict]) -> dict:
    warnings: list[str] = []
    metrics: dict[str, dict[str, dict[str, float]]] = {}
    states: dict[str, list[str]] = {}
    if not samples:
        return {'windows': {}, 'metrics': {}, 'states': {}, 'timings': {}, 'warnings': warnings}
    columns = set(samples[0].keys())
    # Every choice is made on the data, not on the header: an empty preferred
    # column must not hide its fallback, and an empty single column must be
    # reported instead of vanishing from the report.
    applied, note = choose_metric_column(samples, columns, (APPLIED,), 'applied_per_s')
    warnings.extend(note)
    release = find_event(events, 'release')
    completion = (drain_completion(samples, applied, release, find_event(events, 'cleared'))
                  if release is not None else {})
    windows = build_windows(events, samples, completion.get('end'))
    source, note = choose_metric_column(samples, columns, (SRC_TX, SRC_TX_FALLBACK), 'source_per_s')
    warnings.extend(note)
    lag, note = choose_metric_column(samples, columns, (LAG,), 'apply_lag_s')
    warnings.extend(note)
    backlog, note = choose_metric_column(samples, columns, (BACKLOG, BACKLOG_FALLBACK),
                                         'backlog_records')
    warnings.extend(note)
    buffered, note = choose_metric_column(samples, columns, (BUFFERED,), 'buffered_records')
    warnings.extend(note)
    apply_us, note = choose_metric_column(samples, columns, (APPLY_US,), 'apply_us_per_tx')
    warnings.extend(note)
    cpu_us, _ = choose_metric_column(samples, columns, (CPU_US,), 'apply_cpu_us_per_tx')
    stage_keys = [key for key in STAGE_US if key in columns]
    stage_usable = bool(stage_keys) and all(numeric_count(samples, key) > 0 for key in stage_keys)
    stage_fallback = len(stage_keys) == len(STAGE_US) and stage_usable
    batches, note = choose_metric_column(samples, columns, (BATCHES,), 'batches_per_s')
    warnings.extend(note)
    batch_records, note = choose_metric_column(samples, columns, (BATCH_RECORDS,), 'batch_size')
    warnings.extend(note)
    commit_ts, note = choose_metric_column(samples, columns, (COMMIT_TS,), 'commit_age_s')
    warnings.extend(note)
    if cpu_us is None:
        if stage_fallback:
            warnings.append('samples.csv has no usable ' + CPU_US
                            + ' (the plugin exposes no CPU counter); apply_stage_us_per_tx'
                            + ' is computed from injection+flush+commit instead')
        elif len(stage_keys) == len(STAGE_US):
            warnings.append('samples.csv has no usable ' + CPU_US
                            + ' and the stage counters are empty; the CPU metric is skipped')
        else:
            warnings.append('samples.csv has no usable ' + CPU_US
                            + ' and not all of ' + ', '.join(STAGE_US)
                            + '; the CPU metric is skipped')
    for key, metric in ((lag, 'apply_lag_s'), (backlog, 'backlog_records'),
                        (buffered, 'buffered_records')):
        bad = non_numeric_count(samples, key)
        if bad:
            warnings.append(str(bad) + ' sample(s) have a non-numeric ' + str(key)
                            + ' (UNKNOWN); they are skipped in ' + metric)
    for window_name, (start, end) in windows.items():
        window_metrics: dict[str, dict[str, float]] = {}
        for label, key in (('applied_per_s', applied), ('source_per_s', source),
                           ('batches_per_s', batches)):
            if key is None:
                continue
            start_edge = end_edge = 'linear'
            if window_name == 'drain':
                if label != 'source_per_s':
                    start_edge = 'previous'
                if completion:
                    end_edge = 'next'
            stats = counter_metrics(samples, key, start, end, start_edge, end_edge)
            if stats:
                if stats['window_edges'] < 2:
                    warnings.append(window_name + ': ' + label + ' has no sample on one side of the'
                                    + ' window; the rate covers ' + fmt(stats['window_s']) + ' s of '
                                    + fmt(end - start) + ' s')
                window_metrics[label] = stats
        for label, key in (('apply_lag_s', lag), ('backlog_records', backlog),
                           ('buffered_records', buffered)):
            if key is None:
                continue
            stats = gauge_metrics(samples, key, start, end)
            if stats:
                window_metrics[label] = stats
        if apply_us is not None and applied is not None:
            stats = ratio_metrics(samples, apply_us, applied, start, end)
            if stats:
                window_metrics['apply_us_per_tx'] = stats
        if cpu_us is not None and applied is not None:
            stats = ratio_metrics(samples, cpu_us, applied, start, end)
            if stats:
                window_metrics['apply_cpu_us_per_tx'] = stats
        elif stage_fallback and applied is not None:
            stats = ratio_metrics(samples, stage_keys, applied, start, end)
            if stats:
                window_metrics['apply_stage_us_per_tx'] = stats
        if batch_records is not None:
            # Duckdb_cdc_batch_records is the size of the last batch (a gauge),
            # so its distribution is reported directly; dividing its delta by
            # the delta of Duckdb_cdc_batches produced a random number.
            stats = gauge_metrics(samples, batch_records, start, end)
            if stats:
                window_metrics['batch_size'] = stats
        if lag is not None and 'apply_lag_s' in window_metrics:
            window_metrics['apply_lag_s']['resolution_s'] = TIMESTAMP_RESOLUTION_S
            window_metrics['apply_lag_s']['upper_bound_max_s'] = (
                window_metrics['apply_lag_s']['max'] + TIMESTAMP_RESOLUTION_S)
        if commit_ts is not None:
            stats = commit_age_metrics(samples, start, end)
            if stats:
                window_metrics['commit_age_s'] = stats
                if stats.get('median', 0.0) < -1.0:
                    warnings.append('commit_age_s is negative in window ' + window_name
                                    + ': the applied commit timestamp and the sampler clock disagree')
        # A column that exists but is too sparse inside this window would
        # otherwise drop the metric from the table without a word.
        expected = [('applied_per_s', applied), ('source_per_s', source),
                    ('batches_per_s', batches), ('apply_lag_s', lag),
                    ('backlog_records', backlog), ('buffered_records', buffered),
                    ('batch_size', batch_records), ('commit_age_s', commit_ts),
                    ('apply_us_per_tx', apply_us)]
        if cpu_us is None and stage_fallback:
            expected.append(('apply_stage_us_per_tx', stage_keys[0]))
        for metric, key in expected:
            if key is not None and metric not in window_metrics:
                warnings.append(window_name + ': ' + metric
                                + ' has no computable value in this window; it is left out')
        if window_metrics:
            metrics[window_name] = window_metrics
        window_states = sorted({str(row.get(STATE)).strip() for row in samples
                                if start <= (as_float(row.get('epoch')) or start) <= end
                                and row.get(STATE)})
        if window_states:
            states[window_name] = window_states
    timings: dict[str, float] = {}
    for name in ('measure_start', 'load_end', 'caught_up', 'fill_start', 'fill_end',
                 'release_sent', 'release', 'cleared'):
        value = find_event(events, name)
        if value is not None:
            timings[name] = value
    if 'load_end' in timings and 'caught_up' in timings:
        timings['gate_wait_s'] = timings['caught_up'] - timings['load_end']
    if 'load_end' in timings:
        measured = catchup_from_samples(samples, timings['load_end'], timings.get('caught_up'),
                                        applied, backlog, buffered)
        if measured:
            timings.update(measured)
        elif 'caught_up' in timings:
            warnings.append('catchup_s cannot be computed from samples.csv (no settled sample with'
                            + ' backlog=0, buffered=0 and a constant applied counter); only the'
                            + ' polling gate gate_wait_s is available')
    if 'release_sent' in timings:
        sent = timings.pop('release_sent')
        if 'release' in timings and timings['release'] >= sent:
            timings['release_set_s'] = timings['release'] - sent
    if 'release' in timings and 'cleared' in timings:
        timings['drain_gate_s'] = timings['cleared'] - timings['release']
        timings['drain_s'] = timings['drain_gate_s']
        if completion:
            timings['drain_s'] = completion['end'] - timings['release']
            timings['drain_lower_s'] = max(completion['lower'] - timings['release'], 0.0)
            timings['drain_upper_s'] = completion['upper'] - timings['release']
        else:
            warnings.append('drain_s is the polling gate release..cleared: samples.csv has no applied'
                            + ' counter after the release to place the end of the drain')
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
            backlog_at_release = as_float(row.get(backlog)) if backlog else None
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
                entry = groups.setdefault(key, {'latencies': [], 'errors': 0,
                                                'attempts': 0, 'rows': 0})
                entry['attempts'] = int(entry['attempts']) + 1
                if (row.get('status') or 'ok').strip() != 'ok':
                    # A failed execution has no latency to speak of: putting it
                    # into the median made a missing table look like a fast
                    # query. Errors are counted separately.
                    entry['errors'] = int(entry['errors']) + 1
                    continue
                latency = as_float(row.get('latency_ms'))
                if latency is not None:
                    entry['latencies'].append(latency)  # type: ignore[union-attr]
                rows = as_float(row.get('rows'))
                if rows is not None:
                    entry['rows'] = int(entry['rows']) + int(rows)
    result: list[dict] = []
    for (target, query), entry in sorted(groups.items()):
        stats = describe(entry['latencies'])  # type: ignore[arg-type]
        attempts = int(entry['attempts'])
        errors = int(entry['errors'])
        stats['attempts'] = float(attempts)
        stats['errors'] = float(entry['errors'])
        stats['error_rate'] = (errors / attempts) if attempts else 0.0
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
                if stat in ('delta', 'window_s', 'interval_mean', 'window_edges'):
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

    if scenario == 'steady':
        steady_fields = [('steady_rate', 'заказанный темп, tx/s'),
                         ('reader_limit', 'лимит чтения, tx/s'),
                         ('backlog_first', 'бэклог на старте'),
                         ('backlog_last', 'бэклог в конце'),
                         ('backlog_peak', 'пик бэклога'),
                         ('backlog_growth_tps', 'рост бэклога, tx/s'),
                         ('buffered_end', 'в спуле в конце'),
                         ('steady_flat', 'темп держится (1 — да)')]
        rows = [(title, str(meta.get(key))) for key, title in steady_fields if meta.get(key) is not None]
        if rows:
            lines.append('')
            lines.append('| устойчивый темп | значение |')
            lines.append('|---|---|')
            for title, value in rows:
                lines.append('| ' + title + ' | ' + value + ' |')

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
        ('харнесс', meta.get('bench_version')),
        ('sha256 харнесса', meta.get('bench_files_sha256')),
        ('sha256 запросов', meta.get('queries_sha256')),
        ('git', meta.get('git_commit')),
        ('source', meta.get('source_version')),
        ('replica', meta.get('replica_version')),
        ('образ source', meta.get('source_image')),
        ('образ replica', meta.get('replica_image')),
        ('ha_duckdb.so', meta.get('duckdb_so_sha256')),
        ('duckdb_cdc.so', meta.get('cdc_so_sha256')),
        ('sysbench', meta.get('client_sysbench')),
        ('proxysql', meta.get('proxysql_version')),
        ('потоки', meta.get('threads')),
        ('rate', meta.get('rate')),
        ('pace', meta.get('pace')),
        ('fill_seconds', meta.get('fill_seconds')),
        ('fill_rate', meta.get('fill_rate')),
        ('длительность', meta.get('duration')),
        ('таблиц', meta.get('tables')),
        ('table_size запрошен', meta.get('table_size_requested')),
        ('table_size измерен', meta.get('table_size_measured')),
        ('строк всего (оценка)', meta.get('table_rows_estimate')),
        ('размер фикстуры сверен с --table-size', meta.get('fixture_consistent')),
        ('переменная бэклога', meta.get('cdc_backlog_var')),
        ('переменная источника', meta.get('cdc_source_var')),
        ('сдвиг часов контроллер/client, с', meta.get('clock_offset_s')),
        ('CDC был включён до прогона', meta.get('cdc_enabled_before')),
        ('CDC включён харнессом', meta.get('cdc_enabled_by_harness')),
        ('route_ok', meta.get('route_ok')),
        ('route', meta.get('route_detail')),
        ('остаток правила 90 до прогона', meta.get('proxy_rule90_leftover')),
        ('правило 90 удалено после D', meta.get('proxy_rule90_removed')),
        ('правила ProxySQL восстановлены', meta.get('proxy_rules_restored')),
        ('hold_effective', meta.get('hold_effective')),
        ('fill_applied_delta', meta.get('fill_applied_delta')),
    ]
    lines.append('| параметр | значение |')
    lines.append('|---|---|')
    for name, value in facts:
        if value not in (None, ''):
            lines.append('| ' + name + ' | ' + str(value) + ' |')
    lines.append('')
    status = str(meta.get('status') or '')
    if status and status != 'ok':
        lines.append('> **Внимание:** статус прогона — ' + status
                     + '. Артефакты сохранены, но числа ниже могут быть неполными;'
                     + ' такие прогоны не входят в медианы сводки.')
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
    timing_keys = [key for key in ('catchup_s', 'catchup_lower_s', 'catchup_upper_s', 'catchup_resolution_s', 'gate_wait_s', 'drain_s', 'drain_lower_s', 'drain_upper_s', 'drain_gate_s', 'release_set_s', 'fill_s', 'backlog_at_release', 'cleared') if key in timings]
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
        failed = [(str(item['target']), str(item['query']), int(item['stats'].get('errors', 0)))
                  for item in queries if int(item.get('stats', {}).get('errors', 0)) > 0]
        if failed:
            lines.append('**Внимание:** у части запросов были ошибки исполнения; их латентность'
                         ' в статистику не включена (считаются только успешные исполнения):')
            lines.append('')
            for target, query, errors in failed:
                lines.append('- ' + target + ' / ' + query + ': ошибок ' + str(errors))
            lines.append('')
        targets: dict[str, list[dict]] = {}
        for item in queries:
            targets.setdefault(str(item['target']), []).append(item)
        for target in sorted(targets):
            lines.append('### ' + target)
            lines.append('')
            lines.append('| запрос | попыток | n (успешных) | median, ms | p95, ms | p99, ms | max, ms | ошибок |')
            lines.append('|---|---:|---:|---:|---:|---:|---:|---:|')
            for item in targets[target]:
                stats = item.get('stats', {})
                lines.append('| ' + str(item['query']) + ' | ' + fmt(stats.get('attempts'))
                             + ' | ' + fmt(stats.get('n')) + ' | ' + fmt(stats.get('median'))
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


def rollup(label_dir: Path, summaries: list[dict],
           excluded: list[tuple[str, str, str]] | None = None) -> None:
    excluded = excluded or []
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
    run_labels = ['run-' + str(summary.get('meta', {}).get('run') or index + 1)
                  for index, summary in enumerate(summaries)]
    lines.append('# ' + str(meta.get('label', label_dir.name)) + ': сводка по прогонам')
    lines.append('')
    lines.append('Прогонов всего: ' + str(len(summaries) + len(excluded))
                 + '; включено в сводку: ' + str(len(summaries))
                 + '; исключено: ' + str(len(excluded)))
    if excluded:
        lines.append('')
        # A partial run keeps usable artifacts (exit 3), so it must not simply
        # disappear from the label summary: name it, and say why it is out.
        lines.append('> Внимание: в медианы входят только прогоны со `status: ok`.'
                     ' Частичные (код 3, артефакты пригодны) и упавшие прогоны ниже;'
                     ' отдельные цифры каждого прогона остаются в его `run-*/summary.md`.')
        lines.append('')
        lines.append('Исключённые прогоны (упавшие и частичные не входят в медианы):')
        for name, status, reason in excluded:
            line = '- ' + name + ': status=' + status
            if reason:
                line += ' — ' + reason
            lines.append(line)
    if str(meta.get('scenario') or '') == 'steady':
        steady_fields = [('steady_rate', 'заказанный темп, tx/s'),
                         ('reader_limit', 'лимит чтения, tx/s'),
                         ('backlog_first', 'бэклог на старте'),
                         ('backlog_last', 'бэклог в конце'),
                         ('backlog_peak', 'пик бэклога'),
                         ('backlog_growth_tps', 'рост бэклога, tx/s'),
                         ('buffered_end', 'в спуле в конце'),
                         ('steady_flat', 'темп держится (1 — да)')]
        rows = [(title, str(meta.get(key))) for key, title in steady_fields if meta.get(key) is not None]
        if rows:
            lines.append('')
            lines.append('| устойчивый темп | значение |')
            lines.append('|---|---|')
            for title, value in rows:
                lines.append('| ' + title + ' | ' + value + ' |')
            lines.append('')
    lines.append('')
    if not summaries:
        lines.append('Успешных прогонов нет: медианы не строятся, артефакты отдельных'
                     ' прогонов сохранены в run-*/.')
        lines.append('')
    lines.append('| метрика | ' + ' | '.join(run_labels) + ' | медиана | min..max | CV, % |')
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
        'excluded': [{'run': name, 'status': status, 'reason': reason}
                     for name, status, reason in excluded],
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
    statuses: list[str] = []
    for run_dir in run_dirs:
        summary = summarize_run(run_dir)
        summaries.append(summary)
        statuses.append(str(summary.get('meta', {}).get('status') or 'unknown'))
    if label_mode:
        included = [summary for summary, status in zip(summaries, statuses) if status == 'ok']
        # The rollup has to explain every run it leaves out: a partial run is
        # excluded from the medians on purpose (its artifacts are usable, its
        # promises are not), and its own summary still has the numbers.
        excluded = [(run_dir.name, status,
                     str(summary.get('meta', {}).get('partial_reasons') or '').strip())
                    for run_dir, status, summary in zip(run_dirs, statuses, summaries)
                    if status != 'ok']
        rollup(target, included, excluded)
    if not args.quiet:
        print(str((target / 'summary.md' if label_mode else run_dirs[0] / 'summary.md').resolve()))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
