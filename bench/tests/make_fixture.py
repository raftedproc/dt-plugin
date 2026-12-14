#!/usr/bin/env python3
'''Build a deterministic run directory that exercises summarize.py.

The fixture is not a real measurement: it is a small, hand-checked timeline
with known rates (1000 applied tx/s, 200 us/tx, lag around one second) so the
statistical code can be tested without the stand.

Two API shapes are produced:
  * default  - the 2.0.1-3 names (Duckdb_cdc_backlog_records,
               Duckdb_cdc_src_transactions, Duckdb_cdc_apply_thread_cpu_us);
  * --legacy - the 2.0.1-2 names (Duckdb_cdc_pending_records,
               Duckdb_cdc_received) and no CPU counter, only the wall-clock
               stage counters, which exercises the fallbacks in summarize.py.

Two shapes exercise the choice by data instead of by header:
  * --empty-preferred - both spellings in the header, only the fallback
                         filled: the empty preferred column must not hide the
                         fallback;
  * --empty-backlog    - the preferred columns exist with no values at all,
                         so the metric has to be skipped with a warning
                         instead of disappearing silently.

--status writes that status into meta.json, so a smoke test can prove that
failed/partial runs never enter the rollup.
'''

from __future__ import annotations

import argparse
import csv
import json
import sys
from pathlib import Path

# (epoch, applied, lag_seconds, backlog)
TIMELINE = [
    (998, 99000, 1.2, 5),
    (999, 99000, 1.2, 5),
    (1000, 100000, 1.0, 3),
    (1001, 101000, 0.8, 2),
    (1002, 102000, 0.9, 1),
    (1058, 158000, 0.4, 0),
    (1059, 159000, 0.3, 0),
    (1060, 160000, 0.2, 0),
    (1061, 161000, 0.1, 0),
    (1062, 162000, 0.1, 0),
    (1065, 165000, 0.0, 0),
]

HEADER_CURRENT = [
    'epoch', 'iso_utc',
    'Duckdb_cdc_applied', 'Duckdb_cdc_src_transactions',
    'Duckdb_cdc_apply_lag_seconds', 'Duckdb_cdc_applied_commit_timestamp',
    'Duckdb_cdc_backlog_records', 'Duckdb_cdc_buffered_records',
    'Duckdb_cdc_apply_us', 'Duckdb_cdc_apply_thread_cpu_us',
    'Duckdb_cdc_state', 'Duckdb_cdc_batches', 'Duckdb_cdc_batch_records',
    'Threads_running',
]

HEADER_LEGACY = [
    'epoch', 'iso_utc',
    'Duckdb_cdc_applied', 'Duckdb_cdc_received',
    'Duckdb_cdc_apply_lag_seconds', 'Duckdb_cdc_applied_commit_timestamp',
    'Duckdb_cdc_pending_records', 'Duckdb_cdc_buffered_records',
    'Duckdb_cdc_apply_us', 'Duckdb_cdc_injection_us',
    'Duckdb_cdc_flush_us', 'Duckdb_cdc_commit_us',
    'Duckdb_cdc_state', 'Duckdb_cdc_batches', 'Duckdb_cdc_batch_records',
    'Threads_running',
]
# A build that exposes both spellings but only fills the fallback: the
# preferred column is present in the header and empty in every row, which is
# what made the metric disappear silently before the data-aware choice.
HEADER_EMPTY_PREFERRED = [
    'epoch', 'iso_utc',
    'Duckdb_cdc_applied', 'Duckdb_cdc_src_transactions', 'Duckdb_cdc_received',
    'Duckdb_cdc_apply_lag_seconds', 'Duckdb_cdc_applied_commit_timestamp',
    'Duckdb_cdc_backlog_records', 'Duckdb_cdc_pending_records',
    'Duckdb_cdc_buffered_records', 'Duckdb_cdc_apply_us',
    'Duckdb_cdc_apply_thread_cpu_us',
    'Duckdb_cdc_state', 'Duckdb_cdc_batches', 'Duckdb_cdc_batch_records',
    'Threads_running',
]
# The opposite case: the column exists, there is no alternative spelling, and
# every value is empty. The metric has to be skipped with a warning instead of
# disappearing from the report without a trace.
HEADER_EMPTY_BACKLOG = [
    'epoch', 'iso_utc',
    'Duckdb_cdc_applied', 'Duckdb_cdc_src_transactions',
    'Duckdb_cdc_apply_lag_seconds', 'Duckdb_cdc_applied_commit_timestamp',
    'Duckdb_cdc_backlog_records', 'Duckdb_cdc_buffered_records',
    'Duckdb_cdc_apply_us', 'Duckdb_cdc_apply_thread_cpu_us',
    'Duckdb_cdc_state', 'Duckdb_cdc_batches', 'Duckdb_cdc_batch_records',
    'Threads_running',
 ]

SYSBENCH_HEAD = '''SQL statistics:
    queries performed:
        read:                            420000
        write:                           168000
        other:                           84000
        total:                           672000
    transactions:                        60000  (999.50 per sec.)
    queries:                             672000 (11194.40 per sec.)
    ignored errors:                      0      (0.00 per sec.)
    reconnects:                          0      (0.00 per sec.)

General statistics:
    total time:                          60.0302s
    total number of events:              60000

Latency (ms):
         min:                                  1.20
         avg:                                 12.34
         max:                                 95.00
         95th percentile:                     15.00
         sum:                             740400.00
'''


def sysbench_text() -> str:
    lines = [SYSBENCH_HEAD]
    for second in range(1, 11):
        lines.append(
            '[ {t}s ] thds: 8 tps: {tps:.2f} qps: {qps:.2f} '
            '(r/w/o: 0.00/0.00/0.00) lat (ms,95%): 14.20 err/s: 0.00 reconn/s: 0.00'.format(
                t=second, tps=900 + second * 10, qps=6000 + second * 70)
        )
    return '\n'.join(lines) + '\n'


# One deliberately failed execution: a missing table used to be reported as a
# fast query because its 999999 ms "latency" entered the median.
QUERIES = [
    ['warmup', 'replica-direct', '01_group_by_bucket', '0', '999.000000', '120.000', '100', 'ok', ''],
    ['measure', 'replica-direct', '01_group_by_bucket', '0', '1000.000000', '100.000', '100', 'ok', ''],
    ['measure', 'replica-direct', '01_group_by_bucket', '1', '1001.000000', '110.000', '100', 'ok', ''],
    ['measure', 'replica-direct', '03_order_by_k', '0', '1000.500000', '5.000', '20', 'ok', ''],
    ['measure', 'replica-direct', '03_order_by_k', '1', '1001.500000', '6.000', '20', 'ok', ''],
    ['measure', 'replica-direct', '04_join_small', '0', '1000.600000', '50.000', '16', 'ok', ''],
    ['measure', 'replica-direct', '04_join_small', '1', '1001.600000', '999999.000', '0', 'error',
     "Table 'cdc_bench.sbtest3' doesn't exist"],
]


def write_meta(target: Path, status: str, reason: str = '') -> None:
    meta = {
        'label': 'fixture-live',
        'scenario': 'live',
        'run': '1',
        'started_at': '2026-01-01T00:00:00Z',
        'finished_at': '2026-01-01T00:02:00Z',
        'status': status,
        'git_commit': 'deadbee',
        'bench_version': '0.2.0 (fixture)',
        'source_version': '13.2.1-MariaDB',
        'replica_version': '13.2.1-MariaDB',
        'client_sysbench': 'sysbench 1.0.20',
        'threads': '8',
        'rate': '1000',
        'duration': '60',
        'tables': '8',
        'table_size_requested': '100000',
        'table_size_measured': '100000',
    }
    if reason:
        meta['partial_reasons'] = reason
    (target / 'meta.json').write_text(json.dumps(meta, indent=2) + '\n', encoding='utf-8')


def write_samples(target: Path, mode: str) -> None:
    if mode == 'legacy':
        header = HEADER_LEGACY
    elif mode == 'empty-preferred':
        header = HEADER_EMPTY_PREFERRED
    elif mode == 'empty-backlog':
        header = HEADER_EMPTY_BACKLOG
    else:
        header = HEADER_CURRENT
    with open(target / 'samples.csv', 'w', encoding='utf-8', newline='') as handle:
        writer = csv.writer(handle)
        writer.writerow(header)
        for epoch, applied, lag, backlog in TIMELINE:
            apply_us = 20000000 + (applied - 99000) * 200
            cpu_us = 10000000 + (applied - 99000) * 100
            batches = 1000 + (applied - 99000) // 100
            if mode == 'legacy':
                injection_us = apply_us * 5 // 10
                flush_us = apply_us * 3 // 10
                commit_us = apply_us - injection_us - flush_us
                writer.writerow([
                    str(epoch), '2026-01-01T00:00:00Z',
                    str(applied), str(applied + 500), str(lag), str(epoch - 1),
                    str(backlog), '0', str(apply_us),
                    str(injection_us), str(flush_us), str(commit_us),
                    'RUNNING', str(batches), str(applied), '1',
                ])
            elif mode == 'empty-preferred':
                writer.writerow([
                    str(epoch), '2026-01-01T00:00:00Z',
                    str(applied), '', str(applied + 500), str(lag), str(epoch - 1),
                    '', str(backlog), '0', str(apply_us), str(cpu_us),
                    'RUNNING', str(batches), str(applied), '1',
                ])
            elif mode == 'empty-backlog':
                writer.writerow([
                    str(epoch), '2026-01-01T00:00:00Z',
                    str(applied), '', str(lag), str(epoch - 1),
                    '', '0', str(apply_us), str(cpu_us),
                    'RUNNING', str(batches), str(applied), '1',
                ])
            else:
                writer.writerow([
                    str(epoch), '2026-01-01T00:00:00Z',
                    str(applied), str(applied), str(lag), str(epoch - 1),
                    str(backlog), '0', str(apply_us), str(cpu_us),
                    'RUNNING', str(batches), str(applied), '1',
                ])


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description='Build a summarize.py fixture.')
    parser.add_argument('out_dir')
    parser.add_argument('--legacy', action='store_true',
                        help='write the 2.0.1-2 status variable names')
    parser.add_argument('--empty-preferred', action='store_true',
                        help='expose both backlog/source names but fill only the fallback')
    parser.add_argument('--empty-backlog', action='store_true',
                        help='expose the backlog/source columns with no values and no fallback')
    parser.add_argument('--status', default='ok', choices=['ok', 'partial', 'failed'])
    parser.add_argument('--reason', default='',
                        help='partial_reasons entry written into meta.json')
    args = parser.parse_args(argv)
    chosen = [name for name, enabled in (('--legacy', args.legacy),
                                         ('--empty-preferred', args.empty_preferred),
                                         ('--empty-backlog', args.empty_backlog)) if enabled]
    if len(chosen) > 1:
        parser.error(' and '.join(chosen) + ' are mutually exclusive')
    if args.legacy:
        mode = 'legacy'
    elif args.empty_preferred:
        mode = 'empty-preferred'
    elif args.empty_backlog:
        mode = 'empty-backlog'
    else:
        mode = 'current'
    target = Path(args.out_dir)
    target.mkdir(parents=True, exist_ok=True)
    write_meta(target, args.status, args.reason)
    events = [
        {'event': 'prepare_done', 'epoch': 997.0},
        {'event': 'measure_start', 'epoch': 1000.0},
        {'event': 'load_end', 'epoch': 1060.0},
        {'event': 'caught_up', 'epoch': 1065.0},
    ]
    (target / 'events.jsonl').write_text(''.join(json.dumps(item) + '\n' for item in events), encoding='utf-8')
    write_samples(target, mode)
    (target / 'sysbench-measure.txt').write_text(sysbench_text(), encoding='utf-8')
    with open(target / 'queries-replica.csv', 'w', encoding='utf-8', newline='') as handle:
        writer = csv.writer(handle)
        writer.writerow(['phase', 'target', 'query', 'pass', 'started_epoch',
                         'latency_ms', 'rows', 'status', 'error'])
        writer.writerows(QUERIES)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
