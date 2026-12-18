#!/usr/bin/env python3
"""Paired A/B measurement with randomised order, a confidence interval and Holm.

Wall-clock TPS on the homelab swings by 20-30 % between identical runs, so a single
number or a median of a few runs proves nothing. This driver runs pairs
(baseline, toggle ON) in a random order inside one window, reports the effect with
a bootstrap confidence interval and a paired permutation test, and does the same
for per-stage CPU microseconds, which are far more stable.

Details that matter for honesty:
  * the stage window is release..cleared, not the whole samples.csv: during the
    fill the reader keeps draining the binlog into the spool, so a whole-file
    window inflates spool_read_us by more than an order of magnitude;
  * a run counts only when the harness exited 0, meta says ok, the hold worked and
    settings-replica.txt shows the arm's own value for the toggle;
  * failed arms drop the whole pair (both arms), so the sample stays balanced;
  * an effect is reported only when the 95 % interval excludes 1.0 AND the
    Holm-adjusted p survives the number of comparisons in the campaign.
"""
import argparse
import csv
import json
import random
import statistics
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent

STAGES = [
    'apply_us', 'delete_us', 'merge_us', 'selection_us',
    'keys_create_us', 'keys_release_us', 'commit_us',
    'injection_us', 'spool_read_us', 'decode_us', 'flush_us',
]


def arm_command(label, toggle, want_on, args):
    return ['bash', str(HERE / 'run_cdc_apply.sh'), '--scenario', 'drain',
            '--runs', '1', '--fill-seconds', str(args.fill_seconds),
            '--table-size', str(args.table_size), '--artifacts', args.artifacts,
            '--label', label, '--set', toggle + ('=ON' if want_on else '=OFF')]


def run_once(label, toggle, want_on, args):
    rc = subprocess.run(arm_command(label, toggle, want_on, args), cwd=REPO, check=False,
                        stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT).returncode
    return REPO / args.artifacts / label, rc


def run_meta(run_dir):
    meta = run_dir / 'run-1' / 'meta.json'
    if not meta.exists():
        return {}
    try:
        return json.loads(meta.read_text(encoding='utf-8'))
    except ValueError:
        return {}


def arm_was_set(run_dir, toggle, want_on):
    """settings-replica.txt is the ground truth that the arm carried its value."""
    path = run_dir / 'run-1' / 'settings-replica.txt'
    if not path.exists():
        return False
    for line in path.read_text(encoding='utf-8', errors='replace').splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0] == toggle:
            value = parts[-1].strip().upper()
            return value in ('ON', '1', 'TRUE') if want_on else value in ('OFF', '0', 'FALSE')
    return False


def usable(run_dir, rc, toggle, want_on):
    if rc != 0:
        return False, 'harness exit ' + str(rc)
    meta = run_meta(run_dir)
    status = meta.get('status')
    if status != 'ok':
        return False, 'meta status ' + str(status)
    if str(meta.get('hold_effective', '1')) == '0':
        return False, 'the hold did not freeze the apply path'
    if not arm_was_set(run_dir, toggle, want_on):
        return False, 'the toggle was not set as the arm expects'
    return True, ''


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


def run_file(run_dir, name):
    """Accept either the label directory or the run-1 directory."""
    for candidate in (run_dir / 'run-1' / name, run_dir / name):
        if candidate.exists():
            return candidate
    return None


def window(run_dir):
    """release..cleared epochs, so the fill phase stays out of the stage numbers."""
    path = run_file(run_dir, 'events.jsonl')
    if path is None:
        return None, None
    start = end = None
    for line in path.read_text(encoding='utf-8').splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        name = event.get('event')
        try:
            epoch = float(event.get('epoch'))
        except (TypeError, ValueError):
            continue
        if name == 'release':
            start = epoch
        elif name == 'cleared':
            end = epoch
    # Both events are required: without them the window is unknown and the stage
    # numbers would silently cover the fill phase as well.
    if start is None or end is None or end <= start:
        return None, None
    return start, end


def read_stages(run_dir):
    samples = run_file(run_dir, 'samples.csv')
    if samples is None:
        return {}
    start, end = window(run_dir)
    if start is None:
        return {}
    with samples.open(newline='', encoding='utf-8') as handle:
        rows = list(csv.DictReader(handle))
    if len(rows) < 3:
        return {}
    if start and end:
        rows = [r for r in rows if start <= float(r.get('epoch') or 0) <= end]
        if len(rows) < 2:
            return {}

    def val(row, key):
        raw = (row.get(key) or '').strip()
        if not raw:
            return None
        try:
            return float(raw)
        except ValueError:
            return None

    first, last = rows[0], rows[-1]
    a0, a1 = val(first, 'Duckdb_cdc_applied'), val(last, 'Duckdb_cdc_applied')
    if a0 is None or a1 is None:
        return {}
    applied = a1 - a0
    if applied <= 0:
        return {}
    out = {}
    for stage in STAGES:
        col = 'Duckdb_cdc_' + stage
        v0, v1 = val(first, col), val(last, col)
        if v0 is None or v1 is None:
            continue
        delta = v1 - v0
        if delta < 0:
            continue  # counter reset inside the window: the run is not comparable
        out[stage] = delta / applied
    return out


def bootstrap_ci(values, resamples=10000, seed=1):
    gen = random.Random(seed)
    n = len(values)
    medians = []
    for _ in range(resamples):
        medians.append(statistics.median([values[gen.randrange(n)] for _ in range(n)]))
    medians.sort()
    return medians[int(0.025 * resamples)], medians[int(0.975 * resamples) - 1]


def permutation_p(base, on, rounds=20000, seed=2):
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
        'base': [round(x, 4) for x in base],
        'on': [round(x, 4) for x in on],
        'pairs': len(ratios),
        # Interval-only verdict, kept for callers that do not know about Holm.
        'significant': bool(lo > 1.0 or hi < 1.0),
        'base_median': round(statistics.median(base), 3),
        'on_median': round(statistics.median(on), 3),
        'ratio_median': round(statistics.median(ratios), 4),
        'ratio_ci95': [round(lo, 4), round(hi, 4)],
        'p_permutation': round(permutation_p(base, on), 6),
    }


def holm(entries):
    """Holm across every comparison in the campaign; returns the adjusted alpha hit."""
    tests = []
    for key, block in entries:
        p = block.get('p_permutation')
        if p is not None:
            tests.append((p, key))
    tests.sort()
    m = len(tests)
    rejected = set()
    for rank, (p, key) in enumerate(tests, start=1):
        threshold = 0.05 / (m - rank + 1)
        if p <= threshold:
            rejected.add(key)
        else:
            break
    return rejected, m


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--toggles', required=True)
    ap.add_argument('--pairs', type=int, default=8)
    ap.add_argument('--fill-seconds', type=int, default=30)
    ap.add_argument('--table-size', type=int, default=1000001)
    ap.add_argument('--artifacts', default='local/artifacts/bench')
    ap.add_argument('--label', default='paired-' + time.strftime('%Y%m%d-%H%M%S'))
    ap.add_argument('--seed', type=int, default=7)
    a = ap.parse_args()

    gen = random.Random(a.seed)
    out_dir = REPO / a.artifacts / a.label
    out_dir.mkdir(parents=True, exist_ok=True)
    report = {'label': a.label, 'pairs_requested': a.pairs, 'seed': a.seed,
              'toggles': {}, 'skipped': [], 'pair_order': []}

    for raw in a.toggles.split(','):
        toggle = raw.strip()
        if not toggle:
            continue
        base_tps, on_tps, base_stage, on_stage = [], [], {}, {}
        for pair in range(1, a.pairs + 1):
            order = ['base', 'on']
            gen.shuffle(order)
            report['pair_order'].append({'toggle': toggle, 'pair': pair, 'order': order})
            arms, failure = {}, None
            for arm in order:
                label = '%s-%s-%s-%d' % (a.label, toggle, arm, pair)
                run_dir, rc = run_once(label, toggle, arm == 'on', a)
                ok, why = usable(run_dir, rc, toggle, arm == 'on')
                if not ok:
                    failure = {'toggle': toggle, 'pair': pair, 'arm': arm, 'reason': why}
                    break
                arms[arm] = (read_tps(run_dir), read_stages(run_dir))
            if failure:
                # Drop the whole pair: keeping the surviving arm would unbalance it.
                report['skipped'].append(failure)
                print('[%s] %s pair %d skipped: %s' % (time.strftime('%H:%M:%S'), toggle, pair, failure['reason']), flush=True)
                continue
            btps, bstages = arms['base']
            otps, ostages = arms['on']
            if btps is None or otps is None:
                report['skipped'].append({'toggle': toggle, 'pair': pair, 'arm': 'both', 'reason': 'no tps in summary'})
                continue
            base_tps.append(btps)
            on_tps.append(otps)
            for key in set(bstages) & set(ostages):
                base_stage.setdefault(key, []).append(bstages[key])
                on_stage.setdefault(key, []).append(ostages[key])
            print('[%s] %s pair %d done' % (time.strftime('%H:%M:%S'), toggle, pair), flush=True)
        entry = {'tps': summarise(base_tps, on_tps), 'stages': {}}
        for stage in sorted(set(base_stage) & set(on_stage)):
            entry['stages'][stage] = summarise(base_stage[stage], on_stage[stage])
        report['toggles'][toggle] = entry
        out_dir.joinpath('paired.json').write_text(json.dumps(report, indent=1, ensure_ascii=False))
        print('%s: tps %s ci %s' % (toggle, entry['tps'].get('ratio_median'),
                                    entry['tps'].get('ratio_ci95')), flush=True)

    entries = []
    for toggle, entry in report['toggles'].items():
        for metric, block in [('tps', entry['tps'])] + sorted(entry['stages'].items()):
            if 'error' not in block:
                entries.append((toggle + ':' + metric, block))
    rejected, comparisons = holm(entries)

    md = ['# Paired A/B: %s' % a.label, '',
          'Randomised order inside each pair, %d pairs requested, seed %d.' % (a.pairs, a.seed),
          'Window for stage counters: release..cleared. Comparisons in the campaign: %d.' % comparisons,
          'Verdict needs the 95 % interval to exclude 1.0 **and** Holm to survive; the Holm column says so.', '',
          '| toggle | metric | pairs | base | on | ratio | 95 % CI | p | Holm | verdict |',
          '|---|---|---:|---:|---:|---:|---|---:|---|---|']
    for toggle, entry in report['toggles'].items():
        blocks = [('tps', entry['tps'])] + sorted(entry['stages'].items())
        for metric, block in blocks:
            if 'error' in block:
                md.append('| %s | %s | — | — | — | — | — | — | — | %s |' % (toggle, metric, block['error']))
                continue
            key = toggle + ':' + metric
            survived = key in rejected
            interval = block['ratio_ci95'][0] > 1.0 or block['ratio_ci95'][1] < 1.0
            verdict = 'effect' if (interval and survived) else ('weak' if interval else 'no effect')
            md.append('| %s | %s | %d | %.4g | %.4g | %.3f | %.3f..%.3f | %.4f | %s | %s |' % (
                toggle, metric, block.get('pairs', 0), block['base_median'], block['on_median'],
                block['ratio_median'], block['ratio_ci95'][0], block['ratio_ci95'][1],
                block['p_permutation'], 'yes' if survived else 'no', verdict))
    if report['skipped']:
        md += ['', '## Пропущенные пары', '', '| toggle | pair | arm | reason |', '|---|---:|---|---|']
        for item in report['skipped']:
            md.append('| %s | %d | %s | %s |' % (item['toggle'], item['pair'], item['arm'], item['reason']))
    out_dir.joinpath('paired.md').write_text('\n'.join(md) + '\n', encoding='utf-8')
    out_dir.joinpath('paired.json').write_text(json.dumps(report, indent=1, ensure_ascii=False))
    print('report: ' + str(out_dir / 'paired.md'))
    if not any('error' not in e['tps'] for e in report['toggles'].values()):
        print('no usable pairs: nothing was measured', file=sys.stderr)
        raise SystemExit(1)


if __name__ == '__main__':
    main()
