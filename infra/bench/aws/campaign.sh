#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)

usage() {
  cat <<'USAGE'
Usage: bench/aws/campaign.sh STAND PHASE [options]

STAND   s2 (arm-article) | s3 (fast-x86) | local (dry run against the docker stand)

Phases (each is recorded in the state file and skipped when done; use --redo to run it again)
  preflight          control machine, AWS credentials, key pair, capacity offerings, vCPU quota, metrics script
  up                 terraform apply, inventory, ssh and cloud-init wait, power-off backstop, detached watchdog
  provision          site.yml: OS, MariaDB, pair, fixture, snapshot, CDC, ProxySQL
  metrics            install and check the metrics stack
  run [--only ID] [--from ID] [--to ID] [--skip ID,ID]   the experiment steps of the stand, with gate, marks, export and validation
  down               destroy and verify through terraform state and the AWS instance list
  all                preflight, up, provision, metrics, run, down; teardown is attempted on any exit
  status             one-screen progress: phase, last result, ETA, instances, cost, alarms (reads files, one cheap AWS call)
  steps              list the steps with their recorded state
  estimate           minutes and cost of the whole stand campaign from the steps file
  doctor [--fix]     diagnose a stuck stand; --fix runs heal and clears a dead lock
  heal               stop leftover load and restore CDC hold and pacing
  stop               ask a running campaign to end at the next step boundary and keep the stand (grace period)
  reset ID           forget the recorded state of a phase or step so it runs again
  archive            set the recorded phases and steps of the workspace aside (the stand itself is not touched)
  adopt              claim a state file written by an older campaign.sh, which does not name its campaign

  start PHASE [options]   run a phase detached in tmux or screen (session cdcb-STAND), under caffeinate when present
  attach                  attach to that session

How a phase ends while a stand is up (up, provision, metrics, run, all):
  run with no step left to do, and all on success: the stand is destroyed and the state archived
  anything else (a finished up, provision or metrics, a run limited by --to or --only, any failure or stop):
  the stand lives FAIL_GRACE_MIN more minutes (180), then the watchdog destroys it; the next phase
  restores the full lifetime, and campaign/attention names the command to continue with
  --keep: no teardown and no grace period, the stand keeps its full MAX_HOURS lifetime

The state belongs to one campaign: campaigns that share a workspace (s2, s2f, s2q, ...) refuse to continue
each other's state; finish or 'down' the other one, or 'archive' its state.

On macOS without AWS variables in the environment every aws and terraform call runs under a zsh login shell
(CDC_BENCH_LOGIN_SHELL=none disables it).
USAGE
}

[ $# -ge 2 ] || { usage >&2; exit 2; }
. "$HERE/login_env.sh"
[ "$2" = start ] || [ "$2" = attach ] || relogin "$HERE/campaign.sh" "$@"
STAND=$1
PHASE=$2
shift 2
REST=("$@")

die() { printf 'campaign: %s\n' "$*" >&2; exit 1; }
epoch() { date +%s; }
now() { date -u +%FT%TZ; }

CONF=$HERE/campaign/$STAND.conf
[ -f "$CONF" ] || die "unknown stand $STAND (no $CONF)"
# shellcheck disable=SC1090
. "$CONF"
EST_up=${EST_up:-10}
EST_provision=${EST_provision:-240}
EST_metrics=${EST_metrics:-15}
EST_down=${EST_down:-10}
FAIL_GRACE_MIN=${FAIL_GRACE_MIN:-180}
STEP_OVERHEAD_MIN=${STEP_OVERHEAD_MIN:-6}
GATE_LOAD_WAIT=${GATE_LOAD_WAIT:-1200}
GATE_BACKLOG_WAIT=${GATE_BACKLOG_WAIT:-3600}
PEAK_WITH=${PEAK_WITH:-}
UP_TYPES=${UP_TYPES:-}
UP_VOLUMES=${UP_VOLUMES:-}
PROVISION_ARGS=${PROVISION_ARGS:-}
FIXTURE_FAST=${FIXTURE_FAST:-1}
PLAN_WITH=${PLAN_WITH:-$UP_TYPES}
for v in $UP_VOLUMES; do PLAN_WITH="$PLAN_WITH volume:$v"; done
export PLAN_WITH
PROXY=${PROXY:-false}
export CDC_BENCH_MAX_HOURS=$MAX_HOURS CDC_BENCH_PLAN_PROXY=$PROXY
STEPS_FILE=${CAMPAIGN_STEPS_FILE:-$HERE/campaign/$STAND.steps}
STAND_CMD=${CAMPAIGN_STAND_CMD:-${STAND_CMD:-$HERE/stand.sh}}
METRICS_CMD=${CAMPAIGN_METRICS_CMD:-${METRICS_CMD:-$HERE/metrics.sh}}

GATE_POLL_S=${GATE_POLL_S:-20}
STATE_DIR=${CDC_BENCH_STATE_ROOT:-$ROOT/local/artifacts/aws}/$WS
CDIR=$STATE_DIR/campaign
STATE=$CDIR/state.tsv
STATUS=$CDIR/status.txt
EVENTS=$CDIR/events.log
LOGS=$CDIR/logs
VALID=$CDIR/validity
LOCK=$CDIR/lock
INVENTORY=${CDC_BENCH_INVENTORY_DIR:-$ROOT/ansible/inventories/aws}/$WS.yml
case $PHASE in
  estimate | steps) ;;
  *)
    mkdir -p "$CDIR" "$LOGS" "$VALID"
    touch "$STATE" "$EVENTS"
    ;;
esac

CURRENT=
CURRENT_START=
ONLY=
FROM=
SKIP=
REDO=0
FIX=0
KEEP=0
FORCE_ACCEPT_DRIFT=0
ARG=
TO=
ENDING=none
UP_DONE_BEFORE=0
CHILD_PID=

stand() { "$STAND_CMD" "$SHAPE" "$WS" "$@"; }
metrics() { CDC_BENCH_INVENTORY=$INVENTORY "$METRICS_CMD" "$SHAPE" "$WS" "$@"; }
metrics_prefix() { printf '%q ' env "CDC_BENCH_INVENTORY=$INVENTORY" "$METRICS_CMD" "$SHAPE" "$WS"; }
alive() { [ -f "$LOCK/pid" ] && kill -0 "$(cat "$LOCK/pid")" 2>/dev/null; }
watchdog_runs() {
  local p line
  p=$(cat "$STATE_DIR/watchdog.pid" 2>/dev/null) || return 1
  case $p in '' | *[!0-9]*) return 1 ;; esac
  line=$(ps -ww -o command= -p "$p" 2>/dev/null) || return 1
  case $line in *" $SHAPE $WS watchdog"*) return 0 ;; esac
  return 1
}
log() { printf '%s %s\n' "$(now)" "$*" | tee -a "$EVENTS" >&2; }

state_line() { grep -s -m1 "^$1	" "$STATE" || true; }
state_field() { state_line "$1" | cut -f"$2"; }
state_status() { state_field "$1" 2; }
state_attempts() { local a; a=$(state_field "$1" 6); echo "${a:-0}"; }
state_put() {
  local key=$1 status=$2 start=$3 end=$4 rc=$5 attempts=$6 note=$7 tmp="$STATE.tmp.$$"
  { grep -v "^$key	" "$STATE" || true; printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$key" "$status" "$start" "$end" "$rc" "$attempts" "$note"; } > "$tmp"
  mv "$tmp" "$STATE"
}

tree_pids() {
  local pid=$1 child
  printf '%s\n' "$pid"
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do tree_pids "$child"; done
}

kill_tree() {
  local pid=$1 child
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do kill_tree "$child"; done
  kill "$pid" 2>/dev/null || true
}

any_alive() {
  local p
  for p in "$@"; do kill -0 "$p" 2>/dev/null && return 0; done
  return 1
}

stop_child() {
  local pid=${CHILD_PID:-} waited=0 pids p
  [ -n "$pid" ] || return 0
  log "stopping the running job (pid $pid) before anything else"
  pids=$(tree_pids "$pid")
  # shellcheck disable=SC2086
  for p in $pids; do kill "$p" 2>/dev/null || true; done
  # shellcheck disable=SC2086
  while any_alive $pids && [ "$waited" -lt 180 ]; do sleep 2; waited=$((waited + 2)); done
  # shellcheck disable=SC2086
  if any_alive $pids; then
    log "the job did not stop in 180 s; terminating it"
    for p in $pids; do kill -9 "$p" 2>/dev/null || true; done
  fi
  wait "$pid" 2>/dev/null || true
  CHILD_PID=
}

RT_RC=0
run_timeout() {
  local secs=$1 pid waited=0 rc=0
  shift
  ( trap '' HUP; "$@" ) &
  pid=$!
  CHILD_PID=$pid
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$secs" ]; then
      kill_tree "$pid"
      wait "$pid" 2>/dev/null || true
      CHILD_PID=
      RT_RC=124
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  wait "$pid" || rc=$?
  CHILD_PID=
  RT_RC=$rc
  return 0
}

timed_stand() {
  local secs=$1
  shift
  run_timeout "$secs" "$STAND_CMD" "$SHAPE" "$WS" "$@"
  return "$RT_RC"
}

lock_take() {
  if ! mkdir "$LOCK" 2>/dev/null; then
    local owner
    owner=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then die "another campaign process (pid $owner) holds $LOCK"; fi
    log "removing the stale lock of dead pid ${owner:-unknown}"
    rm -rf "$LOCK"
    mkdir "$LOCK"
  fi
  echo "$$" > "$LOCK/pid"
}
lock_free() { rm -rf "$LOCK"; }

hourly_cost() {
  stand types 2>/dev/null | python3 -I -c '
import sys
prices = {}
for line in open(sys.argv[1]):
    k, v = line.split()
    prices[k] = float(v)
total = 0.0
for line in sys.stdin:
    node, typ, size, iops, tp = line.split()
    if typ not in prices:
        print("unknown")
        sys.exit(0)
    total += prices[typ]
    total += (int(size) * 0.08 + max(int(iops) - 3000, 0) * 0.005 + max(int(tp) - 125, 0) * 0.04) / 730.0
print("%.2f" % total)
' "$HERE/prices.tsv" 2>/dev/null || echo unknown
}

steps_list() {
  [ -f "$STEPS_FILE" ] || return 0
  grep -v '^[[:space:]]*$' "$STEPS_FILE"
}

overhead_of() { if [ "$1" = none ]; then echo 0; else echo "$STEP_OVERHEAD_MIN"; fi; }

pending_eta_min() {
  local total=0 est id key
  for key in up provision metrics down; do
    if [ "$(state_status "phase:$key")" != "done" ]; then
      est=$(eval "echo \${EST_$key:-0}")
      total=$((total + est))
    fi
  done
  while IFS='|' read -r id est _ gk _; do
    [ -n "$id" ] || continue
    if [ "$(state_status "step:$id")" != "done" ] && [ "$(state_status "step:$id")" != skipped ]; then total=$((total + est + $(overhead_of "$gk"))); fi
  done < <(steps_list)
  echo "$total"
}

counts_steps() {
  local done_n=0 total=0 id st
  while IFS='|' read -r id _; do
    [ -n "$id" ] || continue
    total=$((total + 1))
    st=$(state_status "step:$id")
    if [ "$st" = "done" ] || [ "$st" = skipped ]; then done_n=$((done_n + 1)); fi
  done < <(steps_list)
  echo "$done_n/$total"
}

write_status() {
  local last up_at age hourly acc eta alarm="" running
  if [ -n "${CURRENT:-}" ]; then running="$CURRENT since ${CURRENT_START:-}"
  elif alive; then running=$(awk -F'\t' '$2=="running"{printf "%s since %s", $1, $3; exit}' "$STATE"); running=${running:-between steps}
  else running=idle; fi
  last=$(sort -t"$(printf '\t')" -k4,4 "$STATE" | awk -F'\t' '$4 != "" {l=$0} END{print l}')
  up_at=$(sed -n 's/^UP_AT=//p' "$STATE_DIR/stand.env" 2>/dev/null | head -1 || true)
  age=n/a; acc=n/a
  if [ -n "$up_at" ]; then age=$(( ($(epoch) - up_at) / 60 )); fi
  hourly=$(hourly_cost)
  if [ -n "$up_at" ] && [ "$hourly" != unknown ]; then acc=$(python3 -I -c 'import sys; print("%.2f" % (float(sys.argv[1]) * int(sys.argv[2]) / 60.0))' "$hourly" "$age"); fi
  eta=$(pending_eta_min)
  [ -f "$STATE_DIR/watchdog-alarm" ] && alarm="watchdog: $(cat "$STATE_DIR/watchdog-alarm")"
  [ -f "$STATE_DIR/unarmed-alarm" ] && alarm="${alarm:+$alarm; }node power-off timers: $(cat "$STATE_DIR/unarmed-alarm")"
  [ -f "$STATE_DIR/destroyed-by-watchdog" ] && alarm="${alarm:+$alarm; }stand was destroyed by the watchdog"
  [ -f "$CDIR/attention" ] && alarm="${alarm:+$alarm; }$(cat "$CDIR/attention")"
  {
    echo "updated=$(now)"
    echo "stand=$STAND shape=$SHAPE workspace=$WS"
    echo "running=$running"
    echo "last_result=$(printf '%s' "$last" | awk -F'\t' '{print $1 " " $2 " rc=" $5 " " $7}')"
    echo "steps=$(counts_steps)"
    echo "failed_or_invalid=$(awk -F'\t' '$2=="failed"||$2=="invalid"{printf "%s ", $1}' "$STATE")"
    echo "eta_min=$eta"
    echo "stand_age_min=$age"
    echo "hourly_usd=$hourly accumulated_usd=$acc"
    echo "alarms=${alarm:-none}"
  } > "$STATUS.tmp"
  mv "$STATUS.tmp" "$STATUS"
}

begin() {
  CURRENT=$1
  CURRENT_START=$(now)
  write_status
}

pv() { sed -n "s/^$2=//p" "$1" | head -1; }

probe_roles() {
  local role
  for role in source replica client proxy; do
    if [ -n "$(inventory_host "$role")" ]; then
      stand script "$role" "$HERE/node_probe.sh" > "$1.$role" 2>>"$1.err" || { echo "probe of $role failed" >&2; return 1; }
    fi
  done
}

inventory_host() {
  if [ -n "${CAMPAIGN_ROLES:-}" ]; then
    case " $CAMPAIGN_ROLES " in *" $1 "*) echo "$1"; return ;; esac
    return
  fi
  ( cd "$ROOT/ansible" && ansible-inventory -i "$INVENTORY" --list 2>/dev/null ) | python3 -I -c '
import json, sys
data = json.load(sys.stdin)
hosts = data.get(sys.argv[1], {}).get("hosts", [])
print(hosts[0] if hosts else "")
' "$1"
}

role_map() {
  if [ -n "${CAMPAIGN_NODE_MAP:-}" ]; then echo "$CAMPAIGN_NODE_MAP"; return; fi
  ( cd "$ROOT/ansible" && ansible-inventory -i "$INVENTORY" --list ) | python3 -I -c '
import json, sys
data = json.load(sys.stdin)
out = []
for role in ("source", "replica", "client", "proxy"):
    for host in data.get(role, {}).get("hosts", []):
        out.append("%s=%s" % (host, role))
print(",".join(out))
'
}

gate() {
  local id=$1 est=$2 out=$3 prefix="$LOGS/gate-$1" role placement fails=0 waited=0 n mx
  : > "$out"
  log "gate $id"
  stand credcheck $((est + ${TEARDOWN_MIN:-20} + 30)) >> "$out" 2>&1 || { echo "GATE FAIL: credentials" | tee -a "$out" >&2; return 1; }
  if [ "$(stand status | sed -n 's/^PLACEMENT_OK=//p')" != 1 ]; then echo "GATE FAIL: ProxySQL placement not provisioned" | tee -a "$out" >&2; return 1; fi
  rm -f "$prefix".*
  probe_roles "$prefix" || { echo "GATE FAIL: a node did not answer over ssh" | tee -a "$out" >&2; return 1; }
  placement=$(stand status | sed -n 's/^PLACEMENT=//p')
  for role in source replica client proxy; do
    [ -f "$prefix.$role" ] || continue
    case $role in
      source | replica) [ "$(pv "$prefix.$role" mariadb)" = active ] || { echo "GATE FAIL: mariadb is not active on $role" | tee -a "$out" >&2; fails=1; } ;;
    esac
    n=$(pv "$prefix.$role" root_free_pct); [ "${n:-0}" -ge "${GATE_MIN_ROOT_FREE:-20}" ] || { echo "GATE FAIL: root disk of $role has ${n:-?}% free" | tee -a "$out" >&2; fails=1; }
    n=$(pv "$prefix.$role" data_free_pct); [ -z "$n" ] || [ "$n" -ge "${GATE_MIN_DATA_FREE:-25}" ] || { echo "GATE FAIL: data disk of $role has $n% free" | tee -a "$out" >&2; fails=1; }
    n=$(pv "$prefix.$role" sysbench); [ "${n:-0}" = 0 ] || { echo "GATE FAIL: sysbench still runs on $role" | tee -a "$out" >&2; fails=1; }
    n=$(pv "$prefix.$role" apt_lock); [ "$n" != held ] || { echo "GATE FAIL: dpkg lock is held on $role" | tee -a "$out" >&2; fails=1; }
    n=$(pv "$prefix.$role" chrony_offset_ms)
    if [ -n "$n" ] && ! awk -v v="$n" 'BEGIN{exit !((v<0?-v:v) <= 50)}'; then echo "GATE FAIL: clock offset on $role is $n ms" | tee -a "$out" >&2; fails=1; fi
    echo "node $role: arch=$(pv "$prefix.$role" arch) type=$(pv "$prefix.$role" instance_type) load1=$(pv "$prefix.$role" load1)" >> "$out"
  done
  case $placement in
    source) mx=source ;; dedicated) mx=proxy ;; *) mx=client ;;
  esac
  if [ -f "$prefix.$mx" ] && [ "$(pv "$prefix.$mx" proxysql)" != active ]; then echo "GATE FAIL: ProxySQL is not active on $mx (placement $placement)" | tee -a "$out" >&2; fails=1; fi
  if [ -f "$prefix.replica" ]; then
    [ "$(pv "$prefix.replica" var_duckdb_cdc_apply_hold)" != ON ] || { echo "GATE FAIL: duckdb_cdc_apply_hold is ON" | tee -a "$out" >&2; fails=1; }
    n=$(pv "$prefix.replica" var_duckdb_cdc_reader_max_tps); [ -z "$n" ] || [ "$n" = 0 ] || { echo "GATE FAIL: reader_max_tps is $n" | tee -a "$out" >&2; fails=1; }
  fi
  [ "$fails" -eq 0 ] || return 1
  if [ -f "$prefix.replica" ]; then
    waited=0
    n=$(pv "$prefix.replica" status_duckdb_cdc_backlog_records)
    case $n in *[!0-9]*) echo "GATE FAIL: the replica reports '$n' as its CDC backlog" | tee -a "$out" >&2; return 1 ;; esac
    while [ -n "$n" ] && [ "$n" -gt 1000 ]; do
      if [ "$waited" -ge "$GATE_BACKLOG_WAIT" ]; then echo "GATE FAIL: CDC backlog is still $n after $waited s" | tee -a "$out" >&2; return 1; fi
      echo "waiting for the CDC backlog ($n records)" >> "$out"
      sleep "$GATE_POLL_S"
      waited=$((waited + GATE_POLL_S))
      if ! stand script replica "$HERE/node_probe.sh" > "$prefix.replica" 2>>"$prefix.err"; then
        echo "GATE FAIL: the replica stopped answering while its CDC backlog ($n records) was draining" | tee -a "$out" >&2
        return 1
      fi
      n=$(pv "$prefix.replica" status_duckdb_cdc_backlog_records)
      case $n in
        '' | *[!0-9]*) echo "GATE FAIL: the replica no longer reports its CDC backlog (got '$n'): the wait cannot be judged" | tee -a "$out" >&2; return 1 ;;
      esac
    done
  fi
  waited=0
  for role in source replica; do
    [ -f "$prefix.$role" ] || continue
    n=$(pv "$prefix.$role" load1)
    while [ -n "$n" ] && ! awk -v v="$n" -v m="${GATE_MAX_LOAD:-1.5}" 'BEGIN{exit !(v < m)}'; do
      if [ "$waited" -ge "$GATE_LOAD_WAIT" ]; then echo "GATE FAIL: load average on $role stays at $n" | tee -a "$out" >&2; return 1; fi
      sleep "$GATE_POLL_S"
      waited=$((waited + GATE_POLL_S))
      if ! stand script "$role" "$HERE/node_probe.sh" > "$prefix.$role" 2>>"$prefix.err"; then
        echo "GATE FAIL: $role stopped answering while the gate waited for its load average ($n) to fall" | tee -a "$out" >&2
        return 1
      fi
      n=$(pv "$prefix.$role" load1)
      if [ -z "$n" ]; then echo "GATE FAIL: $role no longer reports its load average: the wait cannot be judged" | tee -a "$out" >&2; return 1; fi
    done
  done
  if [ "${CAMPAIGN_NO_METRICS:-0}" != 1 ]; then
    [ -x "$METRICS_CMD" ] || { echo "GATE FAIL: $METRICS_CMD is missing (CAMPAIGN_NO_METRICS=1 only for a run without metrics)" | tee -a "$out" >&2; return 1; }
    metrics check >> "$out" 2>&1 || { echo "GATE FAIL: metrics check" | tee -a "$out" >&2; return 1; }
  fi
  check_counts "$out" "$GATE_BACKLOG_WAIT" || return 1
  echo "GATE PASS" >> "$out"
}

check_counts() {
  local out=$1 wait_backlog=$2 tol=${FIXTURE_TOL_PCT:-1} waited=0 n t pre="$LOGS/counts"
  [ "$FORCE_ACCEPT_DRIFT" -eq 1 ] && tol=100
  stand script source "$HERE/node_counts.sh" > "$pre.source" 2>>"$pre.err" || { echo "GATE FAIL: counting rows on the source failed" | tee -a "$out" >&2; return 1; }
  [ -s "$pre.source" ] || { echo "GATE FAIL: no sbtest tables on the source" | tee -a "$out" >&2; return 1; }
  n=$(grep -c . "$pre.source")
  [ "$n" -eq "$TABLES" ] || { echo "GATE FAIL: $n tables on the source, expected $TABLES" | tee -a "$out" >&2; return 1; }
  while IFS='=' read -r t n; do
    awk -v c="$n" -v e="$TABLE_SIZE" -v tol="$tol" 'BEGIN{d=(c-e)/e*100; if (d<0) d=-d; exit !(d <= tol)}' \
      || { echo "GATE FAIL: $t has $n rows, fixture is $TABLE_SIZE (tolerance $tol%)" | tee -a "$out" >&2; return 1; }
  done < "$pre.source"
  if [ -n "$(inventory_host replica)" ]; then
    while :; do
      stand script replica "$HERE/node_counts.sh" > "$pre.replica" 2>>"$pre.err" || { echo "GATE FAIL: counting rows on the replica failed" | tee -a "$out" >&2; return 1; }
      if diff -q "$pre.source" "$pre.replica" >/dev/null; then break; fi
      [ "$wait_backlog" -gt 0 ] && [ "$waited" -lt "$wait_backlog" ] || { echo "GATE FAIL: replica row counts differ from the source" | tee -a "$out" >&2; diff "$pre.source" "$pre.replica" | tee -a "$out" >&2 || true; return 1; }
      sleep "$GATE_POLL_S"
      waited=$((waited + GATE_POLL_S))
      stand script source "$HERE/node_counts.sh" > "$pre.source" 2>>"$pre.err" || { echo "GATE FAIL: counting rows on the source failed while the replica caught up" | tee -a "$out" >&2; return 1; }
    done
  fi
}

heal() {
  local role
  log "heal: stopping leftover load and restoring CDC hold and pacing"
  for role in client source replica; do
    [ -n "$(inventory_host "$role")" ] || continue
    stand ssh "$role" "sudo -n pkill -x sysbench; true" || true
  done
  if [ -n "$(inventory_host replica)" ]; then
    stand script replica "$HERE/node_drain_heal.sh" >> "$LOGS/heal.log" 2>&1 || true
    stand ssh replica "sudo -n mariadb -e \"SET GLOBAL duckdb_cdc_enabled=ON\"; sudo -n mariadb -e \"SET GLOBAL duckdb_cdc_apply_hold=OFF\"; sudo -n mariadb -e \"SET GLOBAL duckdb_cdc_reader_max_tps=0\"; true" || true
  fi
}

step_timeout_s() { echo $(( ($1 * ${STEP_TIMEOUT_FACTOR:-2} + 15) * 60 )); }

run_one_attempt() {
  local id=$1 est=$2 gatekind=$3 valid=$4 cmd=$5 attempt=$6 label=$7 logf=$8
  local partial_rc t0 t1 rc=0 vrc=0 countsbad=0 verdict window metrics_csv bdir real tmo='' kv
  bdir=$STATE_DIR/bench/$label
  for kv in $(echo "$valid" | tr ',' ' '); do
    case $kv in timeout=*) tmo=${kv#timeout=} ;; esac
  done
  if [ "$gatekind" != none ]; then
    gate "$id" "$est" "$logf.gate" || { heal; gate "$id" "$est" "$logf.gate" || return 30; }
  fi
  if [ "$gatekind" != none ] && [ "${CAMPAIGN_NO_METRICS:-0}" != 1 ]; then metrics mark "$label" start >> "$logf" 2>&1 || return 31; fi
  t0=$(epoch)
  real=${cmd//\{label\}/$label}
  real=${real//\{stand\}/$(printf '%q ' "$STAND_CMD" "$SHAPE" "$WS")}
  real=${real//\{metrics\}/$(metrics_prefix)}
  real=${real//\{stand_cmd\}/$(printf '%q' "$STAND_CMD")}
  real=${real//\{shape\}/$SHAPE}
  real=${real//\{ws\}/$WS}
  real=${real//\{out\}/$(printf '%q' "$bdir")}
  if [ "${CAMPAIGN_FAIL_AT:-}" = "$id" ] && [ -z "${HOOK_FAIL_FIRED:-}" ]; then HOOK_FAIL_FIRED=1; real=false; fi
  log "step $id attempt $attempt: $real"
  if [ -n "$tmo" ]; then run_timeout $((tmo * 60)) bash -c "$real" < /dev/null >> "$logf" 2>&1
  else run_timeout "$(step_timeout_s "$est")" bash -c "$real" < /dev/null >> "$logf" 2>&1; fi
  rc=$RT_RC
  t1=$(epoch)
  if [ "$gatekind" != none ] && [ "${CAMPAIGN_NO_METRICS:-0}" != 1 ]; then
    metrics mark "$label" end >> "$logf" 2>&1 || return 31
    metrics export --server-only >> "$logf" 2>&1 || return 32
    metrics report "$label" >> "$logf" 2>&1 || return 32
  fi
  case $cmd in *"{stand} bench "*) partial_rc=none ;; *) partial_rc=3 ;; esac
  if [ "$rc" -ne 0 ] && [ "$rc" != "$partial_rc" ]; then
    log "step $id attempt $attempt failed rc=$rc (log $logf)"
    heal
    return 40
  fi
  if [ "$gatekind" = none ]; then
    echo none > "$logf.verdict"
    return 0
  fi
  if [ "$gatekind" != none ]; then
    check_counts "$logf.post" "${DRAIN_WAIT_S:-1800}" || { echo "post-run data verification failed" >> "$logf"; rc=3; countsbad=1; }
  fi
  window=$((t1 - t0))
  metrics_csv=$STATE_DIR/metrics/reports/$label.csv
  local rate=0 minpct=97 maxsteal=2 maxcli=85 reqm=1 reqruns=0 reqfiles='' dirprefix='' canary=0
  for kv in $(echo "$valid" | tr ',' ' '); do
    case $kv in
      rate=*) rate=${kv#rate=} ;; minpct=*) minpct=${kv#minpct=} ;; steal=*) maxsteal=${kv#steal=} ;;
      client=*) maxcli=${kv#client=} ;; metrics=*) reqm=${kv#metrics=} ;; files=*) reqfiles=${kv#files=} ;; siblings=1) dirprefix=$bdir- ;; canary=1) canary=1 ;;
    esac
  done
  if [ "${CAMPAIGN_NO_METRICS:-0}" = 1 ]; then reqm=0; fi
  if [ "$gatekind" = run ]; then reqruns=1; fi
  python3 -I "$HERE/validate_run.py" --label "$label" --dir "$bdir" --metrics-csv "$metrics_csv" --roles "$(role_map)" \
    --window-sec "$window" --rate "$rate" --min-tps-pct "$minpct" --max-steal "$maxsteal" --max-client-cpu "$maxcli" \
    --require-metrics "$reqm" --require-runs "$reqruns" --require-files "$reqfiles" --dir-prefix "$dirprefix" --canary "$canary" --out "$VALID/$label.json" >> "$logf" 2>&1 || vrc=$?
  verdict=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["verdict"])' "$VALID/$label.json" 2>/dev/null || echo invalid)
  if [ "$countsbad" -eq 1 ] || { [ "$rc" -eq 3 ] && [ "$vrc" -eq 0 ] && [ "$verdict" != ceiling ] && [ "$verdict" != not_flat ]; }; then vrc=10; fi
  if [ "${CAMPAIGN_FORCE_INVALID:-}" = "$id" ] && [ -z "${HOOK_INVALID_FIRED:-}" ]; then HOOK_INVALID_FIRED=1; vrc=10; fi
  [ "$vrc" -eq 0 ] || verdict=invalid
  echo "$verdict" > "$logf.verdict"
  [ "$verdict" = invalid ] && return 10
  return 0
}

run_step() {
  local id=$1 est=$2 retry=$3 gatekind=$4 valid=$5 cmd=$6 attempt label logf rc start max
  start=$(now)
  attempt=$(state_attempts "step:$id")
  max=$((attempt + 1 + retry))
  while [ "$attempt" -lt "$max" ]; do
    if [ "$(state_status "step:$id")" = invalid ] && ! budget_allows "$id" "$est" "$gatekind"; then log "no time left for another attempt of $id"; break; fi
    attempt=$((attempt + 1))
    while [ -e "$STATE_DIR/bench/$id-a$attempt" ] || [ -e "$LOGS/$id-a$attempt.log" ]; do attempt=$((attempt + 1)); max=$((max + 1)); done
    label=$(printf '%s-a%s' "$id" "$attempt")
    logf=$LOGS/$label.log
    : > "$logf"
    begin "step:$id"
    state_put "step:$id" running "$start" "" "" "$attempt" "$label"
    rc=0
    run_one_attempt "$id" "$est" "$gatekind" "$valid" "$cmd" "$attempt" "$label" "$logf" || rc=$?
    case $rc in
      0)
        state_put "step:$id" "done" "$start" "$(now)" 0 "$attempt" "$label $(cat "$logf.verdict")"
        write_status
        return 0
        ;;
      10)
        log "step $id attempt $attempt is INVALID: $(python3 -I -c 'import json,sys; print("; ".join(json.load(open(sys.argv[1]))["reasons"]))' "$VALID/$label.json" 2>/dev/null)"
        state_put "step:$id" invalid "$start" "$(now)" 10 "$attempt" "$label invalid"
        heal
        ;;
      *)
        state_put "step:$id" failed "$start" "$(now)" "$rc" "$attempt" "$label rc=$rc"
        write_status
        return "$rc"
        ;;
    esac
  done
  write_status
  return 0
}

phase_run() {
  local id est retry gatekind valid cmd st started=0 sk invalid=0
  [ -f "$STEPS_FILE" ] || die "no steps file $STEPS_FILE"
  if [ "$(state_status phase:provision)" != "done" ] && [ "${CAMPAIGN_ALLOW_UNPROVISIONED:-0}" != 1 ]; then die "provision is not done"; fi
  [ -z "$FROM" ] && started=1
  local lines=() line
  while IFS= read -r line; do lines+=("$line"); done < <(steps_list)
  ensure_safety
  for line in ${lines[@]+"${lines[@]}"}; do
    IFS='|' read -r id est retry gatekind valid cmd <<< "$line"
    [ -n "$id" ] || continue
    if [ -e "$CDIR/stop" ]; then
      rm -f "$CDIR/stop"
      log "stop requested: ending the run phase before step $id"
      final_export || true
      return 50
    fi
    if [ -n "$ONLY" ] && [ "$id" != "$ONLY" ]; then continue; fi
    if [ -n "$FROM" ] && [ "$id" = "$FROM" ]; then started=1; fi
    [ "$started" -eq 1 ] || continue
    case ",$SKIP," in *",$id,"*) state_put "step:$id" skipped "$(now)" "$(now)" 0 0 "skipped by option"; continue ;; esac
    st=$(state_status "step:$id")
    if [ "$st" = "done" ] || [ "$st" = skipped ]; then log "step $id already $st"; continue; fi
    if [ "$st" = invalid ] && [ "$REDO" -eq 0 ] && [ -z "$ONLY" ]; then log "step $id stays invalid after its retries (reset $id to run it again)"; continue; fi
    if [ "$st" != invalid ] && ! budget_allows "$id" "$est" "$gatekind"; then
      final_export || true
      return 51
    fi
    sk=0
    run_step "$id" "$est" "$retry" "$gatekind" "$valid" "$cmd" || sk=$?
    if [ "$sk" -ne 0 ]; then
      log "run phase stops at step $id (rc=$sk)"
      final_export || true
      return "$sk"
    fi
    if [ "$(state_status "step:$id")" = invalid ]; then
      case $id in
        *-canary*)
          log "the canary $id is invalid: the run phase stops here, the stand stays up for the grace period"
          final_export || true
          return 40
          ;;
      esac
      invalid=$((invalid + 1))
    fi
    if [ -n "$TO" ] && [ "$id" = "$TO" ]; then log "stopping after step $id (--to)"; break; fi
  done
  if [ -e "$CDIR/stop" ]; then
    rm -f "$CDIR/stop"
    log "stop requested during the last step: the run phase ends and the stand stays up"
    final_export || true
    return 50
  fi
  final_export || true
  if [ "$invalid" -gt 0 ]; then
    log "run phase finished with $invalid invalid step(s): see steps"
    return 3
  fi
  return 0
}

phase_simple() {
  local name=$1 est=$2
  shift 2
  local st start rc=0 logf
  st=$(state_status "phase:$name")
  if [ "$st" = "done" ] && [ "$REDO" -eq 0 ]; then log "phase $name already done"; return 0; fi
  start=$(now)
  logf=$LOGS/phase-$name.log
  begin "phase:$name"
  state_put "phase:$name" running "$start" "" "" "$(( $(state_attempts "phase:$name") + 1 ))" ""
  log "phase $name"
  run_timeout "$est" "$@" > "$logf" 2>&1
  rc=$RT_RC
  if [ "$rc" -ne 0 ]; then
    state_put "phase:$name" failed "$start" "$(now)" "$rc" "$(state_attempts "phase:$name")" "log $logf"
    log "phase $name FAILED rc=$rc, last lines of $logf:"
    tail -15 "$logf" >&2
    write_status
    return "$rc"
  fi
  state_put "phase:$name" "done" "$start" "$(now)" 0 "$(state_attempts "phase:$name")" ""
  write_status
}

budget_allows() {
  local id=$1 est=$2 gk=$3 up left need
  up=$(sed -n 's/^UP_AT=//p' "$STATE_DIR/stand.env" 2>/dev/null | head -1)
  [ -n "$up" ] || return 0
  left=$(( up + MAX_HOURS * 3600 - $(epoch) ))
  need=$(( (est + $(overhead_of "$gk")) * 60 + EST_down * 60 + 900 ))
  if [ "$left" -lt "$need" ]; then
    log "TIME BUDGET: step $id needs about $((need / 60)) min including the teardown, $((left / 60)) min of the $MAX_HOURS h lifetime are left: ending the run phase here (retries and gate waits used the margin)"
    return 1
  fi
  return 0
}

ensure_safety() {
  [ "${CAMPAIGN_NO_AWS:-0}" != 1 ] || return 0
  [ -f "$STATE_DIR/stand.env" ] || return 0
  stand ensure "$MAX_HOURS"
}

final_export() {
  [ "${CAMPAIGN_NO_METRICS:-0}" != 1 ] || return 0
  [ -f "$STATE_DIR/stand.env" ] || return 0
  metrics export >> "$LOGS/final-export.log" 2>&1 && return 0
  log "the full metrics export failed, trying once more"
  metrics export >> "$LOGS/final-export.log" 2>&1 && return 0
  log "WARNING: the full metrics export failed twice (see $LOGS/final-export.log); run: $METRICS_CMD $SHAPE $WS export"
  return 1
}

total_budget_min() {
  local total=0 est id gk
  while IFS='|' read -r id est _ gk _; do
    [ -n "$id" ] || continue
    total=$((total + est + $(overhead_of "$gk")))
  done < <(steps_list)
  echo $((total + EST_up + EST_provision + EST_metrics + EST_down))
}

do_preflight() {
  local budget with=() w
  budget=$(total_budget_min) || return $?
  if [ "$budget" -gt $((MAX_HOURS * 60)) ]; then
    echo "time budget: the plan needs $budget min but MAX_HOURS=$MAX_HOURS allows $((MAX_HOURS * 60)); the watchdog would destroy the stand mid-run"
    return 1
  fi
  echo "time budget: $budget min planned, $((MAX_HOURS * 60)) min allowed"
  stand preflight ${PROXY_FLAG:+--placement dedicated} || return $?
  if [ "${CAMPAIGN_NO_AWS:-0}" != 1 ]; then
    stand awscheck || return $?
    local up_with=()
    for w in $UP_TYPES; do up_with+=(--with "$w"); done
    stand quota ${up_with[@]+"${up_with[@]}"} || return $?
    if [ -n "$PEAK_WITH" ]; then
      for w in $PEAK_WITH; do with+=(--with "$w"); done
      stand quota "${with[@]}" || return $?
    fi
    stand credcheck 240 || return $?
    stand credcheck "$((budget + 30))" || echo "WARN  credentials expire before the campaign ends: log in again before the steps that follow the expiry (the gate checks before every step)"
  fi
  if [ "${CAMPAIGN_NO_METRICS:-0}" != 1 ]; then [ -x "$METRICS_CMD" ] || { echo "metrics script $METRICS_CMD is missing"; return 1; }; fi
  return 0
}

do_up() {
  local types=() t
  for t in $UP_TYPES; do types+=(--type "$t"); done
  for t in $UP_VOLUMES; do types+=(--volume "$t"); done
  stand up --yes ${PROXY_FLAG:-} ${types[@]+"${types[@]}"} || return $?
}

do_provision() {
  ensure_safety || return $?
  local args=() a
  if [ "$FIXTURE_FAST" = 1 ]; then args+=(-e @vars/fixture_fast.yml); fi
  for a in $PROVISION_ARGS; do args+=("$a"); done
  stand provision --placement "${FIRST_PLACEMENT:-client}" ${args[@]+"${args[@]}"} || return $?
}

do_metrics() {
  ensure_safety || return $?
  if [ "${CAMPAIGN_NO_METRICS:-0}" = 1 ]; then echo "metrics disabled"; return 0; fi
  metrics install || return $?
  metrics check || return $?
}

do_down() {
  local rc=0
  stand down --yes || rc=$?
  if ! stand leftovers; then
    echo "resources tagged with this cluster are left: removing them by exact tag"
    stand sweep --yes || return $?
    rc=1
    for _ in $(seq 1 "${SWEEP_POLL_TRIES:-20}"); do
      if stand leftovers > /dev/null 2>&1; then rc=0; break; fi
      sleep "${SWEEP_POLL_S:-15}"
    done
  fi
  return "$rc"
}

archive_state() {
  local stamp
  stamp=$(epoch)
  cp "$STATE" "$STATE.destroyed.$stamp"
  : > "$STATE"
  state_put phase:down "done" "$(now)" "$(now)" 0 1 "stand destroyed, previous state in state.tsv.destroyed.$stamp"
  rm -f "${CDIR:?}/attention"
}

campaign_owner() { state_field campaign 7; }

check_owner() {
  local mode=$1 owner
  owner=$(campaign_owner)
  if [ -n "$owner" ]; then
    [ "$owner" = "$STAND" ] || die "workspace $WS holds the state of campaign '$owner', not '$STAND' ($STATE). Both use the same stand, and '$STAND' would skip the phases and steps that '$owner' recorded. Finish '$owner', or destroy its stand: $HERE/campaign.sh $owner down ; to drop a finished state or reuse the stand: $HERE/campaign.sh $owner archive"
    return 0
  fi
  [ "$mode" = write ] || return 0
  if awk -F'\t' 'NF && $1 != "phase:down" {found = 1} END {exit !found}' "$STATE" 2>/dev/null; then
    die "the state of workspace $WS ($STATE) does not say which campaign wrote it (it comes from an older campaign.sh). If these phases and steps are the ones of '$STAND': $HERE/campaign.sh $STAND adopt ; otherwise set them aside: $HERE/campaign.sh $STAND archive (or destroy the stand: $HERE/campaign.sh $STAND down)"
  fi
}

claim_state() {
  [ -n "$(campaign_owner)" ] || state_put campaign owner "$(now)" "" "" 0 "$STAND"
}

next_command() {
  local ph
  if [ "$ENDING" = all ]; then echo all; return 0; fi
  for ph in up provision metrics; do
    if [ "$(state_status "phase:$ph")" != "done" ]; then echo "$ph"; return 0; fi
  done
  echo run
}

steps_pending() {
  local n=0 id
  while IFS='|' read -r id _; do
    [ -n "$id" ] || continue
    case $(state_status "step:$id") in
      done | skipped | invalid) ;;
      *) n=$((n + 1)) ;;
    esac
  done < <(steps_list)
  echo "$n"
}

ending_action() {
  local rc=$1
  if [ "$ENDING" = all ]; then
    if [ "$rc" -ne 0 ] && [ "$rc" -lt 128 ] && [ "$(state_status phase:up)" = "done" ]; then echo grace; else echo teardown; fi
    return 0
  fi
  if [ ! -f "$STATE_DIR/stand.env" ]; then echo none; return 0; fi
  if [ "$PHASE" = run ] && [ "$rc" -eq 0 ] && [ "$(steps_pending)" -eq 0 ]; then echo teardown; return 0; fi
  echo grace
}

grace_note() {
  local rc=$1 nxt what pending
  nxt=$(next_command)
  if [ "$rc" -eq 0 ]; then
    what="$PHASE: phase finished at $(now)"
    pending=$(steps_pending)
    if [ "$PHASE" = run ]; then what="$what, $pending step(s) still to do"; fi
  elif [ "$rc" -ge 128 ]; then
    what="$PHASE: phase interrupted by signal $((rc - 128)) at $(now)"
  else
    what="$PHASE: phase ended rc=$rc at $(now) (3 = invalid steps, 50 = stopped on request, 51 = not enough lifetime left)"
  fi
  what="$what; the stand stays up for $FAIL_GRACE_MIN min, then the watchdog destroys it. To continue: $HERE/campaign.sh $STAND start $nxt  (in the foreground: $HERE/campaign.sh $STAND $nxt ; with --keep the stand keeps its full $MAX_HOURS h lifetime)."
  if awk -F'\t' '$1 ~ /^step:/ && $2 == "invalid" {found = 1} END {exit !found}' "$STATE"; then
    what="$what Steps recorded as invalid are repeated only after: $HERE/campaign.sh $STAND reset ID ; a run with no step left to do destroys the stand."
  fi
  echo "$what To destroy it now: $HERE/campaign.sh $STAND down"
}

teardown_on_exit() {
  local rc=$? action=none
  trap - EXIT INT TERM HUP
  stop_child
  if [ "$ENDING" != none ]; then
    if [ "$KEEP" -eq 0 ]; then
      action=$(ending_action "$rc")
    elif [ -f "$STATE_DIR/stand.env" ]; then
      log "--keep: no teardown and no grace period; the stand keeps its full $MAX_HOURS h lifetime. Destroy it with: $HERE/campaign.sh $STAND down"
    fi
  fi
  if [ "$action" = grace ]; then
    CURRENT=
    grace_note "$rc" > "$CDIR/attention"
    log "ATTENTION: $(cat "$CDIR/attention")"
    if ! stand grace "$FAIL_GRACE_MIN" >> "$LOGS/grace.log" 2>&1; then
      if [ "$ENDING" = phase ] && [ "$PHASE" = up ] && [ "$rc" -ne 0 ] && [ "$UP_DONE_BEFORE" -eq 0 ]; then
        log "the grace period could not be armed after the failed up (see $LOGS/grace.log): destroying what was created"
        action=teardown
      else
        log "WARNING: could not shorten the lifetime (see $LOGS/grace.log); the stand lives until the watchdog deadline"
      fi
    fi
  fi
  if [ "$action" = teardown ]; then
    log "teardown on exit (rc=$rc)"
    if [ "$rc" -ge 128 ]; then
      echo "campaign received signal $((rc - 128)) at $(now) and started the teardown; if it did not finish (the Mac may have been shut down) run: $HERE/campaign.sh $STAND down" > "$CDIR/attention"
      log "ATTENTION: $(cat "$CDIR/attention")"
    fi
    CURRENT=teardown
    REDO=1
    if [ "$rc" -eq 0 ] && ! final_export; then
      echo "the campaign finished but the final metrics export failed: the stand is kept for $FAIL_GRACE_MIN min so that the node data can be exported: $METRICS_CMD $SHAPE $WS export ; then $HERE/campaign.sh $STAND down" > "$CDIR/attention"
      log "ATTENTION: $(cat "$CDIR/attention")"
      stand grace "$FAIL_GRACE_MIN" >> "$LOGS/grace.log" 2>&1 || log "WARNING: could not shorten the lifetime"
      CURRENT=
      write_status
      lock_free
      exit "$rc"
    fi
    if [ "$rc" -ne 0 ]; then final_export || true; fi
    if phase_simple down $((EST_down * 60 * 3)) do_down; then archive_state; else
      echo "TEARDOWN FAILED at $(now): instances may still be running. Run: $STAND_CMD $SHAPE $WS down --yes ; then $STAND_CMD $SHAPE $WS leftovers" > "$CDIR/attention"
      log "$(cat "$CDIR/attention")"
      stand grace 15 >> "$LOGS/grace.log" 2>&1 || log "WARNING: could not shorten the lifetime after the failed teardown"
      [ "$rc" -ne 0 ] || rc=1
    fi
  fi
  CURRENT=
  write_status
  lock_free
  exit "$rc"
}

cmd_session() {
  local action=$1 name="cdcb-$STAND" runner="" inner
  shift
  if command -v tmux > /dev/null 2>&1; then runner=tmux; elif command -v screen > /dev/null 2>&1; then runner=screen; else die "neither tmux nor screen is installed"; fi
  mkdir -p "$CDIR"; rm -f "$CDIR/stop"
  if [ "$action" = attach ]; then
    if [ "$runner" = tmux ]; then exec tmux attach -t "$name"; fi
    exec screen -r "$name"
  fi
  [ $# -ge 1 ] || die "start needs a phase: campaign.sh $STAND start all"
  if [ "$runner" = tmux ]; then tmux has-session -t "$name" 2> /dev/null && die "session $name is already running"; else screen -ls 2> /dev/null | grep -q "[0-9]\.${name}[[:space:]]" && die "session $name is already running"; fi
  inner=$(printf '%q ' env ${CDC_BENCH_AWS_ACCOUNT:+"CDC_BENCH_AWS_ACCOUNT=$CDC_BENCH_AWS_ACCOUNT"} ${BENCH_SSH_KEY:+"BENCH_SSH_KEY=$BENCH_SSH_KEY"} ${ANSIBLE_PRIVATE_KEY_FILE:+"ANSIBLE_PRIVATE_KEY_FILE=$ANSIBLE_PRIVATE_KEY_FILE"} ${AWS_PROFILE:+"AWS_PROFILE=$AWS_PROFILE"} ${AWS_REGION:+"AWS_REGION=$AWS_REGION"} bash "$HERE/campaign.sh" "$STAND" "$@")
  if command -v caffeinate > /dev/null 2>&1; then inner="caffeinate -dimsu $inner"; fi
  inner="$inner >> $(printf '%q' "$CDIR/session.log") 2>&1; echo \"session exit=\$?\" >> $(printf '%q' "$CDIR/session.log")"
  if [ "$runner" = tmux ]; then tmux new-session -d -s "$name" "bash -c $(printf '%q' "$inner")"; else screen -dmS "$name" bash -c "$inner"; fi
  echo "started $runner session $name; log: $CDIR/session.log; progress: bench/aws/campaign.sh $STAND status"
}

cmd_status() {
  write_status
  cat "$STATUS"
  if command -v aws >/dev/null 2>&1 && [ "${CAMPAIGN_NO_AWS:-0}" != 1 ]; then
    printf 'aws_now='
    if timed_stand 30 count > "$CDIR/aws-now.txt" 2>&1; then cat "$CDIR/aws-now.txt"; else echo "unavailable"; fi
  fi
  if [ -f "$LOCK/pid" ] && kill -0 "$(cat "$LOCK/pid")" 2>/dev/null; then echo "campaign_process=alive pid $(cat "$LOCK/pid")"; else echo "campaign_process=none"; fi
  echo "--- last events"
  tail -5 "$EVENTS"
}

cmd_steps() {
  local id est st at
  printf '%-18s %-8s %-8s %s\n' STEP EST_MIN STATE NOTE
  while IFS='|' read -r id est _; do
    [ -n "$id" ] || continue
    st=$(state_status "step:$id")
    at=$(state_field "step:$id" 7)
    printf '%-18s %-8s %-8s %s\n' "$id" "$est" "${st:-pending}" "$at"
  done < <(steps_list)
}

cmd_estimate() {
  local total=0 est id fixed hourly
  fixed=$((EST_up + EST_provision + EST_metrics + EST_down))
  while IFS='|' read -r id est _ gk _; do
    [ -n "$id" ] || continue
    total=$((total + est + $(overhead_of "$gk")))
  done < <(steps_list)
  hourly=$(hourly_cost)
  printf 'stand %s: %s steps, %s min of steps (each gated step includes %s min of gate, export and checks) + %s min of up/provision/metrics/down = %s min (%s h)\n' \
    "$STAND" "$(steps_list | grep -c .)" "$total" "$STEP_OVERHEAD_MIN" "$fixed" "$((total + fixed))" "$(python3 -I -c 'import sys; print("%.1f" % ((int(sys.argv[1]) + int(sys.argv[2])) / 60.0))' "$total" "$fixed")"
  printf 'hourly cost of the planned stand: %s USD; campaign cost at that rate: %s USD (a saturation resize adds its own hours)\n' \
    "$hourly" "$(python3 -I -c 'import sys; print(sys.argv[1] if sys.argv[1]=="unknown" else "%.0f" % (float(sys.argv[1]) * (int(sys.argv[2]) + int(sys.argv[3])) / 60.0))' "$hourly" "$total" "$fixed")"
  if [ -n "$PEAK_WITH" ] && [ -n "${RESIZE_STEP:-}" ]; then
    local after=0 seen=0 peak extra
    while IFS='|' read -r id est _ gk _; do
      [ -n "$id" ] || continue
      if [ "$seen" -eq 1 ]; then after=$((after + est + $(overhead_of "$gk"))); fi
      if [ "$id" = "$RESIZE_STEP" ]; then seen=1; fi
    done < <(steps_list)
    peak=$(PLAN_WITH="$PEAK_WITH" hourly_cost)
    if [ "$peak" != unknown ] && [ "$hourly" != unknown ]; then
      extra=$(python3 -I -c 'import sys; print("%.0f" % ((float(sys.argv[1]) - float(sys.argv[2])) * int(sys.argv[3]) / 60.0))' "$peak" "$hourly" "$after")
      printf 'after %s the stand costs %s USD/h for %s min: %s USD more than the rate above\n' "$RESIZE_STEP" "$peak" "$after" "$extra"
    fi
  fi
  printf 'watchdog destroys the stand after %s h\n' "$MAX_HOURS"
  [ "$((total + fixed))" -le $((MAX_HOURS * 60)) ] || printf 'WARNING: the plan needs %s min but MAX_HOURS allows %s\n' "$((total + fixed))" "$((MAX_HOURS * 60))"
}

cmd_doctor() {
  local f=0 role n pf="$LOGS/doctor" owner
  say() { printf '%-5s %s\n' "$1" "$2"; [ "$1" != FAIL ] || f=$((f + 1)); }
  echo "== campaign"
  if [ -d "$LOCK" ]; then
    owner=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then say PASS "campaign process $owner is alive"; else say WARN "lock held by dead pid ${owner:-?}: rerun the phase (it takes over) or doctor --fix"; [ "$FIX" -eq 1 ] && lock_free; fi
  else say PASS "no campaign process holds the lock"; fi
  awk -F'\t' '$2=="running"{print "WARN  state says " $1 " is running since " $3 " (a dead run leaves this behind: rerun the phase)"} $2=="failed"{print "FAIL  " $1 " failed rc=" $5 " note " $7} $2=="invalid"{print "WARN  " $1 " ended invalid"}' "$STATE"
  echo "== aws"
  if [ "${CAMPAIGN_NO_AWS:-0}" != 1 ]; then
    if stand credcheck 30 >/dev/null 2>&1; then say PASS "credentials valid for at least 30 min"; else say FAIL "credentials missing or about to expire: log in again (aws sso login)"; fi
    if timed_stand 40 count > "$CDIR/aws-now.txt" 2>&1; then say PASS "aws sees $(cat "$CDIR/aws-now.txt")"; else say FAIL "cannot query aws: $(cat "$CDIR/aws-now.txt")"; fi
    [ ! -f "$STATE_DIR/watchdog-alarm" ] || say FAIL "watchdog alarm: $(cat "$STATE_DIR/watchdog-alarm")"
    if watchdog_runs; then say PASS "watchdog alive"; elif [ -f "$STATE_DIR/stand.env" ]; then say FAIL "stand is up but no watchdog is running: $STAND_CMD $SHAPE $WS ensure $MAX_HOURS"; fi
  fi
  if [ -f "$STATE_DIR/stand.env" ]; then
    echo "== stand"
    stand status | sed 's/^/      /'
    rm -f "$pf".*
    if probe_roles "$pf" 2>/dev/null; then
      for role in source replica client proxy; do
        [ -f "$pf.$role" ] || continue
        say PASS "$role reachable, load1=$(pv "$pf.$role" load1) root_free=$(pv "$pf.$role" root_free_pct)% mariadb=$(pv "$pf.$role" mariadb) proxysql=$(pv "$pf.$role" proxysql) sysbench=$(pv "$pf.$role" sysbench)"
        n=$(pv "$pf.$role" root_free_pct); [ "${n:-100}" -ge 15 ] || say FAIL "$role root disk almost full: clear $LOGS on the node or rebuild"
        n=$(pv "$pf.$role" sysbench); [ "${n:-0}" = 0 ] || say WARN "sysbench runs on $role: heal"
        [ "$(pv "$pf.$role" apt_lock)" != held ] || say WARN "dpkg lock is held on $role: unattended-upgrades is running; wait"
        case $role in source | replica) [ "$(pv "$pf.$role" mariadb)" = active ] || say FAIL "mariadb is down on $role: stand.sh ssh $role 'sudo journalctl -u mariadb -n 50'";; esac
      done
      if [ -f "$pf.replica" ]; then
        [ "$(pv "$pf.replica" var_duckdb_cdc_apply_hold)" != ON ] || say WARN "apply_hold is ON on the replica: heal"
        say PASS "cdc backlog=$(pv "$pf.replica" status_duckdb_cdc_backlog_records) lag=$(pv "$pf.replica" status_duckdb_cdc_apply_lag_seconds)s state=$(pv "$pf.replica" status_duckdb_cdc_state)"
      fi
    else
      say FAIL "a node does not answer over ssh: your address may have changed (compare ssh_cidrs), or the instance was stopped; stand.sh $SHAPE $WS instances"
    fi
  else
    say WARN "no stand state file: nothing is believed to be running"
  fi
  if [ "$FIX" -eq 1 ]; then heal; fi
  echo "== result: $f failing checks"
  [ "$f" -eq 0 ]
}

while [ $# -gt 0 ]; do
  case $1 in
    --only) ONLY=${2:?}; shift 2 ;;
    --to) TO=${2:?}; shift 2 ;;
    --from) FROM=${2:?}; shift 2 ;;
    --skip) SKIP=${2:?}; shift 2 ;;
    --redo) REDO=1; shift ;;
    --fix) FIX=1; shift ;;
    --keep) KEEP=1; shift ;;
    --accept-drift) FORCE_ACCEPT_DRIFT=1; shift ;;
    *) ARG=$1; shift ;;
  esac
done

PROXY_FLAG=
if [ "${PROXY:-false}" = true ]; then PROXY_FLAG=--proxy; fi

case $PHASE in
  estimate | attach | down) ;;
  start) [ "${REST[0]:-}" = down ] || check_owner read ;;
  preflight | up | provision | metrics | run | all | reset) check_owner write ;;
  *) check_owner read ;;
esac

case $PHASE in
  start | attach) cmd_session "$PHASE" ${REST[@]+"${REST[@]}"}; exit $? ;;
  status) cmd_status; exit 0 ;;
  steps) cmd_steps; exit 0 ;;
  stop)
    mkdir -p "$CDIR"
    alive || die "no campaign is running for $STAND: nothing to stop"
    : > "$CDIR/stop"
    echo "stop requested: the campaign ends at the next step boundary (the running step finishes first) and the stand stays up for $FAIL_GRACE_MIN min"
    exit 0
    ;;
  estimate) cmd_estimate; exit 0 ;;
  doctor) cmd_doctor; exit $? ;;
  reset)
    key=${ARG:?reset needs a phase or step id}
    tmp="$STATE.tmp.$$"
    { grep -v "^phase:$key	" "$STATE" | grep -v "^step:$key	" || true; } > "$tmp"
    mv "$tmp" "$STATE"
    echo "state of $key cleared"
    exit 0
    ;;
  adopt)
    if alive; then die "a campaign process (pid $(cat "$LOCK/pid")) is running for workspace $WS: wait for it or stop it first"; fi
    claim_state
    echo "the recorded phases and steps of workspace $WS now belong to campaign $STAND"
    exit 0
    ;;
  archive)
    if alive; then die "a campaign process (pid $(cat "$LOCK/pid")) is running for workspace $WS: wait for it or stop it first"; fi
    if [ ! -s "$STATE" ]; then echo "workspace $WS has no recorded campaign state"; exit 0; fi
    stamp=$(epoch)
    cp "$STATE" "$STATE.archived.$stamp"
    : > "$STATE"
    rm -f "$CDIR/attention"
    if [ -f "$STATE_DIR/bench/CONTENT_MISMATCH" ]; then mv "$STATE_DIR/bench/CONTENT_MISMATCH" "$STATE_DIR/bench/CONTENT_MISMATCH.archived.$stamp"; fi
    echo "the campaign state of workspace $WS was set aside as $STATE.archived.$stamp"
    if [ -f "$STATE_DIR/stand.env" ]; then echo "the stand of $WS is still recorded as up and keeps its self-destruct deadline; destroy it with: $HERE/campaign.sh $STAND down"; fi
    exit 0
    ;;
  preflight | up | provision | metrics | run | down | heal | all) ;;
  *) usage >&2; exit 2 ;;
esac

if [ "${CAMPAIGN_NO_AWS:-0}" != 1 ]; then
  [ -n "${CDC_BENCH_AWS_ACCOUNT:-}" ] || die "set CDC_BENCH_AWS_ACCOUNT to the 12-digit account id this campaign may use; nothing else is ever touched"
  export CDC_BENCH_AWS_ACCOUNT
fi
cd "$ROOT"
lock_take
trap teardown_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

case $PHASE in
  preflight | up | provision | metrics | run | all) claim_state ;;
esac
if [ "$(state_status phase:up)" = "done" ]; then UP_DONE_BEFORE=1; fi
case $PHASE in
  up | provision | metrics | run) ENDING=phase; rm -f "${CDIR:?}/attention" ;;
esac

case $PHASE in
  preflight) phase_simple preflight 900 do_preflight ;;
  up) phase_simple up $((EST_up * 60 * 3)) do_up ;;
  provision) phase_simple provision $((EST_provision * 60 * 2)) do_provision ;;
  metrics) phase_simple metrics $((EST_metrics * 60 * 3)) do_metrics ;;
  run) phase_run ;;
  down)
    owner=$(campaign_owner)
    if [ -n "$owner" ] && [ "$owner" != "$STAND" ]; then log "down: the state of workspace $WS was recorded by campaign $owner; the stand is the same one and is destroyed"; fi
    REDO=1
    final_export || true
    phase_simple down $((EST_down * 60 * 3)) do_down
    archive_state
    ;;
  heal) heal ;;
  all)
    phase_simple preflight 900 do_preflight
    ENDING=all
    phase_simple up $((EST_up * 60 * 3)) do_up
    phase_simple provision $((EST_provision * 60 * 2)) do_provision
    phase_simple metrics $((EST_metrics * 60 * 3)) do_metrics
    rm -f "$CDIR/attention"
    phase_run
    ;;
esac
