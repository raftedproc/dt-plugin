import sys, os, re


def main():
    for d in sys.argv[1:]:
        name = os.path.basename(d.rstrip('/'))
        rate_dir = [x for x in os.listdir(d) if x.startswith('rate_')][0]
        tim = dict(x.split('=') for x in open(os.path.join(d, rate_dir, 'timing.txt')).read().split())
        t0 = int(tim['sysbench_start']) + 60
        t1 = int(tim['sysbench_end'])
        src = open(os.path.join(d, rate_dir, 'source_rate.txt')).read()
        rate = float(re.search(r'source_tx_per_s=([0-9.]+)', src).group(1))
        ages = []
        applied = []
        for line in open(os.path.join(d, 'probe_1s.txt')):
            f = line.split()
            if len(f) < 2:
                continue
            t = float(f[0])
            if t < t0 or t > t1:
                continue
            kv = dict(x.split('=') for x in f[1:] if '=' in x)
            if 'Duckdb_cdc_pending_records' in kv:
                ages.append(int(kv['Duckdb_cdc_pending_records']) / rate)
                applied.append((t, int(kv['Duckdb_cdc_applied'])))
        if len(ages) < 10:
            print(name, 'too few samples')
            continue
        ages.sort()
        ap = (applied[-1][1] - applied[0][1]) / (applied[-1][0] - applied[0][0])
        print('%s source=%.0f applied=%.0f tx/s samples=%d age_s mean=%.2f p50=%.2f p99=%.2f max=%.2f'
              % (name, rate, ap, len(ages), sum(ages) / len(ages), ages[len(ages) // 2],
                 ages[int(len(ages) * 0.99) - 1], ages[-1]))


main()
