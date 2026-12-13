import sys,re,os,json,statistics as st
sys.path.insert(0,os.path.dirname(os.path.abspath(__file__)))
R='/home/ubuntu/bench-artifacts/cdc-limits/pr17_htap/raw'
def inner(d):
    for x in sorted(os.listdir(d)):
        if os.path.isdir(f'{d}/{x}') and not x.endswith('-warm') and x not in('src','rep','cli'): return x
def deep(d):
    I=inner(d); t=open(f'{d}/{I}/times.txt').read().split(); t0=int(t[1]); w0,w1=t0+60,t0+300
    out={}
    S={}
    for l in open(f'{d}/{I}/lag.raw'):
        p=l.strip().split('|')
        if len(p)==3: S.setdefault(int(p[0]),{})[p[1]]=p[2]
    ap=[(t,float(S[t]['Duckdb_cdc_applied'])) for t in sorted(S) if w0<=t<=w1 and re.fullmatch(r'\d+',S[t].get('Duckdb_cdc_applied',''))]
    rates=[]
    for (a,x),(b,y) in zip(ap,ap[1:]):
        if y>=x and b>a: rates.append((y-x)/(b-a))
    if rates:
        rs=sorted(rates); n=len(rs)
        out['rate_p10']=rs[n//10]; out['rate_p50']=rs[n//2]; out['rate_p90']=rs[n*9//10]
        out['zero_s']=sum(1 for r in rates if r==0)
        run=0;mx=0
        for r in rates:
            run=run+1 if r<=0 else 0; mx=max(mx,run)
        out['max_stall_s']=mx
    st_=[S[t].get('Duckdb_cdc_state') for t in sorted(S) if w0<=t<=w1]
    out['states']=sorted(set(x for x in st_ if x))
    acc={};names={}
    for l in open(f'{d}/rep/col/pidstat.txt'):
        p=l.split()
        try: t=int(p[0]);tid=p[4];cpu=float(p[9]);nm=p[-1].replace('|__','')
        except: continue
        if tid!='-' and w0<=t<=w1: acc.setdefault(tid,[]).append(cpu);names[tid]=nm
    nt=max((len(v) for v in acc.values()),default=1)
    tot={}
    for tid,v in acc.items():
        m=sum(v)/nt
        tot.setdefault(names[tid],[0,0,0]); tot[names[tid]][0]+=m; tot[names[tid]][1]+=1
        tot[names[tid]][2]=max(tot[names[tid]][2],m)
    out['threads_by_name']=sorted(((n,round(a,0),c,round(mx,0)) for n,(a,c,mx) in tot.items()),key=lambda x:-x[1])[:5]
    vals={k:[] for k in('r','w','rkb','wkb','util','wait','aqu')}
    for l in open(f'{d}/rep/col/iostat.txt'):
        p=l.split()
        if len(p)>20 and p[1]=='nvme0n1':
            try:
                t=int(p[0])
                if w0<=t<=w1:
                    vals['r'].append(float(p[2]));vals['rkb'].append(float(p[3]));vals['w'].append(float(p[8]));vals['wkb'].append(float(p[9]));vals['wait'].append(float(p[11]));vals['aqu'].append(float(p[-2]));vals['util'].append(float(p[-1]))
            except: pass
    if vals['w']:
        out['disk']=dict(riops=round(st.mean(vals['r'])),wiops=round(st.mean(vals['w'])),rMBs=round(st.mean(vals['rkb'])/1024,1),wMBs=round(st.mean(vals['wkb'])/1024,1),wMBs_max=round(max(vals['wkb'])/1024),util_mean=round(st.mean(vals['util'])),util_max=round(max(vals['util'])),w_await=round(st.mean(vals['wait']),1))
    return out
if __name__=='__main__':
    for n in sorted(os.listdir(R)):
        d=f'{R}/{n}'
        if n.startswith('cfg') and os.path.isdir(d) and not n.endswith('.out'):
            try: print(n,json.dumps(deep(d)))
            except Exception as e: print(n,'ERR',e)
