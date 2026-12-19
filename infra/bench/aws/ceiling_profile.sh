#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ceiling_profile.sh SHAPE WORKSPACE

Profiles the replica's apply ceiling during a stored-backlog drain. The bench
role's drain action fills one backlog with apply held, snapshots the replica
and drains the restored snapshot once per variant and round (the variant order
rotates every round). ceiling_node.py runs on the replica next to it: during
every drain it samples all Duckdb_cdc_* counters, the CPU of every mariadbd
thread, disk writes and the DuckDB file and log sizes once per second, records
perf call graphs in windows that start at fixed fractions of the backlog, and
takes stack snapshots of all threads near the end of the drain. Afterwards the
perf data is folded on the replica, fetched, and ceiling_summary.py writes one
JSON per run and a table.

With LIVE=1 the backlog stays in the source binlog instead of the spool: the
fill runs with CDC stopped on the replica, and every run starts CDC with apply
running, so the reader (limited by duckdb-cdc-reader-max-tps when a variant or
EXTRA_CNF sets it) writes spool groups while the applier works, as on a live
replica. The profiler then starts an episode whenever CDC starts on a new
mariadbd and keeps only the ones that reach the first window.

Environment:
  OUT          step artifact directory; its basename is the drain label, so the
               role's run_*.json land in OUT and the profile in OUT/ceiling
  TX           transactions in the backlog (default: 10000000)
  RUNS         rounds; every variant runs once per round (default: 2)
  THREADS      sysbench threads of the fill (default: 128)
  VARIANTS     space-separated NAME or NAME=option,option with options as in a
               cnf file, e.g. "base t4=duckdb-max-threads=4" (default: base)
  EXTRA_CNF    comma-separated options for the fill and every run
               (default: duckdb-cdc-spool-bytes=34359738368)
  WINDOWS      backlog fractions where the perf windows start (default: 0.1 0.55)
  PERF         1 records perf in the windows, 0 only marks them (default: 1)
  PERF_S PERF_HZ CALLGRAPH   window length in s, sampling rate, dwarf|fp|none
               (default: 20, 99, dwarf)
  STACKS STACK_AT STACK_TOOL   stack snapshots per run, backlog fraction after
               which they start, auto|eu-stack|none (default: 3, 0.85, auto);
               without a working eu-stack, or when one probe snapshot takes longer
               than STACK_MAX_MS (default: 2500), no snapshots are taken
  TABLE_ROWS   rows per table, used as the live row count in LIVE=1 steps
               instead of counting the tables (default: 10000000)
  MIN_BACKLOG  held records that arm the profiler (default: TX/2)
  LIVE         1 keeps the backlog in the source binlog, see above (default: 0)
  FINAL_CHECKPOINT  0 ends every run without the forced duckdb_checkpoint(1), so
               the next session starts from the tables as the apply left them
               (default: 1)
  DRAIN_TIMEOUT_S CHECKPOINT_TIMEOUT_S   limits of one run's drain and final
               checkpoint (default: 900, 600)
  WATCH_MAX_S  the profiler ends by itself after this many seconds (default: 21600)
  REQUIRE_PERF 1 fails before the fill when perf cannot record call graphs of
               mariadbd on the replica (default: 1)
  INSTALL      1 installs perf (linux-tools of the running kernel) and
               elfutils on the replica when missing (default: 1)
  FINALIZE_MAX_S FINALIZE_JOBS FILE_TIMEOUT_S   folding limit in all, parallel
               folds, limit per perf report and per perf script (default: 3600,
               4, and FINALIZE_MAX_S / (2 * ceil(files / FINALIZE_JOBS)) with
               files = windows * RUNS * variants; a larger FILE_TIMEOUT_S is
               refused because the last files could not finish in time)
  DRAIN_ARGS   further arguments for 'stand.sh bench drain'
  STAND_CMD    stand.sh to use (default: the one next to this script)

Exit code: 1 when the drain session failed before any run result was
published, or the profile could not be fetched; 3 when the drain failed after
publishing run results, a drain run has no matching profile or the perf data
could not be folded (the step is then invalid or partial); 0 otherwise.
EOF
}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STAND=${STAND_CMD:-$here/stand.sh}
[ $# -eq 2 ] || { usage >&2; exit 2; }
SHAPE=$1
WS=$2
OUT=${OUT:?OUT is required}
TX=${TX:-10000000}
RUNS=${RUNS:-2}
THREADS=${THREADS:-128}
VARIANTS=${VARIANTS:-base}
EXTRA_CNF=${EXTRA_CNF:-duckdb-cdc-spool-bytes=34359738368}
WINDOWS=${WINDOWS:-0.1 0.55}
PERF=${PERF:-1}
PERF_S=${PERF_S:-20}
PERF_HZ=${PERF_HZ:-99}
CALLGRAPH=${CALLGRAPH:-dwarf}
STACKS=${STACKS:-3}
STACK_AT=${STACK_AT:-0.85}
STACK_TOOL=${STACK_TOOL:-auto}
MIN_BACKLOG=${MIN_BACKLOG:-$((TX / 2))}
REQUIRE_PERF=${REQUIRE_PERF:-1}
INSTALL=${INSTALL:-1}
WATCH_MAX_S=${WATCH_MAX_S:-21600}
LIVE=${LIVE:-0}
FINAL_CHECKPOINT=${FINAL_CHECKPOINT:-1}
DRAIN_TIMEOUT_S=${DRAIN_TIMEOUT_S:-900}
CHECKPOINT_TIMEOUT_S=${CHECKPOINT_TIMEOUT_S:-600}
STACK_MAX_MS=${STACK_MAX_MS:-2500}
TABLE_ROWS=${TABLE_ROWS:-10000000}
FILE_TIMEOUT_S=${FILE_TIMEOUT_S:-}
FINALIZE_MAX_S=${FINALIZE_MAX_S:-3600}
FINALIZE_JOBS=${FINALIZE_JOBS:-4}
DRAIN_ARGS=${DRAIN_ARGS:-}
LABEL=$(basename "$OUT")
NODE_DIR=/srv/cdc-bench/ceiling/$LABEL

for v in "$TX" "$RUNS" "$THREADS" "$PERF" "$PERF_S" "$PERF_HZ" "$STACKS" "$MIN_BACKLOG" "$REQUIRE_PERF" "$INSTALL" "$WATCH_MAX_S" "$FINALIZE_MAX_S" "$FINALIZE_JOBS" "$DRAIN_TIMEOUT_S" "$CHECKPOINT_TIMEOUT_S" "$STACK_MAX_MS" "$TABLE_ROWS"; do
  case $v in '' | *[!0-9]*) echo "not a number: $v" >&2; exit 2 ;; esac
done
case $CALLGRAPH in dwarf | fp | none) ;; *) echo "CALLGRAPH must be dwarf, fp or none: $CALLGRAPH" >&2; exit 2 ;; esac
case $STACK_TOOL in auto | eu-stack | none) ;; *) echo "STACK_TOOL must be auto, eu-stack or none: $STACK_TOOL" >&2; exit 2 ;; esac
case $LIVE in 0 | 1) ;; *) echo "LIVE must be 0 or 1: $LIVE" >&2; exit 2 ;; esac
case $FINAL_CHECKPOINT in 0 | 1) ;; *) echo "FINAL_CHECKPOINT must be 0 or 1: $FINAL_CHECKPOINT" >&2; exit 2 ;; esac
LIVE_RECORDS=0
if [ "$LIVE" -eq 1 ]; then LIVE_RECORDS=$TX; fi
case $LABEL in '' | *[!A-Za-z0-9_.-]*) echo "the basename of OUT is not a usable label: $LABEL" >&2; exit 2 ;; esac

VARIANTS_JSON=$(python3 -I - "$VARIANTS" <<'PY'
import json, re, sys
variants = []
for item in sys.argv[1].split():
    name, _, options = item.partition("=")
    if not re.match(r"^[a-z0-9_]+$", name):
        sys.exit("variant name must be lowercase letters, digits or _: %r" % name)
    cnf = [o for o in options.split(",") if o]
    for option in cnf:
        if not re.match(r"^[a-z0-9-]+=[A-Za-z0-9_.-]+$", option):
            sys.exit("variant %s: option is not name=value: %r" % (name, option))
    variants.append({"name": name, "cnf": ";".join(cnf)})
names = [v["name"] for v in variants]
if not variants or len(set(names)) != len(names):
    sys.exit("VARIANTS must name at least one variant, each once: %r" % names)
print(json.dumps({"bench_drain_variants": variants}))
PY
)
case $EXTRA_CNF in *[!A-Za-z0-9_.=,-]*) echo "EXTRA_CNF holds characters other than name=value pairs and commas: $EXTRA_CNF" >&2; exit 2 ;; esac
DRAIN_CNF=$(printf '%s' "$EXTRA_CNF" | tr ',' ';')
WINDOW_ARG=$(printf '%s' "$WINDOWS" | tr ' ' ',')
[ "$FINALIZE_JOBS" -ge 1 ] || { echo "FINALIZE_JOBS must be at least 1" >&2; exit 2; }
NVARIANTS=$(printf '%s' "$VARIANTS_JSON" | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)["bench_drain_variants"]))')
NWINDOWS=$(printf '%s\n' "$WINDOWS" | wc -w | tr -d ' ')
PERF_FILES=$((NWINDOWS * RUNS * NVARIANTS))
FOLD_BATCHES=$(( (PERF_FILES + FINALIZE_JOBS - 1) / FINALIZE_JOBS ))
[ "$FOLD_BATCHES" -ge 1 ] || FOLD_BATCHES=1
if [ -z "$FILE_TIMEOUT_S" ]; then
  FILE_TIMEOUT_S=$((FINALIZE_MAX_S / (2 * FOLD_BATCHES)))
fi
case $FILE_TIMEOUT_S in '' | *[!0-9]*) echo "not a number: $FILE_TIMEOUT_S" >&2; exit 2 ;; esac
if [ $((2 * FILE_TIMEOUT_S * FOLD_BATCHES)) -gt "$FINALIZE_MAX_S" ]; then
  echo "FILE_TIMEOUT_S=$FILE_TIMEOUT_S: $PERF_FILES perf files in $FOLD_BATCHES round(s) of $FINALIZE_JOBS need up to $((2 * FILE_TIMEOUT_S * FOLD_BATCHES)) s, more than FINALIZE_MAX_S=$FINALIZE_MAX_S" >&2
  exit 2
fi
[ "$FILE_TIMEOUT_S" -ge 60 ] || { echo "FILE_TIMEOUT_S=$FILE_TIMEOUT_S is below 60 s: raise FINALIZE_MAX_S or FINALIZE_JOBS" >&2; exit 2; }

mkdir -p "$OUT/ceiling"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$OUT/ceiling/events.log"; }
node() { "$STAND" "$SHAPE" "$WS" ssh replica "$@"; }
node_script() {
  local f rc
  f=$(mktemp)
  cat > "$f"
  "$STAND" "$SHAPE" "$WS" script replica "$f" && rc=0 || rc=$?
  rm -f "$f"
  return "$rc"
}

WATCHING=0
stop_watcher() {
  [ "$WATCHING" -eq 1 ] || return 0
  WATCHING=0
  node_script <<EOF || log "WARNING: could not stop the profiler on the replica; it ends by itself after ${WATCH_MAX_S}s"
d=$NODE_DIR
sudo -n touch "\$d/stop"
p=\$(sudo -n cat "\$d/watch.pid" 2>/dev/null || true)
running() {
  [ -n "\$p" ] && [ -r "/proc/\$p/stat" ] || return 1
  [ "\$(cut -d' ' -f3 "/proc/\$p/stat")" != Z ] || return 1
  ! sudo -n grep -q 'watcher exits' "\$d/watch.events"
}
i=0
while running && [ "\$i" -lt 180 ]; do sleep 1; i=\$((i + 1)); done
if running; then echo "the profiler did not stop in 180 s: terminating it"; sudo -n kill "\$p"; fi
true
EOF
}
FETCHED=0
FETCH_TRIED=0
fetch_profile() {
  FETCH_TRIED=1
  rm -rf "$OUT/ceiling/node"
  mkdir -p "$OUT/ceiling/node"
  if node "sudo -n tar -C $NODE_DIR -czf - --exclude='*.perf.data' ." > "$OUT/ceiling/node.tgz" && tar -xzf "$OUT/ceiling/node.tgz" -C "$OUT/ceiling/node"; then
    rm -f "$OUT/ceiling/node.tgz"
    FETCHED=1
    return 0
  fi
  return 1
}
finish() {
  local rc=$1
  trap - EXIT INT TERM
  stop_watcher
  if [ "$PROFILING" -eq 1 ] && [ "$FETCH_TRIED" -eq 0 ]; then
    log "ended early (rc $rc): fetching the partial profile from $NODE_DIR"
    fetch_profile || log "WARNING: the partial profile could not be fetched; it stays in $NODE_DIR"
  fi
  exit "$rc"
}
PROFILING=0
trap 'finish $?' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

log "tools on the replica (install=$INSTALL)"
probe=$(node_script <<EOF
set -u
export DEBIAN_FRONTEND=noninteractive
k=\$(uname -r)
find_perf() {
  if sudo -n perf version >/dev/null 2>&1; then echo perf; return; fi
  for p in /usr/lib/linux-tools/\$k/perf /usr/lib/linux-tools-\$k/perf; do
    if [ -x "\$p" ]; then echo "\$p"; return; fi
  done
}
need=""
[ -n "\$(find_perf)" ] || need="linux-tools-\$k linux-tools-common"
command -v eu-stack >/dev/null 2>&1 || need="\$need elfutils"
if [ -n "\$need" ] && [ "$INSTALL" = 1 ]; then
  sudo -n apt-get -o DPkg::Lock::Timeout=900 -qq update </dev/null >/dev/null 2>&1 || echo "apt_update=failed"
  for pkg in \$need; do
    sudo -n apt-get -o DPkg::Lock::Timeout=900 -qq install -y --no-install-recommends "\$pkg" </dev/null >/dev/null 2>&1 || echo "install_failed=\$pkg"
  done
fi
perf_bin=\$(find_perf)
echo "kernel=\$k"
echo "perf_bin=\$perf_bin"
echo "eu_stack=\$(command -v eu-stack || true)"
echo "perf_event_paranoid=\$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null)"
pid=\$(pidof mariadbd | cut -d' ' -f1)
echo "mariadbd_pid=\$pid"
if [ -n "\$perf_bin" ] && [ -n "\$pid" ]; then
  pd=\$(sudo -n mktemp -d /tmp/ceiling-probe.XXXXXX)
  if err=\$(sudo -n "\$perf_bin" record --no-buildid -e cpu-clock -F 99 --call-graph dwarf,16384 -p "\$pid" -o "\$pd/perf.data" -- sleep 2 </dev/null 2>&1 >/dev/null); then
    n=\$(sudo -n "\$perf_bin" report -i "\$pd/perf.data" --stdio --no-inline --sort comm -g none </dev/null 2>/dev/null | grep -c '%')
    echo "perf_probe=ok"
    echo "perf_probe_rows=\$n"
  else
    echo "perf_probe=failed: \$(printf '%s' "\$err" | tr '\n' ' ' | cut -c1-300)"
  fi
  sudo -n rm -rf "\$pd"
else
  echo "perf_probe=failed: no perf binary for kernel \$k or no mariadbd"
fi
stack_tool=none
if command -v eu-stack >/dev/null 2>&1 && [ -n "\$pid" ]; then
  t0=\$(date +%s%N)
  out=\$(sudo -n timeout 120 eu-stack -p "\$pid" </dev/null 2>/dev/null); rc=\$?
  n=\$(printf '%s\n' "\$out" | grep -c '^TID [0-9]*:')
  if [ "\$rc" -eq 0 ] || { [ "\$rc" -eq 1 ] && [ "\$n" -ge 2 ]; }; then r=ok; stack_tool=eu-stack; else r=failed; fi
  [ "\$rc" -eq 0 ] || sudo -n kill -CONT "\$pid" 2>/dev/null || true
  echo "eu_stack_probe=\$r ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))"
fi
echo "stack_tool=\$stack_tool"
EOF
) || { log "FAIL: the tool probe on the replica did not run"; exit 1; }
printf '%s\n' "$probe" > "$OUT/ceiling/tools.txt"
printf '%s\n' "$probe" | sed 's/^/  /'
PERF_BIN=$(printf '%s\n' "$probe" | sed -n 's/^perf_bin=//p' | head -1)
if ! printf '%s\n' "$probe" | grep -q '^perf_probe=ok'; then
  if [ "$PERF" -eq 1 ] && [ "$REQUIRE_PERF" -eq 1 ]; then log "FAIL: perf cannot record mariadbd on the replica (see $OUT/ceiling/tools.txt); REQUIRE_PERF=0 runs without call graphs"; exit 1; fi
  if [ "$PERF" -eq 1 ]; then log "perf is not usable on the replica: the windows are marked, no call graphs are recorded"; PERF=0; fi
fi
PERF_BIN=${PERF_BIN:-perf}
if [ "$STACK_TOOL" != none ] && ! printf '%s\n' "$probe" | grep -q '^stack_tool=eu-stack'; then
  log "eu-stack does not work on the replica: no stack snapshots"
  STACK_TOOL=none
fi
probe_ms=$(printf '%s\n' "$probe" | sed -n 's/^eu_stack_probe=ok ms=\([0-9]*\).*/\1/p' | head -1)
if [ "$STACK_TOOL" != none ] && [ "${probe_ms:-0}" -gt "$STACK_MAX_MS" ]; then
  log "one eu-stack snapshot took ${probe_ms} ms (more than $STACK_MAX_MS): no stack snapshots, they would stall the drain past the run's poll-gap limit"
  STACK_TOOL=none
fi
if [ "$STACK_TOOL" = none ]; then STACKS=0; else STACK_TOOL=eu-stack; fi

log "profiler to $NODE_DIR (windows $WINDOWS, perf=$PERF ${PERF_S}s at ${PERF_HZ} Hz $CALLGRAPH, stacks $STACKS from $STACK_AT with $STACK_TOOL, armed at $MIN_BACKLOG held records)"
payload=$(base64 < "$here/ceiling_node.py" | tr -d '\n')
node_script <<EOF || { log "FAIL: the profiler did not start on the replica"; exit 1; }
set -eu
d=$NODE_DIR
sudo -n rm -rf "\$d"
sudo -n mkdir -p "\$d"
printf '%s' '$payload' | base64 -d | sudo -n tee "\$d/ceiling_node.py" >/dev/null
sudo -n bash -c "cd \$d && setsid timeout -k 60 $WATCH_MAX_S python3 ceiling_node.py watch --out \$d --min-backlog $MIN_BACKLOG --windows $WINDOW_ARG --perf $PERF --perf-s $PERF_S --perf-hz $PERF_HZ --perf-bin $PERF_BIN --callgraph $CALLGRAPH --stacks $STACKS --stack-at $STACK_AT --stack-tool $STACK_TOOL --live-records $LIVE_RECORDS --table-rows $TABLE_ROWS --episode-max $DRAIN_TIMEOUT_S > \$d/watch.log 2>&1 < /dev/null & echo \\\$! > \$d/watch.pid"
i=0
while [ "\$i" -lt 30 ] && ! sudo -n grep -q watching "\$d/watch.events" 2>/dev/null; do sleep 1; i=\$((i + 1)); done
if ! sudo -n grep -q watching "\$d/watch.events" 2>/dev/null; then sudo -n cat "\$d/watch.log"; exit 1; fi
EOF
WATCHING=1
PROFILING=1

log "drain session $LABEL: $TX transactions, $RUNS round(s), variants: $VARIANTS; fill and runs with: ${DRAIN_CNF:-nothing}; backlog in the $([ "$LIVE" -eq 1 ] && echo source binlog || echo spool); final checkpoint $FINAL_CHECKPOINT"
FROM_SOURCE=false
if [ "$LIVE" -eq 1 ]; then FROM_SOURCE=true; fi
FINAL=true
if [ "$FINAL_CHECKPOINT" -eq 0 ]; then FINAL=false; fi
drain_rc=0
read -r -a drain_extra <<< "$DRAIN_ARGS"
"$STAND" "$SHAPE" "$WS" bench drain -e "bench_drain_label=$LABEL" -e "bench_drain_tx=$TX" -e "bench_drain_runs=$RUNS" \
  -e "bench_drain_threads=$THREADS" -e "bench_drain_extra_cnf=$DRAIN_CNF" -e "$VARIANTS_JSON" -e "bench_drain_from_source=$FROM_SOURCE" \
  -e "bench_drain_final_checkpoint=$FINAL" -e "bench_drain_timeout=$DRAIN_TIMEOUT_S" -e "bench_drain_checkpoint_timeout=$CHECKPOINT_TIMEOUT_S" --skip-tags collect \
  ${drain_extra[@]+"${drain_extra[@]}"} || drain_rc=$?
log "drain session ended rc=$drain_rc"
stop_watcher

folded=1
if [ "$PERF" -eq 1 ]; then
  log "folding the perf data on the replica: up to $PERF_FILES files, $FINALIZE_JOBS at a time, ${FILE_TIMEOUT_S}s per perf command, ${FINALIZE_MAX_S}s in all"
  node_script <<EOF || { folded=0; log "WARNING: folding the perf data failed; the samples and stack snapshots are still fetched, the raw perf data stays in $NODE_DIR"; }
sudo -n bash -c "cd $NODE_DIR && timeout $FINALIZE_MAX_S python3 ceiling_node.py finalize --out $NODE_DIR --file-timeout $FILE_TIMEOUT_S --jobs $FINALIZE_JOBS --perf-bin $PERF_BIN"
EOF
fi

log "fetching the profile"
if fetch_profile; then
  if [ "$folded" -eq 1 ]; then
    node "sudo -n rm -rf $NODE_DIR" || log "WARNING: could not remove $NODE_DIR on the replica"
  fi
else
  log "FAIL: could not fetch $NODE_DIR from the replica; it is left there"
fi

sum_rc=0
if [ "$FETCHED" -eq 1 ]; then
  python3 -I "$here/ceiling_summary.py" "$OUT" > "$OUT/ceiling/summary.md" || sum_rc=$?
  cat "$OUT/ceiling/summary.md"
fi
if [ "$drain_rc" -ne 0 ]; then
  if ls "$OUT"/run_*.json > /dev/null 2>&1; then log "the drain session failed (rc $drain_rc) after it published run results: the step is invalid"; finish 3; fi
  log "the drain session failed (rc $drain_rc) without run results"
  finish 1
fi
if [ "$FETCHED" -ne 1 ]; then finish 1; fi
if [ "$sum_rc" -ne 0 ]; then log "summary rc=$sum_rc: a drain run has no matching profile"; finish 3; fi
if [ "$folded" -ne 1 ]; then log "the perf data was not folded: the step has no call graphs"; finish 3; fi
finish 0
