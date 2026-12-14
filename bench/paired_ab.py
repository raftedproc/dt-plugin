#!/usr/bin/env python3
"""Paired A/B measurement with randomised order and a bootstrap confidence interval.

Wall-clock TPS on the homelab swings by 20-30 % between identical runs, so a
single number or a median of a few runs proves nothing. This driver runs pairs
(baseline, toggle ON) in a random order inside one window, reports the effect
with a bootstrap confidence interval and a paired permutation test, and does the
same for per-stage CPU microseconds, which are far more stable.

The decision rule is in the output: an effect counts only when the 95 % interval
of the ON/base ratio excludes 1.0.
"""
import argparse
import csv
import json
import random
import statistics
import subprocess
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent

STAGES = [
    'apply_us', 'delete_us', 'merge_us', 'selection_us', 'sort_keys_us',
    'keys_create_us', 'keys_clear_us', 'keys_release_us', 'commit_us',
    'injection_us', 'spool_read_us',
]


def run_once(label, toggle, args):
    cmd = ['bash', str(HERE / 'run_cdc_apply.sh'), '--scenario', 'drain',
           '--runs', '1', '--fill-seconds', str(args.fill_seconds),
           '--table-size', str(args.table_size), '--artifacts', args.artifacts,
           '--label', label]
    if toggle:
        cmd += ['--set', toggle + '=ON']
    rc = subprocess.run(cmd, cwd=REPO, check=False, stdout=subprocess.DEVNULL,
                        stderr=subprocess.STDOUT).returncode
    return REPO / args.artifacts / label, rc


def run_status(run_dir):
    """Read meta.json of run-1; None when the run is missing or not ok."""
    meta = run_dir / 'run-1' / 'meta.json'
    if not meta.exists():
        return {'status': 'missing'}
    try:
        data = json.loads(meta.read_text(encoding='utf-8'))
    except ValueError:
        return {'status': 'unparsable'}
    return data


def usable(run_dir, rc):
    """A pair arm counts only when the harness exited 0 and the run is ok."""
    if rc != 0:
        return False
    meta = run_status(run_dir)
    if meta.get('status') != 'ok':
        return False
    if str(meta.get('hold_effective', '1')) == '0':
        return False
    return True


def read_tps(run_dir):
    summary = run_dir / 'summary.md'
    if not summary.exists():
        return None
    for line in summary.read_text(encoding='utf-8').splitlines():
        if 'разбор бэклога, tx/s' in line:
            cells = [c.strip() for c in line.split('|') if c.strip()]
            try:
                return float(cells[1])
            except (IndexError, ValueError):
                return None
    return None


def read_stages(run_dir):
    samples = run_dir / 'run-1' / 'samples.csv'
    if not samples.exists():
        samples = run_dir / 'samples.csv'
    if not samples.exists():
        return {}
    with samples.open(newline='', encoding='utf-8') as handle:
        rows = list(csv.DictReader(handle))
    if len(rows) < 3:
        return {}

    def val(row, key):
        try:
            return float(row.get(key) or 0)
        except ValueError:
            return 0.0

    applied = val(rows[-1], 'Duckdb_cdc_applied') - val(rows[0], 'Duckdb_cdc_applied')
    if applied <= 0:
        return {}
    out = {}
    for stage in STAGES:
        col = 'Duckdb_cdc_' + stage
        if col not in rows[0] or col not in rows[-1]:
            continue
        delta = val(rows[-1], col) - val(rows[0], col)
        if delta < 0:
            delta = val(rows[-1], col)
        out[stage] = round(delta / applied, 4)
    return out


def bootstrap_ci(values, resamples=10000, seed=1):
    gen = random.Random(seed)
    n = len(values)
    medians = []
    for _ in range(resamples):
        sample = [values[gen.randrange(n)] for _ in range(n)]
        medians.append(statistics.median(sample))
    medians.sort()
    return medians[int(0.025 * resamples)], medians[int(0.975 * resamples) - 1]


def permutation_p(base, on, rounds=10000, seed=2):
    diffs = [o - b for b, o in zip(base, on)]
    observed = abs(statistics.mean(diffs))
    gen = random.Random(seed)
    hits = 0
    for _ in range(rounds):
        flipped = [d if gen.random() < 0.5 else -d for d in diffs]
        if abs(statistics.mean(flipped)) >= observed:
            hits += 1
    return (hits + 1) / (rounds + 1)


def summarise(base, on):
    if len(base) < 3 or len(base) != len(on):
        return {'error': 'not enough pairs'}
    ratios = [o / b for b, o in zip(base, on) if b]
    if not ratios:
        return {'error': 'all baseline values are zero'}
    lo, hi = bootstrap_ci(ratios)
    return {
        'base': [round(x, 3) for x in base],
        'on': [round(x, 3) for x in on],
        'base_median': round(statistics.median(base), 3),
        'on_median': round(statistics.median(on), 3),
        'ratio_median': round(statistics.median(ratios), 3),
        'ratio_ci95': [round(lo, 3), round(hi, 3)],
        'p_permutation': round(permutation_p(base, on), 4),
        'significant': bool(lo > 1.0 or hi < 1.0),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--toggles', required=True)
    ap.add_argument('--pairs', type=int, default=6)
    ap.add_argument('--fill-seconds', type=int, default=30)
    ap.add_argument('--table-size', type=int, default=1000001)
    ap.add_argument('--artifacts', default='local/artifacts/bench')
    ap.add_argument('--label', default='paired-' + time.strftime('%Y%m%d-%H%M%S'))
    ap.add_argument('--seed', type=int, default=7)
    a = ap.parse_args()

    gen = random.Random(a.seed)
    out_dir = REPO / a.artifacts / a.label
    out_dir.mkdir(parents=True, exist_ok=True)
    report = {'label': a.label, 'pairs': a.pairs, 'seed': a.seed, 'toggles': {},
              'skipped': []}
    skipped = report['skipped']

    for raw in a.toggles.split(','):
        toggle = raw.strip()
        if not toggle:
            continue
        base_tps, on_tps = [], []
        base_stage, on_stage = {}, {}
        for pair in range(1, a.pairs + 1):
            order = ['base', 'on']
            gen.shuffle(order)
            arms = {}
            for arm in order:
                label = '%s-%s-%s-%d' % (a.label, toggle, arm, pair)
                run_dir, rc = run_once(label, None if arm == 'base' else toggle, a)
                # A failed or partial run must never enter the sample: the old
                # version stored 0.0 for it, which produced a ratio of 0.0 and a
                # confident 'effect' out of nothing.
                if not usable(run_dir, rc):
                    skipped.append({'toggle': toggle, 'pair': pair, 'arm': arm,
                                    'reason': 'run failed or not ok'})
                    arms = {}
                    break
                arms[arm] = (read_tps(run_dir), read_stages(run_dir))
            if not arms:
                print('[%s] %s pair %d skipped' % (time.strftime('%H:%M:%S'), toggle, pair),
                      flush=True)
                continue
            btps, bstages = arms['base']
            otps, ostages = arms['on']
            if btps is None or otps is None:
                skipped.append({'toggle': toggle, 'pair': pair, 'arm': 'both',
                                'reason': 'no tps in summary'})
                continue
            base_tps.append(btps)
            on_tps.append(otps)
            for k, v in bstages.items():
                base_stage.setdefault(k, []).append(v)
            for k, v in ostages.items():
                on_stage.setdefault(k, []).append(v)
            print('[%s] %s pair %d done' % (time.strftime('%H:%M:%S'), toggle, pair), flush=True)
        entry = {'tps': summarise(base_tps, on_tps), 'stages': {}}
        for stage in base_stage:
            if stage in on_stage and len(base_stage[stage]) == len(on_stage[stage]):
                entry['stages'][stage] = summarise(base_stage[stage], on_stage[stage])
        report['toggles'][toggle] = entry
        out_dir.joinpath('paired.json').write_text(json.dumps(report, indent=1, ensure_ascii=False))
        print('%s: tps ratio %s ci %s' % (toggle, entry['tps'].get('ratio_median'),
                                         entry['tps'].get('ratio_ci95')), flush=True)

    md = ['# Paired A/B: %s' % a.label, '',
          'Randomised order inside one window, %d pairs per toggle, seed %d.' % (a.pairs, a.seed),
          'An effect counts only when the 95 % interval of the ON/base ratio excludes 1.0.', '',
          '| toggle | metric | base | on | ratio | 95 % CI | p | verdict |',
          '|---|---|---:|---:|---:|---|---:|---|']
    for toggle, entry in report['toggles'].items():
        blocks = [('tps', entry['tps'])] + sorted(entry['stages'].items())
        for metric, block in blocks:
            if 'error' in block:
                continue
            verdict = 'effect' if block['significant'] else 'no effect'
            md.append('| %s | %s | %.3f | %.3f | %.3f | %.3f..%.3f | %.4f | %s |' % (
                toggle, metric, block['base_median'], block['on_median'],
                block['ratio_median'], block['ratio_ci95'][0], block['ratio_ci95'][1],
                block['p_permutation'], verdict))
    out_dir.joinpath('paired.md').write_text('\n'.join(md) + '\n', encoding='utf-8')
    print('report: ' + str(out_dir / 'paired.md'))


if __name__ == '__main__':
    main()
