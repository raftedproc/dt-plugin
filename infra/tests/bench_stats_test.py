#!/usr/bin/env python3
"""Unit tests for bench/analyze_stages.py and bench/paired_ab.py.

Standard library only: the cases are plain functions and the runner prints one
machine-readable line per case, so tests/bench_python.sh can turn each line into
a row of the repository smoke table.

Output:
    PASS <case>
    FAIL <case> :: <detail>

Exit status: 0 every case passed, 1 at least one case failed, 2 the two bench
modules could not be imported.
"""
import csv
import importlib.util
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BENCH = ROOT / 'bench'
A = None  # bench/analyze_stages.py
P = None  # bench/paired_ab.py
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


def make_run(root, label, rows, columns=None, events=True):
    """Create <root>/<label>/run-1/{samples.csv,events.jsonl} and return the run dir."""
    run_dir = Path(root) / label / 'run-1'
    write_samples(run_dir / 'samples.csv', rows, columns or SAMPLES)
    if events:
        # every sample row gets an epoch inside the release..cleared window
        payload = ''
        payload += '{"event": "release", "epoch": 0}\n'
        payload += '{"event": "cleared", "epoch": 100000}\n'
        (run_dir / 'events.jsonl').write_text(payload, encoding='utf-8')
    return run_dir


# --- bench/analyze_stages.py (samples.csv -> per-stage CPU per transaction) --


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
        eq(profile['seconds'], 3, 'seconds is the sampler row count')
        eq(profile['apply_us_per_tx_us'], 200.0, 'apply microseconds per transaction')
        eq(profile['commit_us_per_tx_us'], 50.0, 'commit microseconds per transaction')
        eq(profile['cpu_per_tx_us'], profile['apply_us_per_tx_us'],
           'cpu_per_tx_us still aliases apply_us_per_tx_us')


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
        profile = A.profile(str(make_run(tmp, 'label', rows, columns)))
        eq(profile['apply_us_per_tx_us'], 2450.0,
           'a reset counter falls back to its last value instead of a negative delta')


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
            '"Duckdb_cdc_applied","Duckdb_cdc_apply_us","note"\r\n'
            '"0","0","a"\r\n'
            '"100","1000","b"\r\n'
            '"200","2000","c"\r\n'
        )
        (run_dir / 'samples.csv').write_bytes(text.encode('utf-8'))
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
        false('applied' in row, 'raw counts do not leak into the per-transaction rows')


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


# --- runner -----------------------------------------------------------------


def emit(status, name, detail=''):
    detail = ' '.join(detail.split())
    if detail:
        print('%s %s :: %s' % (status, name, detail))
    else:
        print('%s %s' % (status, name))


def main():
    global A, P
    try:
        A = load_module('bench_analyze_stages', BENCH / 'analyze_stages.py')
        P = load_module('bench_paired_ab', BENCH / 'paired_ab.py')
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
