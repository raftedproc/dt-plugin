import sys, re, collections, statistics as st, os
R = "raw"
def run(tag):
    d = {}
    for l in open(f"{R}/{tag}/positions.txt"):
        k, v, x = l.split(); d[k] = int(x)
    t0, t1 = d["APPLIED_BEFORE"], d["APPLIED_END"]
    lag = []; ap = {}; errs = []
    for l in open(f"{R}/{tag}/{tag}/lag.raw"):
        t, k, v = l.strip().split("|", 2); t = int(t)
        if k == "Duckdb_cdc_applied_commit_timestamp" and t0 <= t <= t1:
            try: lag.append(t - int(v))
            except: pass
        if k == "Duckdb_cdc_applied":
            try: ap[t] = int(v)
            except: pass
        if k == "Duckdb_cdc_state" and v != "RUNNING": errs.append((t - t0, v))
    ts = sorted(t for t in ap if t0 <= t <= t1)
    stall = cur = 0; prev = None; start = None
    for t in ts:
        if prev is not None and ap[t] == ap[prev]:
            cur = t - start
        else:
            start = t; cur = 0
        stall = max(stall, cur); prev = t
    g = open(f"{R}/{tag}/{tag}/gotpc.log").read()
    tpmc = re.search(r"tpmC: ([\d.]+)", g).group(1)
    aq = sum(int(c) for c in re.findall(r"\[Summary\] Q\d+ +- Count: (\d+)", g))
    tA = tB = 0; w = []; rows = {}
    for l in open(f"{R}/{tag}/io_sampler.txt"):
        x = l.split()
        if len(x) < 5: continue
        kv = dict(i.split("=") for i in x[1:] if "=" in i)
        t = int(x[0])
        if t0 <= t <= t1:
            tA = max(tA, int(kv.get("tmpA_kb") or 0)); tB = max(tB, int(kv.get("tmpB_kb") or 0))
        if kv.get("wr_b"): rows[t] = int(kv["wr_b"])
    kk = sorted(rows); w = [(rows[b]-rows[a])/(b-a)/2**20 for a, b in zip(kk, kk[1:]) if t0 <= b <= t1 and b > a]
    D = collections.Counter(); gd = 0
    for l in open(f"{R}/{tag}/thread_sampler.txt"):
        p = l.split(None, 2)
        if len(p) < 3: continue
        if p[1] == "THREAD" and t0 <= int(p[0]) <= t1 and "state=D" in p[2]:
            kv = dict(x.split("=", 1) for x in p[2].split()); D[kv["wchan"]] += 1
        if p[1] == "GDB" and "start" in p[2]: gd += 1
    cpu = []
    for l in open(f"{R}/{tag}/rep/col/mpstat.txt"):
        x = l.split()
        if len(x) > 12 and x[2] == "all" and x[0].isdigit() and t0 <= int(x[0]) <= t1:
            try: cpu.append(100 - float(x[-1]) - float(x[6]))
            except: pass
    L = sorted(lag)
    return (f"{tag}: tpmC {tpmc} | applied/s {(d['APPLIED_END'] and (ap[ts[-1]]-ap[ts[0]])/(ts[-1]-ts[0])):.0f} | lag mean {st.mean(L):.1f} max {max(L)} | longest flat applied {stall} s | temp A {tA/1024:.0f} MB, temp B {tB/1024:.0f} MB | proc write {st.mean(w):.0f} MB/s | D-samples {sum(D.values())} {dict(D.most_common(3))} | gdb snaps {gd} | cpu(no iowait) {st.mean(cpu) if cpu else float('nan'):.0f}% | AP queries {aq} | state errs {errs[:1]}")
for t in sys.argv[1:]:
    try: print(run(t))
    except Exception as e: print(t, "ERR", repr(e))
