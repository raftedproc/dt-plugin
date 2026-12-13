import os,re,statistics as st
R='/home/ubuntu/bench-artifacts/cdc-limits/pr17_htap/raw'
def inner(d):
    for x in sorted(os.listdir(d)):
        if os.path.isdir(f'{d}/{x}') and not x.endswith('-warm') and x not in('src','rep','cli'): return x
print('run | batches/s | rec/batch | apply_busy% | apply_ms/batch | median last_ckpt_ms | last_inject_ms | last_commit_ms | spool_max_MiB | backpressure_s')
for n in sorted(os.listdir(R)):
    d=f'{R}/{n}'
    if not(n.startswith('cfg') and os.path.isdir(d) and not n.endswith('.out')) or 'r10000' in n: continue
    I=inner(d);t0=int(open(f'{d}/{I}/times.txt').read().split()[1]);w0,w1=t0+60,t0+300
    S={}
    for l in open(f'{d}/{I}/lag.raw'):
        p=l.strip().split('|')
        if len(p)==3 and w0<=int(p[0])<=w1: S.setdefault(int(p[0]),{})[p[1]]=p[2]
    ts=sorted(S)
    def num(k): return [(t,int(S[t][k])) for t in ts if re.fullmatch(r'\d+',S[t].get(k,''))]
    def delta(k):
        s=num(k);tot=0
        for (a,x),(b,y) in zip(s,s[1:]): tot+= (y-x) if y>=x else 0
        return tot,(s[-1][0]-s[0][0]) if len(s)>1 else 1
    db,T=delta('Duckdb_cdc_batches');da,_=delta('Duckdb_cdc_apply_us');dr,_=delta('Duckdb_cdc_applied')
    med=lambda k: st.median(v for _,v in num(k)) if num(k) else 0
    sp=max((v for _,v in num('Duckdb_cdc_spool_bytes')),default=0)/2**20
    bp=sum(1 for t in ts if S[t].get('Duckdb_cdc_state')=='BACKPRESSURE')
    if db: print(f"{n:22s} {db/T:5.2f} {dr/db:7.0f} {da/1e6/T*100:5.0f} {da/db/1000:7.0f} {med('Duckdb_cdc_last_checkpoint_us')/1000:6.0f} {med('Duckdb_cdc_last_injection_us')/1000:6.0f} {med('Duckdb_cdc_last_commit_us')/1000:5.0f} {sp:7.0f} {bp:4d}")
