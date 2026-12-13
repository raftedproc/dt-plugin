import os
import re
import sys

MIB = 1048576.0


def pct(xs, q):
    s = sorted(xs)
    return s[min(len(s) - 1, int(len(s) * q))] if s else float('nan')


def load(r):
    rows = []
    for line in open(os.path.join(r, 'samples.txt')):
        f = line.split()
        if not f:
            continue
        kv = dict(x.split('=', 1) for x in f[1:] if '=' in x)
        kv['t'] = float(f[0])
        rows.append(kv)
    return rows


def num(kv, k):
    v = kv.get(k, '')
    return int(v) if v.isdigit() else None


def phase(rows, t0, t1, rate, label):
    w = [x for x in rows if t0 <= x['t'] <= t1]
    if len(w) < 3:
        return '%s: too few samples' % label
    wal = [num(x, 'wal') for x in w if num(x, 'wal') is not None]
    db = [num(x, 'db') for x in w if num(x, 'db') is not None]
    up = [x for x in w if num(x, 'Duckdb_cdc_applied') is not None]
    ck0, ck1 = num(up[0], 'Duckdb_cdc_background_checkpoints'), num(up[-1], 'Duckdb_cdc_background_checkpoints')
    fl0, fl1 = (num(up[0], 'Duckdb_cdc_background_checkpoint_failures'),
                num(up[-1], 'Duckdb_cdc_background_checkpoint_failures'))
    pend = [num(x, 'Duckdb_cdc_pending_records') for x in up]
    age_s = [p / rate for p in pend] if rate else []
    page = [num(x, 'Duckdb_cdc_pending_age_seconds') for x in up if num(x, 'Duckdb_cdc_pending_age_seconds') is not None]
    longest, start, last = 0.0, None, None
    for x in up:
        a = num(x, 'Duckdb_cdc_applied')
        if last is not None and a == last and num(x, 'Duckdb_cdc_pending_records') > 0:
            start = start if start is not None else prev_t
            longest = max(longest, x['t'] - start)
        else:
            start = None
        last, prev_t = a, x['t']
    applied_rate = (num(up[-1], 'Duckdb_cdc_applied') - num(up[0], 'Duckdb_cdc_applied')) / (up[-1]['t'] - up[0]['t'])
    cpu = []
    for a, b in zip(w, w[1:]):
        try:
            db_ = int(b['cpu_busy']) - int(a['cpu_busy'])
            di = int(b['cpu_idle']) - int(a['cpu_idle'])
            if db_ + di > 0:
                cpu.append(100.0 * db_ / (db_ + di))
        except (KeyError, ValueError):
            pass
    out = ('%s %.0fs: bg_ckpt +%s fail +%s | wal MiB mean %.0f max %.0f end %.0f | db GiB %.2f->%.2f | '
           'applied %.0f tx/s | age pending/rate s mean %.2f p95 %.2f max %.2f | pending_age_seconds mean %.1f p95 %s max %s | '
           'longest apply stop %.1fs | replica cpu%% mean %.0f p95 %.0f'
           % (label, t1 - t0, ck1 - ck0, fl1 - fl0, sum(wal) / len(wal) / MIB, max(wal) / MIB, wal[-1] / MIB,
              db[0] / MIB / 1024, db[-1] / MIB / 1024, applied_rate,
              sum(age_s) / len(age_s) if age_s else float('nan'), pct(age_s, 0.95), max(age_s) if age_s else float('nan'),
              sum(page) / len(page) if page else float('nan'), pct(page, 0.95), max(page) if page else '-',
              longest, sum(cpu) / len(cpu) if cpu else float('nan'), pct(cpu, 0.95)))
    pos = [(x['t'], int(x['pos_rows'])) for x in w if x.get('pos_rows', '').isdigit()]
    if pos:
        out += ' | position rows max %d end %d' % (max(p for _, p in pos), pos[-1][1])
    k = [x for x in up if num(x, 'Duckdb_cdc_position_compactions') is not None]
    if k:
        out += ' | position compactions +%d skips +%d failures %s' % (
            num(k[-1], 'Duckdb_cdc_position_compactions') - num(k[0], 'Duckdb_cdc_position_compactions'),
            num(k[-1], 'Duckdb_cdc_position_compaction_skips') - num(k[0], 'Duckdb_cdc_position_compaction_skips'),
            k[-1].get('Duckdb_cdc_position_compaction_failures'))
    return out


def main():
    r = sys.argv[1]
    tim = dict(x.split('=') for x in open(os.path.join(r, 'timing.txt')).read().split())
    rate = float(re.search(r'source_tx_per_s=([0-9.]+)', open(os.path.join(r, 'source_rate.txt')).read()).group(1))
    rows = load(r)
    live = phase(rows, int(tim['window_start']), int(tim['window_end']), rate, 'LIVE')
    drain = phase(rows, int(tim['reader_released']), int(tim['drain_end']), 0, 'DRAIN')
    jr = os.path.join(r, 'journal.txt')
    texts = {}
    if os.path.exists(jr):
        for line in open(jr):
            m = re.search(r'(background checkpoint failed|vacuum checkpoint failed): (.*)', line)
            if m:
                key = m.group(2)[:110]
                texts[key] = texts.get(key, 0) + 1
    res = '\n'.join([live, drain, 'source %.0f tx/s; failure texts: %s' % (rate, texts or 'none')])
    open(os.path.join(r, 'SUMMARY.txt'), 'w').write(res + '\n')
    print(res.replace('\n', ' || '))


main()
