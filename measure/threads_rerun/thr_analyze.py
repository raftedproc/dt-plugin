import sys, re, glob, statistics as st
R = sys.argv[1]
def pos(tag):
    d = {}
    for l in open(f"{R}/{tag}/positions.txt"):
        k, v, t = l.split(); d[k] = (int(v), int(t))
    return d
for tag in sys.argv[2:]:
    p = pos(tag); t0 = p["APPLIED_BEFORE"][1]; t1 = p["APPLIED_END"][1]
    lag = {}; pend = {}; app = {}
    for l in open(f"{R}/{tag}/{tag}/lag.raw"):
        t, k, v = l.strip().split("|", 2); t = int(t)
        if not (t0 <= t <= t1): continue
        if k == "Duckdb_cdc_applied_commit_timestamp":
            try: lag[t] = t - int(v)
            except: pass
        elif k == "Duckdb_cdc_pending_records":
            try: pend[t] = int(v)
            except: pass
    L = sorted(lag.values()); P = list(pend.values())
    g = open(f"{R}/{tag}/{tag}/gotpc.log").read()
    tpmc = re.search(r"tpmC: ([\d.]+)", g).group(1)
    q = re.findall(r"\[Summary\] (Q\d+) +- Count: (\d+), Sum\(ms\): [\d.]+, Avg\(ms\): ([\d.]+)", g)
    qn = sum(int(c) for _, c, _ in q)
    qsum = sum(int(c) * float(a) for _, c, a in q)
    cpu = []
    for f in glob.glob(f"{R}/{tag}/rep/**/mpstat.txt", recursive=True):
        for l in open(f):
            x = l.split()
            if len(x) > 12 and x[2] == "all" and x[0].isdigit() and t0 <= int(x[0]) <= t1:
                try: cpu.append(100 - float(x[-1]))
                except: pass
    ap_rate = (p["APPLIED_END"][0] - p["APPLIED_BEFORE"][0]) / (t1 - t0)
    print(f"{tag}: tpmC {tpmc} | AP queries {qn} avg {qsum/qn if qn else 0:.0f} ms | applied/s {ap_rate:.0f} | lag mean {st.mean(L):.1f} p95 {L[int(len(L)*.95)]} max {max(L)} s | pending mean {st.mean(P):.0f} max {max(P)} | rep cpu mean {st.mean(cpu) if cpu else float('nan'):.0f}% (n={len(cpu)}) | window {t1-t0}s")
