import re,os,sys,statistics as st
R='/home/ubuntu/bench-artifacts/cdc-limits/pr17_htap/raw'
def inner(d):
    for x in sorted(os.listdir(d)):
        if os.path.isdir(f'{d}/{x}') and not x.endswith('-warm') and x not in('src','rep','cli'): return x
def vm(d,w0,w1):
    r=[];b=[];idle=[];steal=[]
    for l in open(f'{d}/rep/col/vmstat.txt'):
        p=l.split()
        if len(p)>=18 and p[0].isdigit() and re.fullmatch(r'\d+',p[1]) :
            try:
                t=int(p[0])
                if w0<=t<=w1: r.append(int(p[1]));b.append(int(p[2]));steal.append(int(p[-1]))
            except: pass
    return r,b,steal
for n in sorted(os.listdir(R)):
    d=f'{R}/{n}'
    if not(n.startswith('cfg') and os.path.isdir(d) and not n.endswith('.out')): continue
    I=inner(d);t=open(f'{d}/{I}/times.txt').read().split();t0=int(t[1]);w0,w1=t0+60,t0+300
    S={}
    for l in open(f'{d}/{I}/lag.raw'):
        p=l.strip().split('|')
        if len(p)==3 and p[1]=='Duckdb_cdc_applied' and p[2].isdigit(): S[int(p[0])]=int(p[2])
    ts=sorted(t for t in S if w0<=t<=w1)
    jumps=[];last=None;lt=None
    for t in ts:
        if last is not None and S[t]>last: jumps.append((t-lt,S[t]-last))
        if last is None or S[t]!=last: last=S[t];lt=t
    big=[j for j in jumps if j[1]>200]
    if not big: print(n,'no jumps');continue
    recs=st.median(j[1] for j in big);dt=st.median(j[0] for j in big)
    r,b,steal=vm(d,w0,w1)
    print(f"{n:24s} jumps={len(big):3d} rec/jump_med={recs:7.0f} sec/jump_med={dt:4.1f} us_per_rec={dt/recs*1e6:6.0f} runq_mean={st.mean(r) if r else 0:4.1f} runq_p95={sorted(r)[int(len(r)*.95)] if r else 0} steal_max={max(steal) if steal else 0}")
