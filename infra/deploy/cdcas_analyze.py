#!/usr/bin/env python3
import sys, re, json, statistics as st, datetime, glob, os
def load(run):
    meta = {}
    for line in open(run + '/meta.txt'):
        for m in re.finditer(r'(\w+)=([\d.]+)', line):
            meta[m.group(1)] = float(m.group(2))
    return meta
def status_series(path):
    rows, cur = [], None
    for line in open(path):
        line = line.rstrip('\n')
        if line.startswith('T '):
            cur = {'t': float(line.split()[1])}; rows.append(cur)
        elif line.startswith('RSS') and cur is not None:
            parts = line.split()
            if len(parts) > 1: cur['rss'] = int(parts[1]) / 1048576
        elif line.startswith('WAL') and cur is not None:
            parts = line.split()
            cur['wal'] = int(parts[1]) / 1e9; cur['db'] = int(parts[3]) / 1e9
        elif cur is not None and '\t' in line:
            k, v = line.split('\t', 1)
            cur[k] = v
    return rows
def num(r, k):
    try: return float(r[k])
    except Exception: return None
def mp_epochs(path, day):
    out = []
    for line in open(path):
        m = re.match(r'(\d\d):(\d\d):(\d\d)\s+all\s+(.*)', line)
        if m:
            f = m.group(4).split()
            t = datetime.datetime(*day, int(m.group(1)), int(m.group(2)), int(m.group(3)), tzinfo=datetime.timezone.utc).timestamp()
            out.append((t, 100 - float(f[-1])))
    return out
def pct(v, p):
    v = sorted(v); return v[min(len(v) - 1, int(len(v) * p / 100))] if v else None
def analyze(run, warm=60):
    meta = load(run)
    t0, t1 = meta['load_start'], meta['load_end']
    w0 = t0 + warm
    day = datetime.datetime.fromtimestamp(t0, datetime.timezone.utc).timetuple()[:3]
    res = {'run': os.path.basename(run)}
    sb = open(run + '/sysbench.txt').read()
    tp = [float(x) for x in re.findall(r'transactions:\s+\d+\s+\(([\d.]+) per sec', sb)]; res['src_tps'] = round(sum(tp), 1) if tp else None
    pp = [float(x) for x in re.findall(r'95th percentile:\s+([\d.]+)', sb)]; res['p95_ms'] = max(pp) if pp else None
    res['sysbench_fatal'] = len(re.findall('FATAL', sb))
    rows = [r for r in status_series(run + '/rep/cdc_status.txt') if w0 <= r['t'] <= t1 and num(r, 'Duckdb_cdc_applied') is not None]
    if len(rows) > 5:
        dt = rows[-1]['t'] - rows[0]['t']
        res['applied_per_s'] = round((num(rows[-1], 'Duckdb_cdc_applied') - num(rows[0], 'Duckdb_cdc_applied')) / dt)
        pend = [(r['t'], num(r, 'Duckdb_cdc_pending_records')) for r in rows if num(r, 'Duckdb_cdc_pending_records') is not None]
        n = len(pend); xm = sum(p[0] for p in pend) / n; ym = sum(p[1] for p in pend) / n
        res['pending_slope_per_s'] = round(sum((p[0] - xm) * (p[1] - ym) for p in pend) / max(1e-9, sum((p[0] - xm) ** 2 for p in pend)), 1)
        rate = res['src_tps'] or 1
        age = [p[1] / rate for p in pend]
        res['age_mean_s'] = round(st.mean(age), 1); res['age_p95_s'] = round(pct(age, 95), 1); res['age_max_s'] = round(max(age), 1)
        app = [(r['t'], num(r, 'Duckdb_cdc_applied')) for r in rows]
        stops = 0; cur = 0; longest = 0
        for (ta, aa), (tb, ab) in zip(app, app[1:]):
            if ab == aa: cur += tb - ta; longest = max(longest, cur)
            else: cur = 0
        res['longest_no_progress_s'] = round(longest, 1)
        for k, name in (('Duckdb_cdc_compactions', 'compactions'), ('Duckdb_cdc_background_checkpoints', 'bg_ckpts')):
            a, b = num(rows[0], k), num(rows[-1], k)
            if a is not None and b is not None: res[name] = int(b - a)
        for k, name in (('Duckdb_cdc_max_compaction_swap_us', 'max_swap_s'), ('Duckdb_cdc_max_background_checkpoint_us', 'max_bg_ckpt_s'), ('Duckdb_cdc_max_vacuum_checkpoint_us', 'max_vacuum_ckpt_s')):
            v = num(rows[-1], k)
            if v is not None: res[name] = round(v / 1e6, 1)
        rss = [r['rss'] for r in rows if 'rss' in r]
        if rss: res['rep_rss_gb_mean'] = round(st.mean(rss), 1); res['rep_rss_gb_max'] = round(max(rss), 1)
        wal = [r['wal'] for r in rows if 'wal' in r]
        if wal: res['wal_gb_max'] = round(max(wal), 2); res['db_gb_start'] = round([r['db'] for r in rows if 'db' in r][0], 1); res['db_gb_end'] = round([r['db'] for r in rows if 'db' in r][-1], 1)
        f = num(rows[-1], 'Duckdb_cdc_background_checkpoint_failures')
        if f is not None: res['bg_ckpt_failures'] = int(f)
        res['state_err'] = rows[-1].get('Duckdb_cdc_error', '')
    for role in ('src', 'rep', 'cli'):
        mp = [v for t, v in mp_epochs(f'{run}/{role}/mpstat.txt', day) if w0 <= t <= t1]
        if mp: res[f'cpu_{role}_mean'] = round(st.mean(mp), 1); res[f'cpu_{role}_p95'] = round(pct(mp, 95), 1)
    ps = f'{run}/rep/pidstat.txt'
    if os.path.exists(ps):
        thr = {}
        for line in open(ps):
            m = re.match(r'(\d\d):(\d\d):(\d\d)\s+\d+\s+-\s+(\d+)\s+(\S+)\s+(\S+)\s+\S+\s+(\S+)\s+(\S+)\s+\d+\s+(\S+)', line)
            if m:
                t = datetime.datetime(*day, int(m.group(1)), int(m.group(2)), int(m.group(3)), tzinfo=datetime.timezone.utc).timestamp()
                if w0 <= t <= t1: thr.setdefault((m.group(4), m.group(9)), []).append(float(m.group(8)))
        top = sorted(((st.mean(v), k) for k, v in thr.items()), reverse=True)[:4]
        res['rep_threads_cpu_mean'] = [(round(a), k[1]) for a, k in top]
    qs = []
    for f in glob.glob(run + '/q.*'):
        qs += [float(l.split()[1]) for l in open(f) if l.startswith('Q ')]
    if qs: res['queries'] = len(qs); res['q_mean_s'] = round(st.mean(qs), 2); res['q_p95_s'] = round(pct(qs, 95), 2)
    res['catchup_s'] = meta.get('catchup_s')
    return res
if __name__ == '__main__':
    for run in sys.argv[1:]:
        try: print(json.dumps(analyze(run)))
        except Exception as e: print(json.dumps({'run': run, 'error': repr(e)}))
