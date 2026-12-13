import sys,collections,statistics as st
R,T=sys.argv[1],sys.argv[2]; d={}
for l in open(f"{R}/{T}/positions.txt"):
    k,v,x=l.split(); d[k]=int(x)
t0,t1=d["APPLIED_BEFORE"],d["APPLIED_END"]
rows=[]
for l in open(f"{R}/{T}/io_sampler.txt"):
    x=l.split(); kv=dict(i.split("=") for i in x[1:]); rows.append((int(x[0]),int(kv["tmp_kb"] or 0),int(kv["wr_b"] or 0)))
rows=sorted({r[0]:r for r in rows if r[2]>0}.values())
w=[(b[2]-a[2])/(b[0]-a[0])/2**20 for a,b in zip(rows,rows[1:]) if t0<=b[0]<=t1]
print(T,"| write MB/s mean %.0f | temp dir max %.0f MB"%(st.mean(w),max(r[1] for r in rows if t0<=r[0]<=t1)/1024))
ap={}; D=collections.Counter()
for l in open(f"{R}/{T}/thread_sampler.txt"):
    p=l.split(None,2); t=int(p[0])
    if p[1]=="STATUS" and p[2].startswith("Duckdb_cdc_applied="): ap[t]=int(p[2].strip().split("=")[1])
    if p[1]=="THREAD" and t0<=t<=t1 and "state=D" in p[2]:
        kv=dict(x.split("=",1) for x in p[2].split()); D[kv["comm"]+":"+kv["wchan"]]+=1
ks=sorted(ap); out=[]
for s in range(t0,t1,30):
    a=[ap[k] for k in ks if s<=k<s+30]
    out.append(round((a[-1]-a[0])/30) if len(a)>1 else None)
print(" applied/s per 30 s:",out); print(" blocked-thread samples:",D.most_common(5))
