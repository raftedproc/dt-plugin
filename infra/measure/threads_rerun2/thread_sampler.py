import os, sys, time, subprocess
secs = int(sys.argv[1]); out = open(sys.argv[2], "a")
pid = subprocess.check_output(["pgrep", "-x", "mariadbd"]).split()[0].decode()
prev = {}
end = time.time() + secs
while time.time() < end:
    t = int(time.time())
    try:
        st = subprocess.run(["mariadb", "-N", "-e", "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'"], capture_output=True, text=True, timeout=10).stdout
        keep = ("committer_phase", "flushes", "applied", "pending_records", "checkpoint")
        for l in st.splitlines():
            k = l.split("\t")[0].lower()
            if any(w in k for w in keep):
                out.write(f"{t} STATUS {l.replace(chr(9), '=')}\n")
    except Exception as e:
        out.write(f"{t} STATUS_ERR {e}\n")
    for tid in os.listdir(f"/proc/{pid}/task"):
        base = f"/proc/{pid}/task/{tid}"
        try:
            comm = open(base + "/comm").read().strip()
            state = open(base + "/stat").read().rsplit(")", 1)[1].split()[0]
            io = dict(x.split(": ") for x in open(base + "/io").read().splitlines())
            wb = int(io["write_bytes"]); rb = int(io["read_bytes"])
            try: wch = open(base + "/wchan").read().strip()
            except Exception: wch = "-"
        except Exception:
            continue
        dw = wb - prev.get(tid, (wb, rb))[0]; dr = rb - prev.get(tid, (wb, rb))[1]
        prev[tid] = (wb, rb)
        if state == "D" or dw > 1048576 or dr > 1048576:
            out.write(f"{t} THREAD tid={tid} comm={comm} state={state} wchan={wch} dwrite_MB={dw/1048576:.1f} dread_MB={dr/1048576:.1f}\n")
    out.flush()
    time.sleep(5)
