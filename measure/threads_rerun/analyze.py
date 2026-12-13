import sys,re,os,json,glob,statistics as st
def inner(d):
    for x in sorted(os.listdir(d)):
        if os.path.isdir(f'{d}/{x}') and not x.endswith('-warm') and x not in ('src','rep','cli'): return x
def tbl(d):
    I=inner(d)
    r={}
    t=open(f'{d}/{I}/times.txt').read().split()
    t0=int(t[1]); t1=int(t[3]); r['t0']=t0;r['t1']=t1
    sb=open(f'{d}/{I}/sysbench.txt').read()
    m=re.search(r'transactions:\s+(\d+)\s+\(([\d.]+) per sec',sb); r['tps']=float(m.group(2)) if m else None
    m=re.search(r'95th percentile:\s+([\d.]+)',sb); r['p95_ms']=float(m.group(1)) if m else None
    m=re.search(r'errors:\s+(\d+)',sb); r['sb_errors']=int(m.group(1)) if m else None
    # CDC samples
    S={}
    for l in open(f'{d}/{I}/lag.raw'):
        p=l.strip().split('|')
        if len(p)==3: S.setdefault(int(p[0]),{})[p[1]]=p[2]
    ts=sorted(S)
    def num(k): return [(t,float(S[t][k])) for t in ts if k in S[t] and re.fullmatch(r'[\d.]+',S[t][k])]
    w0,w1=t0+60,t0+300
    def window(series): return [(t,v) for t,v in series if w0<=t<=w1]
    ap=window(num('Duckdb_cdc_applied'))
    if len(ap)>=2:
        # handle counter reset on recycle: sum positive deltas
        tot=0
        for (a,x),(b,y) in zip(ap,ap[1:]): tot+= (y-x) if y>=x else y
        r['applied_per_s']=tot/(ap[-1][0]-ap[0][0])
    pe=window(num('Duckdb_cdc_pending_records'))
    if len(pe)>=2:
        n=len(pe); xs=[t for t,_ in pe]; ys=[v for _,v in pe]
        mx=sum(xs)/n; my=sum(ys)/n
        r['pending_slope_per_s']=sum((x-mx)*(y-my) for x,y in zip(xs,ys))/max(1,sum((x-mx)**2 for x in xs))
        r['pending_end']=ys[-1]; r['pending_max']=max(ys)
    lg=[float(S[t]['Duckdb_cdc_apply_lag_seconds']) for t in ts if w0<=t<=w1 and re.fullmatch(r'[\d.]+',S[t].get('Duckdb_cdc_apply_lag_seconds',''))]
    if lg: r['lag_mean_s']=st.mean(lg); r['lag_max_s']=max(lg)
    # reports
    rp={}
    for f in glob.glob(f'{d}/{I}/reports-*.txt'):
        for l in open(f):
            q,s,x,*_=l.split(); rp.setdefault(q,[]).append((s,float(x)))
    for q,v in rp.items(): r[q]=f"{len(v)}/{sum(1 for s,_ in v if s=='ok')}ok/{st.mean(x for _,x in v):.1f}s"
    # cpu
    for host in ('src','rep','cli'):
        f=f'{d}/{host}/col/mpstat.txt'
        if os.path.exists(f):
            u=[]
            for l in open(f):
                p=l.split()
                if len(p)>=13 and p[2] in('all',) and p[1] not in('AM','PM') or (len(p)>=13 and p[3]=='all'):
                    try:
                        t=int(p[0]); idle=float(p[-1])
                        if w0<=t<=w1: u.append(100-idle)
                    except: pass
            if u: r[f'cpu_{host}']=round(st.mean(u),1)
        f=f'{d}/{host}/col/iostat.txt'
        if os.path.exists(f):
            ut=[]
            for l in open(f):
                p=l.split()
                if len(p)>10 and p[1].startswith(('nvme0n1','xvda')) and not p[1].endswith(tuple('p1 p15 p14'.split())):
                    try:
                        t=int(p[0]); 
                        if w0<=t<=w1: ut.append(float(p[-1]))
                    except: pass
            if ut: r[f'disk_util_{host}']=f"{st.mean(ut):.0f}({max(ut):.0f})"
    f=f'{d}/rep/col/pidstat.txt'
    if os.path.exists(f):
        th={}
        for l in open(f):
            p=l.split()
            if len(p)>=10 and re.fullmatch(r'\d+',p[0]) and p[3]!='-' and p[2] not in ('UID',):
                try:
                    t=int(p[0]); 
                    if w0<=t<=w1 and p[3].startswith('-')==False: pass
                except: continue
        # TID rows: epoch time uid tgid tid %usr %system %guest %wait %CPU cpu cmd
        acc={}
        for l in open(f):
            p=l.split()
            try:
                t=int(p[0]); tid=p[4]; cpu=float(p[9]); name=p[-1]
            except: continue
            if p[4]!='-' and w0<=t<=w1: acc.setdefault((tid,name),[]).append(cpu)
        if acc:
            best=max(acc.items(),key=lambda kv: sum(kv[1])/len(kv[1]))
            r['busiest_thread']=f"{best[0][1]}:{sum(best[1])/len(best[1]):.0f}%"
    f=f'{d}/rep/col/rss.txt'
    if os.path.exists(f):
        v=[int(l.split()[1]) for l in open(f) if len(l.split())==2 and w0<=int(l.split()[0])<=w1]
        if v: r['rss_gb_mean_max']=f"{st.mean(v)/1e6:.1f}/{max(v)/1e6:.1f}"
    try: r['per_hg']=open(f'{d}/{I}/per-hostgroup.txt').read().split()
    except: pass
    r['recycles_in_window']=0
    if os.path.exists(f'{d}/recycle.log'):
        for l in open(f'{d}/recycle.log'):
            q=l.split()
            if len(q)>1 and q[0].isdigit() and q[1]=='recycled' and t0<=int(q[0])<=t1: r['recycles_in_window']+=1
    return r
if __name__=='__main__':
    for d in sys.argv[1:]:
        print(os.path.basename(d.rstrip('/')),json.dumps(tbl(d.rstrip('/'))))
