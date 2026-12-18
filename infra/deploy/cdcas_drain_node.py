#!/usr/bin/env python3
# runs on the replica: cdcas_drain_node.py <name> <target_applied> [extra_cnf_line ...]
import subprocess, sys, time, json, os
name, target = sys.argv[1], int(sys.argv[2])
extra = sys.argv[3:]
SNAP = '/srv/as/drain_snap'
def sh(c, check=True):
    return subprocess.run(c, shell=True, capture_output=True, text=True, check=check).stdout
def q(sql):
    return sh(f'sudo mariadb -N -e "{sql}"', check=False)
def status():
    d = {}
    for line in q("SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'").splitlines():
        if '\t' in line:
            k, v = line.split('\t', 1); d[k] = v
    return d
def cpu(pid):
    f = open(f'/proc/{pid}/stat').read().rsplit(')', 1)[1].split()
    return (int(f[11]) + int(f[12])) / os.sysconf('SC_CLK_TCK')
sh('sudo systemctl stop mariadb')
sh('sudo rm -rf /var/lib/mysql && sudo cp -a %s/mysql /var/lib/mysql' % SNAP)
cnf = '[mariadbd]\nduckdb-cdc-apply-hold=ON\n' + ''.join(e + '\n' for e in extra)
open('/tmp/z95-drain.cnf', 'w').write(cnf)
sh('sudo install -m 0644 /tmp/z95-drain.cnf /etc/mysql/mariadb.conf.d/z95-drain.cnf')
sh('sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null')
sh('sudo sh -c "cat /var/lib/mysql/__duckdb.db /var/lib/mysql/__duckdb.db.wal /var/lib/mysql/duckdb_cdc/* > /dev/null 2>&1"', check=False)
sh('sudo systemctl start mariadb')
q('SET GLOBAL duckdb_cdc_enabled=ON')
for _ in range(600):
    s = status()
    if s.get('Duckdb_cdc_state') == 'ERROR':
        print(json.dumps({'name': name, 'error': s.get('Duckdb_cdc_error')})); sys.exit(1)
    if int(s.get('Duckdb_cdc_received', 0) or 0) >= target:
        break
    time.sleep(1)
pid = sh('pidof mariadbd').split()[0]
received = int(status()['Duckdb_cdc_received'])
applied0 = int(status()['Duckdb_cdc_applied'])
c0, t0 = cpu(pid), time.monotonic()
q('SET GLOBAL duckdb_cdc_apply_hold=OFF')
samples = []
while True:
    s = status()
    if s.get('Duckdb_cdc_state') == 'ERROR':
        print(json.dumps({'name': name, 'error': s.get('Duckdb_cdc_error')})); sys.exit(1)
    a = int(s['Duckdb_cdc_applied'])
    samples.append((round(time.monotonic() - t0, 2), a))
    if a >= received or time.monotonic() - t0 > 3600:
        break
    time.sleep(0.5)
t1, c1 = time.monotonic(), cpu(pid)
n = received - applied0
half = [x for x in samples if x[1] - applied0 >= n / 2][0]
res = {'name': name, 'tx': n, 'secs': round(t1 - t0, 1), 'tx_per_s': round(n / (t1 - t0)),
       'first_half_tx_per_s': round(n / 2 / half[0]), 'second_half_tx_per_s': round(n / 2 / (t1 - t0 - half[0])),
       'cpu_us_per_tx': round((c1 - c0) / n * 1e6, 1), 'compactions': s.get('Duckdb_cdc_compactions'),
       'bg_ckpts': s.get('Duckdb_cdc_background_checkpoints'), 'max_swap_s': round(int(s.get('Duckdb_cdc_max_compaction_swap_us', 0)) / 1e6, 1),
       'max_vac_ckpt_s': round(int(s.get('Duckdb_cdc_max_vacuum_checkpoint_us', 0)) / 1e6, 1)}
longest = cur = 0
for (ta, aa), (tb, ab) in zip(samples, samples[1:]):
    if ab == aa: cur += tb - ta; longest = max(longest, cur)
    else: cur = 0
res['longest_no_progress_s'] = round(longest, 1)
print(json.dumps(res))
