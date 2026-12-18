#!/usr/bin/env python3
"""Unit tests for bench/analyze_stages.py, bench/paired_ab.py, the window
arithmetic of bench/summarize.py and the commit-age statistics of
mysql-test/duckdb/speed-bench/drain.py.

Standard library only: the cases are plain functions and the runner prints one
machine-readable line per case, so tests/bench_python.sh can turn each line into
a row of the repository smoke table.

Output:
    PASS <case>
    FAIL <case> :: <detail>

Exit status: 0 every case passed, 1 at least one case failed, 2 the bench
modules could not be imported.

`python3 -m unittest tests/bench_stats_test.py` runs the same cases through
load_tests.
"""
import argparse
import ast
import csv
import importlib.util
import json
import statistics
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BENCH = ROOT / 'bench'
A = None  # bench/analyze_stages.py
P = None  # bench/paired_ab.py
S = None
DRAIN = ROOT.parent / 'mysql-test' / 'duckdb' / 'speed-bench' / 'drain.py'
CASES = []


def case(name):
    """Register a test case under an explicit, stable name."""

    def register(function):
        CASES.append((name, function))
        return function

    return register


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def eq(actual, expected, what):
    if actual != expected:
        raise AssertionError('%s: expected %r, got %r' % (what, expected, actual))


def approx(actual, expected, what, tolerance=1e-6):
    if abs(actual - expected) > tolerance:
        raise AssertionError('%s: expected %.6f, got %r' % (what, expected, actual))


def true(value, what):
    if not value:
        raise AssertionError('%s: expected true, got %r' % (what, value))


def false(value, what):
    if value:
        raise AssertionError('%s: expected false, got %r' % (what, value))


def inside(low, high, value, what):
    if not low <= value <= high:
        raise AssertionError('%s: %r is outside %r..%r' % (what, value, low, high))


SAMPLES = ['epoch', 'Duckdb_cdc_applied', 'Duckdb_cdc_apply_us', 'Duckdb_cdc_commit_us']


def sample(applied, apply_us=0, commit_us=0):
    return {
        'Duckdb_cdc_applied': applied,
        'Duckdb_cdc_apply_us': apply_us,
        'Duckdb_cdc_commit_us': commit_us,
    }


def write_samples(path, rows, columns):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open('w', newline='', encoding='utf-8') as handle:
        writer = csv.DictWriter(handle, fieldnames=columns)
        writer.writeheader()
        for row in rows:
            writer.writerow(row)


def make_run(root, label, rows, columns=None, events=True, release=0, cleared=100000):
    """Create <root>/<label>/run-1/{samples.csv,events.jsonl} and return the run dir.

    A row without an epoch gets its 1-based position, one sample a second, so
    with the default events every row is inside the release..cleared window.
    """
    run_dir = Path(root) / label / 'run-1'
    columns = list(columns or SAMPLES)
    if 'epoch' not in columns:
        columns.insert(0, 'epoch')
    rows = [dict(row, epoch=row.get('epoch', index)) for index, row in enumerate(rows, start=1)]
    write_samples(run_dir / 'samples.csv', rows, columns)
    if events:
        payload = ''
        payload += '{"event": "release", "epoch": %s}\n' % release
        payload += '{"event": "cleared", "epoch": %s}\n' % cleared
        (run_dir / 'events.jsonl').write_text(payload, encoding='utf-8')
    return run_dir


# --- bench/analyze_stages.py (samples.csv -> per-stage time per transaction) --


@case('analyze_stages:import')
def test_as_import():
    true(hasattr(A, 'profile') and hasattr(A, 'series') and hasattr(A, 'main'),
         'the module exposes profile, series and main')
    true(len(A.STAGES) >= 10, 'the stage list is populated')
    true('apply_us' in A.STAGES, 'apply_us is a known stage')


@case('analyze_stages:number')
def test_as_number():
    eq(A.number({'x': ' 12.5 '}, 'x'), 12.5, 'a float surrounded by spaces')
    eq(A.number({'x': ''}, 'x'), None, 'an empty value is missing, not zero')
    eq(A.number({}, 'x'), None, 'a missing column is missing, not zero')
    eq(A.number({'x': 'n/a'}, 'x'), None, 'junk is None instead of an exception')


@case('analyze_stages:profile_missing_samples')
def test_as_profile_missing_samples():
    with tempfile.TemporaryDirectory() as tmp:
        eq(A.profile(tmp), None, 'a directory without samples.csv has no profile')


@case('analyze_stages:profile_too_few_rows')
def test_as_profile_too_few_rows():
    with tempfile.TemporaryDirectory() as tmp:
        run_dir = make_run(tmp, 'label', [sample(0), sample(100)])
        eq(A.profile(str(run_dir)), None, 'two sampler rows are not a profile')


@case('analyze_stages:profile_no_progress')
def test_as_profile_no_progress():
    with tempfile.TemporaryDirectory() as tmp:
        run_dir = make_run(tmp, 'label', [sample(500), sample(500), sample(500)])
        eq(A.profile(str(run_dir)), None, 'a flat applied counter is not a measurement')


@case('analyze_stages:profile_per_tx_us')
def test_as_profile_per_tx_us():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 1000, 'Duckdb_cdc_apply_us': 1000000,
             'Duckdb_cdc_commit_us': 0},
            {'Duckdb_cdc_applied': 1100, 'Duckdb_cdc_apply_us': 1020000,
             'Duckdb_cdc_commit_us': 5000},
            {'Duckdb_cdc_applied': 1200, 'Duckdb_cdc_apply_us': 1040000,
             'Duckdb_cdc_commit_us': 10000},
        ]
        profile = A.profile(str(make_run(tmp, 'label', rows)))
        true(profile is not None, 'a valid run has a profile')
        eq(profile['applied'], 200.0, 'applied transactions are the counter delta')
        eq(profile['seconds'], 2.0, 'seconds is the time between the first and the last sample')
        eq(profile['apply_us_per_tx_us'], 200.0, 'apply microseconds per transaction')
        eq(profile['commit_us_per_tx_us'], 50.0, 'commit microseconds per transaction')
        eq(profile['cpu_per_tx_us'], profile['apply_us_per_tx_us'],
           'cpu_per_tx_us still aliases apply_us_per_tx_us')
        eq(profile['apply_wall_per_tx_us'], 200.0,
           'the wall-clock apply time has a name that does not say CPU')
        false('apply_thread_cpu_per_tx_us' in profile,
              'no CPU figure is reported without the CPU counter')


@case('analyze_stages:profile_thread_cpu')
def test_as_profile_thread_cpu():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 0,
             'Duckdb_cdc_apply_thread_cpu_us': 1000},
            {'Duckdb_cdc_applied': 100, 'Duckdb_cdc_apply_us': 20000,
             'Duckdb_cdc_apply_thread_cpu_us': 6000},
            {'Duckdb_cdc_applied': 200, 'Duckdb_cdc_apply_us': 40000,
             'Duckdb_cdc_apply_thread_cpu_us': 11000},
        ]
        columns = ['Duckdb_cdc_applied', 'Duckdb_cdc_apply_us', 'Duckdb_cdc_apply_thread_cpu_us']
        profile = A.profile(str(make_run(tmp, 'label', rows, columns)))
        eq(profile['apply_wall_per_tx_us'], 200.0, 'wall-clock apply time per transaction')
        eq(profile['apply_thread_cpu_per_tx_us'], 50.0, 'apply thread CPU time per transaction')


@case('analyze_stages:profile_window_excludes_fill')
def test_as_profile_window_excludes_fill():
    with tempfile.TemporaryDirectory() as tmp:
        columns = ['Duckdb_cdc_applied', 'Duckdb_cdc_apply_us', 'Duckdb_cdc_spool_read_us']
        rows = [
            {'epoch': 1, 'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 0,
             'Duckdb_cdc_spool_read_us': 0},
            {'epoch': 5, 'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 0,
             'Duckdb_cdc_spool_read_us': 900000},
            {'epoch': 10, 'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 0,
             'Duckdb_cdc_spool_read_us': 1000000},
            {'epoch': 11, 'Duckdb_cdc_applied': 100, 'Duckdb_cdc_apply_us': 1000,
             'Duckdb_cdc_spool_read_us': 1000100},
            {'epoch': 12, 'Duckdb_cdc_applied': 200, 'Duckdb_cdc_apply_us': 2000,
             'Duckdb_cdc_spool_read_us': 1000200},
            {'epoch': 20, 'Duckdb_cdc_applied': 900, 'Duckdb_cdc_apply_us': 99000,
             'Duckdb_cdc_spool_read_us': 5000000},
        ]
        run_dir = make_run(tmp, 'label', rows, columns, release=10, cleared=12)
        profile = A.profile(str(run_dir))
        eq(profile['applied'], 200.0, 'only the transactions applied between release and cleared')
        eq(profile['spool_read_us_per_tx_us'], 1.0, 'the fill is not charged to the reader stage')
        eq(profile['apply_us_per_tx_us'], 10.0, 'samples after cleared are left out')
        eq(profile['seconds'], 2.0, 'the window is release..cleared')


@case('analyze_stages:profile_needs_window')
def test_as_profile_needs_window():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [sample(0), sample(100, apply_us=1000), sample(200, apply_us=2000)]
        run_dir = make_run(tmp, 'label', rows, events=False)
        found, reason = A.examine(str(run_dir))
        eq(found, None, 'a run without release and cleared has no profile')
        true('release..cleared' in reason, 'the reason names the missing window: ' + reason)


@case('analyze_stages:profile_rounding')
def test_as_profile_rounding():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 0},
            {'Duckdb_cdc_applied': 150, 'Duckdb_cdc_apply_us': 500},
            {'Duckdb_cdc_applied': 300, 'Duckdb_cdc_apply_us': 1000},
        ]
        columns = ['Duckdb_cdc_applied', 'Duckdb_cdc_apply_us']
        profile = A.profile(str(make_run(tmp, 'label', rows, columns)))
        eq(profile['apply_us_per_tx_us'], 3.333, 'per-transaction values keep 3 decimals')


@case('analyze_stages:profile_counter_reset')
def test_as_profile_counter_reset():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 500000},
            {'Duckdb_cdc_applied': 100, 'Duckdb_cdc_apply_us': 480000},
            {'Duckdb_cdc_applied': 200, 'Duckdb_cdc_apply_us': 490000},
        ]
        columns = ['Duckdb_cdc_applied', 'Duckdb_cdc_apply_us']
        run_dir = make_run(tmp, 'label', rows, columns)
        found, reason = A.examine(str(run_dir))
        eq(found, None, 'a run with a counter that went backwards is dropped')
        true('counter reset' in reason and 'Duckdb_cdc_apply_us' in reason,
             'the reason names the counter: ' + reason)
        eq(A.profile(str(run_dir)), None, 'profile() agrees with examine()')


@case('analyze_stages:profile_counter_reset_mid_window')
def test_as_profile_counter_reset_mid_window():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 500000},
            {'Duckdb_cdc_applied': 100, 'Duckdb_cdc_apply_us': 10},
            {'Duckdb_cdc_applied': 200, 'Duckdb_cdc_apply_us': 900000},
        ]
        columns = ['Duckdb_cdc_applied', 'Duckdb_cdc_apply_us']
        found, reason = A.examine(str(make_run(tmp, 'label', rows, columns)))
        eq(found, None, 'a reset hidden between the first and the last sample is still a reset')
        true('counter reset' in reason, 'the reason says so: ' + reason)


@case('analyze_stages:profile_skips_bad_stage')
def test_as_profile_skips_bad_stage():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 0, 'Duckdb_cdc_commit_us': 0},
            {'Duckdb_cdc_applied': 100, 'Duckdb_cdc_apply_us': 1000,
             'Duckdb_cdc_commit_us': 3000},
            {'Duckdb_cdc_applied': 200, 'Duckdb_cdc_apply_us': 2000,
             'Duckdb_cdc_commit_us': 'n/a'},
        ]
        profile = A.profile(str(make_run(tmp, 'label', rows)))
        eq(profile['apply_us_per_tx_us'], 10.0, 'the readable stage is still computed')
        false('commit_us_per_tx_us' in profile,
              'a stage whose last snapshot is unreadable is skipped, not zeroed')


@case('analyze_stages:profile_first_and_last_only')
def test_as_profile_first_and_last_only():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 0, 'Duckdb_cdc_commit_us': 0},
            {'Duckdb_cdc_applied': 100, 'Duckdb_cdc_apply_us': 1000,
             'Duckdb_cdc_commit_us': 'n/a'},
            {'Duckdb_cdc_applied': 200, 'Duckdb_cdc_apply_us': 2000,
             'Duckdb_cdc_commit_us': 3000},
        ]
        profile = A.profile(str(make_run(tmp, 'label', rows)))
        eq(profile['commit_us_per_tx_us'], 15.0,
           'only the first and the last sampler rows are read')


@case('analyze_stages:csv_quoted_crlf')
def test_as_csv_quoted_crlf():
    with tempfile.TemporaryDirectory() as tmp:
        run_dir = Path(tmp) / 'label' / 'run-1'
        run_dir.mkdir(parents=True)
        text = (
            '"epoch","Duckdb_cdc_applied","Duckdb_cdc_apply_us","note"\r\n'
            '"1.5","0","0","a"\r\n'
            '"2.5","100","1000","b"\r\n'
            '"3.5","200","2000","c"\r\n'
        )
        (run_dir / 'samples.csv').write_bytes(text.encode('utf-8'))
        (run_dir / 'events.jsonl').write_text(
            '{"event": "release", "epoch": 1}\n{"event": "cleared", "epoch": 4}\n', encoding='utf-8')
        profile = A.profile(str(run_dir))
        eq(profile['apply_us_per_tx_us'], 10.0, 'quoted fields and CRLF line ends are parsed')


@case('analyze_stages:series')
def test_as_series():
    with tempfile.TemporaryDirectory() as tmp:
        base = [sample(0, apply_us=0), sample(100, apply_us=1000),
                sample(200, apply_us=2000)]
        armed = [sample(0, apply_us=0), sample(100, apply_us=2000),
                 sample(200, apply_us=4000)]
        make_run(tmp, 'tg-base-1', base)
        make_run(tmp, 'tg-base-2', base)
        make_run(tmp, 'tg-on-1', armed)
        make_run(tmp, 'other-base-1', base)
        make_run(tmp, 'tg-base-broken', base[:2])
        picks = A.series(tmp, 'tg')
        eq(len(picks['base']), 2, 'both valid baseline runs are picked up')
        eq(len(picks['on']), 1, 'the ON run is picked up')
        true(all('apply_us_per_tx_us' in item for item in picks['base']),
             'the baseline entries are profiles')
        true(all(isinstance(item.get('applied'), float) for item in picks['on']),
             'the ON entry is a profile')
        eq([item['run'] for item in picks['dropped']], [str(Path('tg-base-broken') / 'run-1')],
           'the run that was left out is named')
        true(picks['dropped'][0]['reason'], 'and it carries a reason')


@case('analyze_stages:main_report')
def test_as_main_report():
    with tempfile.TemporaryDirectory() as tmp:
        base = [sample(0, apply_us=0), sample(100, apply_us=20000),
                sample(200, apply_us=40000)]
        armed = [sample(0, apply_us=0), sample(100, apply_us=40000),
                 sample(200, apply_us=80000)]
        make_run(tmp, 'tg-base-1', base)
        make_run(tmp, 'tg-on-1', armed)
        command = [sys.executable, str(BENCH / 'analyze_stages.py'), tmp,
                   'tg', 'nope']
        proc = subprocess.run(command, capture_output=True, text=True, check=False)
        eq(proc.returncode, 0, 'analyze_stages.py exits 0: ' + proc.stderr.strip()[-200:])
        report = json.loads(proc.stdout)
        true('tg' in report, 'the toggle prefix is reported')
        false('nope' in report, 'a prefix without both arms is skipped')
        row = report['tg']
        true('apply_us_per_tx_us' in row, 'per-stage rows are reported')
        eq(row['apply_us_per_tx_us']['base'], 200.0, 'baseline median')
        eq(row['apply_us_per_tx_us']['on'], 400.0, 'ON median')
        eq(row['apply_us_per_tx_us']['ratio'], 2.0, 'ON/base ratio')
        eq(row['apply_us_per_tx_us']['base_runs'], [200.0], 'per-run values are kept')
        true('cpu_per_tx_us' in row, 'the cpu_per_tx_us alias is reported')
        eq(row['apply_wall_per_tx_us'], row['cpu_per_tx_us'],
           'the correctly named field carries the same numbers')
        false('applied' in row, 'raw counts do not leak into the per-transaction rows')
        false('_dropped' in report, 'nothing is reported as dropped when every run is usable')


@case('analyze_stages:main_reports_dropped_runs')
def test_as_main_reports_dropped_runs():
    with tempfile.TemporaryDirectory() as tmp:
        base = [sample(0, apply_us=0), sample(100, apply_us=20000),
                sample(200, apply_us=40000)]
        reset = [sample(0, apply_us=50000), sample(100, apply_us=20000),
                 sample(200, apply_us=40000)]
        make_run(tmp, 'tg-base-1', base)
        make_run(tmp, 'tg-base-2', reset)
        make_run(tmp, 'tg-on-1', base)
        command = [sys.executable, str(BENCH / 'analyze_stages.py'), tmp, 'tg']
        proc = subprocess.run(command, capture_output=True, text=True, check=False)
        eq(proc.returncode, 0, 'analyze_stages.py exits 0: ' + proc.stderr.strip()[-200:])
        report = json.loads(proc.stdout)
        eq(report['tg']['apply_us_per_tx_us']['base_runs'], [200.0],
           'the run with the reset is not in the median')
        eq(len(report['_dropped']), 1, 'the dropped run is in the report')
        true('counter reset' in report['_dropped'][0]['reason'], 'with its reason')
        true('tg-base-2' in proc.stderr and 'counter reset' in proc.stderr,
             'and on stderr: ' + proc.stderr.strip()[-200:])


@case('analyze_stages:cli_usage')
def test_as_cli_usage():
    proc = subprocess.run([sys.executable, str(BENCH / 'analyze_stages.py')],
                          capture_output=True, text=True, check=False)
    true(proc.returncode != 0,
         'analyze_stages.py without arguments fails instead of printing an empty report')


# --- bench/paired_ab.py (bootstrap CI, permutation test, summaries) ---------


@case('paired_ab:import')
def test_pa_import():
    true(hasattr(P, 'summarise') and hasattr(P, 'read_stages') and hasattr(P, 'read_tps'),
         'the module exposes summarise, read_stages and read_tps')
    true((P.REPO / 'bench' / 'paired_ab.py').is_file(),
         'REPO points at the repository root')
    missing = [stage for stage in P.STAGES if stage not in A.STAGES]
    eq(missing, [], 'paired_ab stage names stay a subset of analyze_stages stages')


@case('paired_ab:arms_set_the_toggle_explicitly')
def test_pa_arms_set_the_toggle():
    args = argparse.Namespace(fill_seconds=30, table_size=1000001, artifacts='local/artifacts/bench')
    base = P.arm_command('lbl-base-1', 'duckdb_cdc_exp_key_arena', False, args)
    armed = P.arm_command('lbl-on-1', 'duckdb_cdc_exp_key_arena', True, args)
    eq(base[base.index('--set') + 1], 'duckdb_cdc_exp_key_arena=OFF',
       'the baseline arm turns the toggle OFF instead of relying on the plugin default')
    eq(armed[armed.index('--set') + 1], 'duckdb_cdc_exp_key_arena=ON', 'the ON arm turns it ON')
    eq(base.count('--set'), 1, 'one --set per arm')
    eq([item for item in base if item != 'duckdb_cdc_exp_key_arena=OFF' and item != 'lbl-base-1'],
       [item for item in armed if item != 'duckdb_cdc_exp_key_arena=ON' and item != 'lbl-on-1'],
       'the arms differ only in the label and the toggle value')


@case('paired_ab:usable_checks_the_arm_value')
def test_pa_usable_checks_the_arm_value():
    with tempfile.TemporaryDirectory() as tmp:
        run_dir = Path(tmp) / 'label'
        (run_dir / 'run-1').mkdir(parents=True)
        (run_dir / 'run-1' / 'meta.json').write_text('{"status": "ok", "hold_effective": "1"}',
                                                     encoding='utf-8')
        settings = run_dir / 'run-1' / 'settings-replica.txt'
        settings.write_text('duckdb_cdc_exp_key_arena\tON\n', encoding='utf-8')
        eq(P.usable(run_dir, 0, 'duckdb_cdc_exp_key_arena', True)[0], True, 'ON arm with ON')
        eq(P.usable(run_dir, 0, 'duckdb_cdc_exp_key_arena', False)[0], False,
           'a baseline arm that ran with the toggle ON is not a baseline')
        settings.write_text('duckdb_cdc_exp_key_arena\tOFF\n', encoding='utf-8')
        eq(P.usable(run_dir, 0, 'duckdb_cdc_exp_key_arena', False)[0], True, 'baseline arm with OFF')


@case('paired_ab:read_tps')
def test_pa_read_tps():
    with tempfile.TemporaryDirectory() as tmp:
        run_dir = Path(tmp) / 'run'
        run_dir.mkdir()
        summary = (
            '# t\n\n| metric | value |\n|---|---:|\n'
            '| разбор бэклога, tx/s | 1234.5 |\n'
        )
        (run_dir / 'summary.md').write_text(summary, encoding='utf-8')
        eq(P.read_tps(run_dir), 1234.5, 'the backlog drain TPS is parsed')


@case('paired_ab:read_tps_missing')
def test_pa_read_tps_missing():
    with tempfile.TemporaryDirectory() as tmp:
        run_dir = Path(tmp) / 'run'
        run_dir.mkdir()
        eq(P.read_tps(run_dir), None, 'a run without summary.md has no TPS')
        (run_dir / 'summary.md').write_text('| throughput, tx/s | 99 |\n', encoding='utf-8')
        eq(P.read_tps(run_dir), None, 'a summary without the marker row has no TPS')
        (run_dir / 'summary.md').write_text('| разбор бэклога, tx/s | n/a |\n',
                                           encoding='utf-8')
        eq(P.read_tps(run_dir), None, 'a non-numeric TPS value is None, not a crash')


@case('paired_ab:read_stages')
def test_pa_read_stages():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 0,
             'Duckdb_cdc_commit_us': 0, 'Duckdb_cdc_merge_us': 0},
            {'Duckdb_cdc_applied': 150, 'Duckdb_cdc_apply_us': 750,
             'Duckdb_cdc_commit_us': 150, 'Duckdb_cdc_merge_us': 300},
            {'Duckdb_cdc_applied': 300, 'Duckdb_cdc_apply_us': 1500,
             'Duckdb_cdc_commit_us': 300, 'Duckdb_cdc_merge_us': 600},
        ]
        columns = ['Duckdb_cdc_applied', 'Duckdb_cdc_apply_us',
                   'Duckdb_cdc_commit_us', 'Duckdb_cdc_merge_us']
        stages = P.read_stages(make_run(tmp, 'label', rows, columns))
        eq(stages['apply_us'], 5.0, 'apply microseconds per transaction')
        eq(stages['commit_us'], 1.0, 'commit microseconds per transaction')
        eq(stages['merge_us'], 2.0, 'merge microseconds per transaction')


@case('paired_ab:read_stages_rounding')
def test_pa_read_stages_rounding():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 0, 'Duckdb_cdc_apply_us': 0, 'extra': 0},
            {'Duckdb_cdc_applied': 150, 'Duckdb_cdc_apply_us': 500, 'extra': 5},
            {'Duckdb_cdc_applied': 300, 'Duckdb_cdc_apply_us': 1000, 'extra': 10},
        ]
        columns = ['Duckdb_cdc_applied', 'Duckdb_cdc_apply_us', 'extra']
        stages = P.read_stages(make_run(tmp, 'label', rows, columns))
        eq(round(stages['apply_us'], 4), 3.3333, 'per-transaction values keep 4 decimals')
        false('extra' in stages, 'a column that is not a known stage is ignored')


@case('paired_ab:read_stages_missing')
def test_pa_read_stages_missing():
    with tempfile.TemporaryDirectory() as tmp:
        eq(P.read_stages(Path(tmp)), {}, 'a run without samples.csv has no stages')


@case('paired_ab:read_stages_no_progress')
def test_pa_read_stages_no_progress():
    with tempfile.TemporaryDirectory() as tmp:
        rows = [
            {'Duckdb_cdc_applied': 100, 'Duckdb_cdc_apply_us': 0},
            {'Duckdb_cdc_applied': 100, 'Duckdb_cdc_apply_us': 10},
            {'Duckdb_cdc_applied': 100, 'Duckdb_cdc_apply_us': 20},
        ]
        columns = ['Duckdb_cdc_applied', 'Duckdb_cdc_apply_us']
        eq(P.read_stages(make_run(tmp, 'label', rows, columns)), {},
           'a flat applied counter is not a measurement')


@case('paired_ab:bootstrap_ci_constant')
def test_pa_bootstrap_constant():
    low, high = P.bootstrap_ci([5.0, 5.0, 5.0, 5.0], resamples=200, seed=3)
    eq((low, high), (5.0, 5.0), 'a constant sample has a zero-width interval')


@case('paired_ab:bootstrap_ci_bounds')
def test_pa_bootstrap_bounds():
    values = [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0]
    low, high = P.bootstrap_ci(values, resamples=2000, seed=1)
    true(1.0 <= low <= high <= 10.0, 'the interval stays inside the sample')
    true(low < high, 'a noisy sample has a non-degenerate interval')
    true(low <= 5.5 <= high, 'the interval covers the centre of the sample')
    eq((low, high), (3.0, 8.0), 'seeded resampling is reproducible')


@case('paired_ab:bootstrap_ci_seed')
def test_pa_bootstrap_seed():
    values = [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0]
    first = P.bootstrap_ci(values, resamples=500, seed=11)
    twice = P.bootstrap_ci(values, resamples=500, seed=11)
    other = P.bootstrap_ci(values, resamples=500, seed=12)
    eq(twice, first, 'the same seed reproduces the interval exactly')
    for value in other:
        inside(1.0, 10.0, value, 'an interval from another seed stays inside the sample')


@case('paired_ab:permutation_identical')
def test_pa_permutation_identical():
    base = [10.0, 11.0, 12.0, 13.0, 14.0]
    eq(P.permutation_p(base, list(base), rounds=500, seed=2), 1.0,
       'a zero paired difference gives p = 1')


@case('paired_ab:permutation_shift')
def test_pa_permutation_shift():
    base = [100.0, 101.0, 99.0, 100.0, 101.0, 99.0]
    armed = [130.0, 128.0, 131.0, 129.0, 130.0, 128.0]
    p_value = P.permutation_p(base, armed, rounds=2000, seed=2)
    true(0.0 < p_value <= 1.0, 'p stays in (0, 1]')
    true(p_value < 0.1, 'a consistent shift is unlikely under the null')


@case('paired_ab:permutation_symmetry')
def test_pa_permutation_symmetry():
    base = [100.0, 101.0, 99.0, 100.0, 101.0, 99.0]
    armed = [130.0, 128.0, 131.0, 129.0, 130.0, 128.0]
    eq(P.permutation_p(base, armed, rounds=1000, seed=5),
       P.permutation_p(armed, base, rounds=1000, seed=5),
       'swapping the arms leaves the p-value unchanged')


@case('paired_ab:summarise_errors')
def test_pa_summarise_errors():
    true('error' in P.summarise([1.0, 2.0], [1.0, 2.0]), 'two pairs are not enough')
    true('error' in P.summarise([1.0, 2.0, 3.0], [1.0, 2.0, 3.0, 4.0]),
         'unequal lengths are rejected')
    false('error' in P.summarise([1.0, 2.0, 3.0], [1.0, 2.0, 3.0]),
          'three pairs are enough')


@case('paired_ab:summarise_effect')
def test_pa_summarise_effect():
    base = [100.0, 101.0, 99.0, 100.0, 101.0, 99.0]
    armed = [130.0, 128.0, 131.0, 129.0, 130.0, 128.0]
    result = P.summarise(base, armed)
    eq(result['base'], base, 'the baseline values are echoed')
    approx(result['base_median'], 100.0, 'baseline median')
    approx(result['on_median'], 129.5, 'ON median')
    true(result['ratio_ci95'][0] > 1.0, 'the 95 percent interval excludes 1.0')
    true(result['significant'] is True, 'a consistent shift counts as an effect')
    true(result['p_permutation'] <= 0.1, 'the permutation test agrees')


@case('paired_ab:summarise_no_effect')
def test_pa_summarise_no_effect():
    base = [100.0, 101.0, 99.0, 100.0, 101.0, 99.0]
    armed = [100.0, 99.0, 101.0, 100.0, 99.0, 101.0]
    result = P.summarise(base, armed)
    true(result['ratio_ci95'][0] <= 1.0 <= result['ratio_ci95'][1],
         'the interval covers 1.0')
    true(result['significant'] is False, 'noise is not called a significant effect')


@case('paired_ab:summarise_shape')
def test_pa_summarise_shape():
    base = [10.0, 11.0, 12.0, 13.0]
    armed = [12.0, 13.0, 14.0, 15.0]
    result = P.summarise(base, armed)
    for key in ('base', 'on', 'base_median', 'on_median', 'ratio_median',
                'ratio_ci95', 'p_permutation', 'significant'):
        true(key in result, 'summarise reports ' + key)
    eq(len(result['ratio_ci95']), 2, 'the interval has two bounds')
    true(0.0 < result['p_permutation'] <= 1.0, 'p is in (0, 1]')
    true(result['ratio_median'] > 1.0, 'the ratio follows the direction of the effect')


@case('paired_ab:cli_help')
def test_pa_cli_help():
    proc = subprocess.run([sys.executable, str(BENCH / 'paired_ab.py'), '--help'],
                          capture_output=True, text=True, check=False)
    eq(proc.returncode, 0, 'paired_ab.py --help exits 0')
    for flag in ('--toggles', '--pairs', '--fill-seconds', '--table-size',
                 '--artifacts', '--label', '--seed'):
        true(flag in proc.stdout, 'help documents ' + flag)


@case('paired_ab:cli_bad_option')
def test_pa_cli_bad_option():
    proc = subprocess.run([sys.executable, str(BENCH / 'paired_ab.py'),
                           '--definitely-not-an-option'],
                          capture_output=True, text=True, check=False)
    eq(proc.returncode, 2, 'an unknown option is a usage error')


def counter_rows(points, key='duckdb_cdc_applied'):
    return [{'epoch': str(epoch), key: str(value)} for epoch, value in points]


@case('summarize:counter_rate_uses_the_exact_window')
def test_su_counter_exact_window():
    steady = counter_rows([(t, 1000 * t + 5000) for t in range(-2, 307)])
    stats = S.counter_metrics(steady, 'duckdb_cdc_applied', 0.5, 302.0)
    approx(stats['mean'], 1000.0, 'a steady 1000 tx/s reads as 1000 tx/s')
    approx(stats['window_s'], 301.5, 'the divisor is the window measure_start..load_end')
    approx(stats['delta'], 301500.0, 'the delta is taken at the window edges')
    eq(stats['window_edges'], 2.0, 'both edges are interpolated between samples')
    approx(stats['p50'], 1000.0, 'per-interval rates are unchanged')


@case('summarize:counter_rate_ignores_samples_outside_the_window')
def test_su_counter_outside_samples():
    points = [(t, 1000.0 * min(max(t - 1, 0), 300)) for t in range(-1, 305)]
    stats = S.counter_metrics(counter_rows(points), 'duckdb_cdc_applied', 0.5, 302.0)
    approx(stats['window_s'], 301.5, 'not first-to-last sample around the window (304 s)')
    approx(stats['mean'], 300000 / 301.5, '300 s of load inside a 301.5 s window', 1e-6)
    true(abs(stats['mean'] - 986.8) > 5, 'the old 986.8 tx/s over 304 s is gone')


@case('summarize:counter_rate_without_a_sample_before_the_window')
def test_su_counter_uncovered_edge():
    points = [(t, 1000.0 * t) for t in range(10, 21)]
    stats = S.counter_metrics(counter_rows(points), 'duckdb_cdc_applied', 5.0, 15.5)
    eq(stats['window_edges'], 1.0, 'the start has no sample on its left')
    approx(stats['window_s'], 5.5, 'the rate covers the sampled part only')
    approx(stats['mean'], 1000.0, 'and is not diluted by the uncovered part')


@case('summarize:counter_at_edges')
def test_su_counter_at():
    points = [(10.0, 100.0), (11.0, 200.0)]
    approx(S.counter_at(points, 10.25), 125.0, 'linear between two samples')
    approx(S.counter_at(points, 10.25, 'previous'), 100.0, 'a held counter keeps the last sample')
    approx(S.counter_at(points, 10.25, 'next'), 200.0, 'a finished counter has the next sample')
    approx(S.counter_at(points, 11.0, 'previous'), 200.0, 'a sample at the moment wins')
    eq(S.counter_at(points, 9.0), None, 'no extrapolation before the first sample')
    eq(S.counter_at(points, 12.0), None, 'no extrapolation after the last sample')


def drain_fixture(cleared=108.0):
    points = []
    for step in range(0, 12):
        epoch = 98.3 + step
        points.append((epoch, 5000 + 25000 * min(max(epoch - 100.0, 0.0), 4.0)))
    samples = counter_rows(points)
    for row in samples:
        row['duckdb_cdc_backlog_records'] = '0'
    events = [{'event': 'fill_start', 'epoch': 90.0}, {'event': 'fill_end', 'epoch': 98.0},
              {'event': 'release_sent', 'epoch': 99.8}, {'event': 'release', 'epoch': 100.0}]
    if cleared is not None:
        events.append({'event': 'cleared', 'epoch': cleared})
    return samples, events


@case('summarize:drain_rate_ends_where_the_counter_stops')
def test_su_drain_window():
    samples, events = drain_fixture()
    cdc = S.collect_cdc(samples, events)
    timings = cdc['timings']
    approx(timings['drain_s'], 4.0, 'the drain took 4 s', 1e-6)
    approx(timings['drain_gate_s'], 8.0, 'the polling gate saw release..cleared = 8 s')
    approx(timings['drain_lower_s'], 3.3, 'the last sample still below the final value', 1e-6)
    approx(timings['drain_upper_s'], 4.3, 'the first sample at the final value', 1e-6)
    approx(timings['release_set_s'], 0.2, 'the SET round trip is kept', 1e-6)
    eq(timings['cleared'], 1.0, 'cleared stays a flag')
    applied = cdc['metrics']['drain']['applied_per_s']
    approx(applied['mean'], 25000.0, '100000 records in 4 s is 25000/s, not 12500/s', 1e-3)
    approx(applied['delta'], 100000.0, 'the whole backlog is inside the window')
    approx(cdc['windows']['drain']['duration_s'], 4.0, 'the drain window ends at the completion', 1e-6)


@case('summarize:drain_completion_bounds')
def test_su_drain_completion():
    rows = counter_rows([(99.5, 10.0), (100.5, 60.0), (101.5, 110.0), (102.5, 110.0)])
    found = S.drain_completion(rows, 'duckdb_cdc_applied', 100.0, 103.0)
    approx(found['lower'], 100.5, 'lower bound: the last sample below the final value')
    approx(found['upper'], 101.5, 'upper bound: the first sample at the final value')
    true(found['lower'] < found['end'] <= found['upper'], 'the estimate stays between them')
    one_step = counter_rows([(99.5, 10.0), (100.5, 110.0), (101.5, 110.0)])
    found = S.drain_completion(one_step, 'duckdb_cdc_applied', 100.0, 102.0)
    approx(found['end'], 100.5, 'a drain inside one sample interval is reported at its upper bound')
    approx(found['lower'], 100.0, 'and cannot have ended before the release')
    eq(S.drain_completion(rows, 'duckdb_cdc_applied', 100.0, None), {},
       'no completion without a cleared event')
    overshoot = counter_rows([(99.5, 0.0), (100.5, 50.0), (101.5, 150.0), (102.5, 100.0)])
    found = S.drain_completion(overshoot, 'duckdb_cdc_applied', 100.0, 103.0)
    approx(found['end'], 101.0, 'a sample above the final value is crossed on a straight line')


@case('summarize:drain_not_cleared_keeps_the_sampled_window')
def test_su_drain_not_cleared():
    samples, events = drain_fixture(cleared=None)
    cdc = S.collect_cdc(samples, events)
    false('drain_s' in cdc['timings'], 'no drain time without cleared')
    eq(cdc['timings']['cleared'], 0.0, 'cleared is 0')
    approx(cdc['windows']['drain']['end'], 109.3, 'the window runs to the last sample')
    approx(cdc['metrics']['drain']['applied_per_s']['delta'], 100000.0, 'the delta is still exact')


def drain_functions(*names):
    tree = ast.parse(DRAIN.read_text(encoding='utf-8'))
    picked = [node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name in names]
    eq(sorted(node.name for node in picked), sorted(names), 'drain.py defines the helpers')
    scope = {'st': statistics}
    exec(compile(ast.Module(body=picked, type_ignores=[]), str(DRAIN), 'exec'), scope)
    return [scope[name] for name in names]


def drain_case(name):
    return case(name) if DRAIN.is_file() else (lambda function: function)


@drain_case('drain:age_percentile_is_interpolated')
def test_dr_percentile():
    percentile, = drain_functions('percentile')
    approx(percentile(list(range(1, 51)), 99), 49.51, '50 samples: p99 is not the maximum')
    approx(percentile(list(range(1, 101)), 99), 99.01, '100 samples: p99 is not the maximum')
    approx(percentile([7], 99), 7.0, 'one sample')
    eq(percentile([], 99), None, 'no samples')
    values = [3.0, 1.0, 4.0, 1.0, 5.0, 9.0, 2.0, 6.0]
    for percent in (50, 95, 99):
        approx(percentile(values, percent), S.percentile(sorted(values), percent),
               'same method as summarize.py at p%d' % percent)


@drain_case('drain:age_stats_count_dropped_samples')
def test_dr_age_stats():
    age_stats, = drain_functions('percentile', 'age_stats')[1:]
    stats = age_stats([1, 2, 3, 4, 500, 900], 120)
    eq(stats['age_samples'], 4, 'samples inside the limit')
    eq(stats['age_dropped'], 2, 'samples above the limit are counted, not lost')
    eq(stats['age_dropped_max'], 900, 'and the largest one is kept')
    approx(stats['age_p50'], 2.5, 'median of the kept samples')
    approx(stats['age_p99'], 3.97, 'p99 of the kept samples')
    empty = age_stats([], 120)
    eq((empty['age_p50'], empty['age_p99'], empty['age_dropped']), (None, None, 0), 'no samples')


# --- runner -----------------------------------------------------------------


def emit(status, name, detail=''):
    detail = ' '.join(detail.split())
    if detail:
        print('%s %s :: %s' % (status, name, detail))
    else:
        print('%s %s' % (status, name))


def load_modules():
    global A, P, S
    A = load_module('bench_analyze_stages', BENCH / 'analyze_stages.py')
    P = load_module('bench_paired_ab', BENCH / 'paired_ab.py')
    S = load_module('bench_summarize', BENCH / 'summarize.py')


def load_tests(loader, tests, pattern):
    load_modules()
    suite = unittest.TestSuite()
    for name, function in CASES:
        suite.addTest(unittest.FunctionTestCase(function, description=name))
    return suite


def main():
    try:
        load_modules()
    except Exception as exc:  # the module under test is gone or broken
        emit('FAIL', 'setup:import', '%s: %s' % (type(exc).__name__, exc))
        print('setup failed: %s' % exc, file=sys.stderr)
        return 2
    failed = 0
    for name, function in CASES:
        try:
            function()
        except AssertionError as exc:
            failed += 1
            emit('FAIL', name, str(exc))
        except Exception as exc:  # one broken case must not hide the others
            failed += 1
            emit('FAIL', name, '%s: %s' % (type(exc).__name__, exc))
        else:
            emit('PASS', name)
    print('%d passed, %d failed' % (len(CASES) - failed, failed), file=sys.stderr)
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
