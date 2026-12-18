import os
import re
import sys
import time


def pct(xs, p):
    if not xs:
        return float('nan')
    s = sorted(xs)
    return s[min(len(s) - 1, int(p * len(s)))]


def stats(name, xs, unit=''):
    if not xs:
        return '%s: no samples' % name
    return '%s: mean %.1f, p95 %.1f, max %.1f %s (n=%d)' % (name, sum(xs) / len(xs), pct(xs, 0.95), max(xs), unit, len(xs))


def hms(t):
    return time.strftime('%H:%M:%S', time.gmtime(t))


def in_win(clock, w0, w1):
    return w0 <= clock <= w1


def pidstat(path, w0, w1):
    proc, threads = [], {}
    hdr = None
    for line in open(path):
        f = line.split()
        if len(f) < 4:
            continue
        if '%CPU' in f:
            hdr = f
            continue
        if hdr is None or '%CPU' not in hdr or not re.match(r'\d\d:\d\d:\d\d', f[0]):
            continue
        if len(f) != len(hdr):
            continue
        if not in_win(f[0], w0, w1):
            continue
        cpu = float(f[hdr.index('%CPU')])
        if f[hdr.index('TID')] == '-':
            proc.append(cpu)
        else:
            threads.setdefault(f[hdr.index('TID')], []).append(cpu)
    top = sorted(((sum(v) / len(v), k) for k, v in threads.items()), reverse=True)[:8]
    return proc, top


def mpstat(path, w0, w1):
    allb, maxcore = [], []
    cur, per = None, []
    for line in open(path):
        f = line.split()
        if len(f) < 5 or not re.match(r'\d\d:\d\d:\d\d', f[0]) or f[1] == 'CPU':
            continue
        if not in_win(f[0], w0, w1):
            continue
        busy = 100 - float(f[-1])
        if f[1] == 'all':
            if per:
                maxcore.append(max(per))
            per = []
            allb.append(busy)
        else:
            per.append(busy)
    if per:
        maxcore.append(max(per))
    return allb, maxcore


def iostat(path, w0, w1, dev):
    out = {k: [] for k in ('rMB', 'wMB', 'riops', 'wiops', 'r_await', 'w_await', 'util')}
    clock = None
    hdr = None
    for line in open(path):
        m = re.match(r'\d\d/\d\d/\d\d (\d\d:\d\d:\d\d)', line)
        if m:
            clock = m.group(1)
            continue
        f = line.split()
        if not f:
            continue
        if f[0] == 'Device':
            hdr = f
            continue
        if hdr and f[0] == dev and clock and in_win(clock, w0, w1):
            g = dict(zip(hdr, f))
            out['rMB'].append(float(g['rkB/s']) / 1024)
            out['wMB'].append(float(g['wkB/s']) / 1024)
            out['riops'].append(float(g['r/s']))
            out['wiops'].append(float(g['w/s']))
            out['r_await'].append(float(g['r_await']))
            out['w_await'].append(float(g['w_await']))
            out['util'].append(float(g['%util']))
    return out


def sar(path, w0, w1):
    rx, tx = [], []
    for line in open(path):
        f = line.split()
        if len(f) >= 6 and re.match(r'\d\d:\d\d:\d\d', f[0]) and f[1] not in ('lo', 'IFACE') and in_win(f[0], w0, w1):
            rx.append(float(f[4]) / 1024)
            tx.append(float(f[5]) / 1024)
    return rx, tx


def status(path, t0, t1):
    rows = []
    cur = None
    for line in open(path):
        if line.startswith('T='):
            if cur:
                rows.append(cur)
            cur = {'T': float(line[2:])}
            continue
        f = line.rstrip('\n').split('\t')
        if cur is not None and len(f) == 2:
            cur[f[0]] = f[1]
    if cur:
        rows.append(cur)
    return [r for r in rows if t0 <= r['T'] <= t1]


def probe(path, t0, t1):
    rows = []
    for line in open(path):
        p = line.split()
        if len(p) < 3:
            continue
        kv = dict(x.split('=', 1) for x in p[1:] if '=' in x)
        try:
            rows.append((float(p[0]), int(kv['Duckdb_cdc_applied']), int(kv['Duckdb_cdc_pending_records']), kv.get('Duckdb_cdc_committer_phase', '')))
        except (KeyError, ValueError):
            pass
    return [r for r in rows if t0 <= r[0] <= t1]


def main():
    d, t0, t1 = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
    rate = float(sys.argv[4]) if len(sys.argv) > 4 else 0
    w0, w1 = hms(t0), hms(t1)
    print('window %s-%s UTC (%d s)' % (w0, w1, t1 - t0))
    pr = probe(os.path.join(d, 'probe_1s.txt'), t0, t1)
    if len(pr) > 2:
        b = {}
        for t, a, pend, ph in pr:
            b.setdefault(int((t - t0) // 10), []).append((t, a))
        rates = []
        for k in sorted(b):
            v = b[k]
            if len(v) > 1 and v[-1][0] > v[0][0]:
                rates.append((v[-1][1] - v[0][1]) / (v[-1][0] - v[0][0]))
        total = (pr[-1][1] - pr[0][1]) / (pr[-1][0] - pr[0][0])
        stall, run_start = 0.0, pr[0][0]
        for i in range(1, len(pr)):
            if pr[i][1] != pr[i - 1][1]:
                stall = max(stall, pr[i][0] - run_start)
                run_start = pr[i][0]
        stall = max(stall, pr[-1][0] - run_start)
        print('applied tx/s over window: %.0f' % total)
        print(stats('applied tx/s, 10 s buckets', rates))
        print('10 s buckets: ' + ' '.join('%.0f' % (r / 1000) for r in rates) + ' (k tx/s)')
        print('longest time with no applied change: %.1f s' % stall)
        pend = [r[2] for r in pr]
        print(stats('pending records', pend))
        if rate:
            print(stats('data age estimate = pending / paced rate', [p / rate for p in pend], 's'))
        phases = {}
        for r in pr:
            phases[r[3]] = phases.get(r[3], 0) + 1
        print('committer phase samples: ' + ', '.join('%s %d' % kv for kv in sorted(phases.items())))
    for role in ('rep', 'src'):
        rd = os.path.join(d, role)
        if not os.path.isdir(rd):
            continue
        print('--- %s' % role)
        if os.path.exists(os.path.join(rd, 'pidstat.txt')):
            proc, top = pidstat(os.path.join(rd, 'pidstat.txt'), w0, w1)
            print(stats('mariadbd CPU %', proc))
            print('top threads mean CPU %: ' + ', '.join('%s %.0f' % (k, m) for m, k in top))
        if os.path.exists(os.path.join(rd, 'mpstat.txt')):
            allb, mc = mpstat(os.path.join(rd, 'mpstat.txt'), w0, w1)
            print(stats('machine busy % (all cores)', allb))
            print(stats('busiest core busy %', mc))
        if os.path.exists(os.path.join(rd, 'iostat.txt')):
            io = iostat(os.path.join(rd, 'iostat.txt'), w0, w1, 'nvme0n1')
            for k in ('rMB', 'wMB', 'riops', 'wiops', 'r_await', 'w_await', 'util'):
                print(stats('nvme0n1 ' + k, io[k]))
        if os.path.exists(os.path.join(rd, 'sar_net.txt')):
            rx, tx = sar(os.path.join(rd, 'sar_net.txt'), w0, w1)
            print(stats('net rx MB/s', rx))
            print(stats('net tx MB/s', tx))
        sp = os.path.join(rd, 'status.txt')
        if role == 'rep' and os.path.exists(sp):
            st = status(sp, t0, t1)
            rss = [int(r['rss_kb']) / 1048576 for r in st if r.get('rss_kb', '').isdigit()]
            print(stats('RSS GB', rss))
            if len(st) > 1:
                dt = st[-1]['T'] - st[0]['T']
                for k in ('Duckdb_cdc_injection_us', 'Duckdb_cdc_flush_us', 'Duckdb_cdc_commit_us', 'Duckdb_cdc_apply_us'):
                    try:
                        print('%s: %.1f %% of wall time' % (k, 100 * (int(st[-1][k]) - int(st[0][k])) / 1e6 / dt))
                    except (KeyError, ValueError):
                        pass
                for k in ('Duckdb_cdc_flushes', 'Duckdb_cdc_vacuum_checkpoints', 'Duckdb_cdc_background_checkpoints'):
                    try:
                        print('%s in window: %d' % (k, int(st[-1][k]) - int(st[0][k])))
                    except (KeyError, ValueError):
                        pass
                for k in ('Duckdb_cdc_max_flush_batches', 'Duckdb_cdc_max_vacuum_checkpoint_us', 'Duckdb_cdc_max_background_checkpoint_us'):
                    print('%s at end: %s' % (k, st[-1].get(k)))


main()
