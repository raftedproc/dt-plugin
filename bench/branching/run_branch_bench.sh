#!/usr/bin/env bash
# run_branch_bench.sh - one branching scenario on one prepared filesystem.
#
# A scenario fills the branchctl lab, measures an offline snapshot, a branch
# created from that lab, the branch startup, the space the branch adds and the
# write throughput on the branch, then repeats for --runs repetitions. The
# BACKUP STAGE sequence is measured separately, as the reference for what the
# online path (MariaDB 13.2.2 only) would cost on the same data; --stall-modes
# measures that path itself under load.
#
# Everything is written to <artifacts>/<label>/:
#   metrics.csv            long-format rows (see README)
#   meta.env / meta.json   run passport
#   run.log                every command and warning
#   run-N/                 per-repetition logs, branchctl JSON, sysbench logs
#
# The script never removes data outside the bench root and refuses a label that
# already has artifacts unless --force-label is given.

set -euo pipefail

PROG=${0##*/}
MDB_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/common.sh
. "$MDB_SCRIPT_DIR/lib/common.sh"

FS=
SIZE_GIB=
RUNS=3
LABEL=
EXTRA_GIB=4
MIN_FREE_GIB=1
ARTIFACTS_DIR=
ARTIFACT_DIR=

TABLES=8
TABLE_SIZE=1000000
FILL_THREADS=1
FILL_MODE=sysbench
DUMP_FILE=
BENCH_DB=branchbench

WRITE_WORKLOAD=oltp_write_only
WRITE_SECONDS=30
WRITE_THREADS=4
RAND_SEED=1
SYSBENCH_LUA_DIR=/usr/share/sysbench

DO_BASELINE=on
BASELINE_WARMUP_SECONDS=0
DO_BACKUP_STAGE=on
DO_RESTART_PROBE=on
STALL_MODES=
STALL_PRE=5
STALL_WINDOW=16
STALL_PROBES=4
STALL_RATE=0
STALL_COUNTER=0
DO_PREPARE=1
DO_SUMMARY=1
CHECK_ONLY=0
FORCE_LABEL=0

usage() {
  cat <<USAGE
Usage: $PROG --fs btrfs|xfs --size GiB [options]

Runs a branching scenario on a filesystem prepared by prepare_fs.sh: lab init,
fill, offline snapshot, offline branch, branch restart, write load on the branch,
space probes and a BACKUP STAGE reference measurement. Repeats --runs times.

Filesystem:
  --fs FS               btrfs or xfs (outer filesystem of the lab image)
  --size GiB            size of the branchable lab image inside it
  --root DIR            bench root (default /var/tmp/mdb-branch-bench)
  --extra-gib N         outer image overhead over --size (default 4)
  --min-free-gib N      free space that must remain on the host (default 1)
  --no-prepare          use the filesystem as is, do not call prepare_fs.sh

Scenario:
  --runs N              repetitions of snapshot+branch+write (default 3)
  --label NAME          artifact directory name (default <fs>-<size>g-<utc>)
  --artifacts-dir DIR   artifacts root (default local/artifacts/branching)
  --fill MODE           sysbench or dump (default sysbench)
  --dump-file PATH      plain SQL dump for --fill dump
  --tables N            sysbench tables (default 8)
  --table-size N        sysbench rows per table (default 1000000)
  --fill-threads N      sysbench prepare threads (default 1)
  --database NAME       database for the sysbench fixture (default branchbench)
  --write-workload NAME sysbench workload for the write phase (default oltp_write_only)
  --write-seconds N     write phase length (default 30)
  --write-threads N     write phase threads (default 4)
  --rand-seed N         sysbench --rand-seed (default 1)
  --sysbench-lua-dir D  directory with the sysbench lua scripts (/usr/share/sysbench)
  --baseline on|off     measure write throughput on main before the first snapshot
  --baseline-warmup N   seconds of unrecorded sysbench write on main before the baseline (default 0)
  --backup-stage on|off measure the BACKUP STAGE reference
  --restart-probe on|off stop and start the branch to time a cold branch start

MariaDB and branchctl:
  --branchctl PATH      branchctl binary (default: PATH or a sibling checkout)
  --server PATH         mariadbd (default /usr/sbin/mariadbd)
  --install-db PATH     mariadb-install-db (default /usr/bin/mariadb-install-db)
  --client PATH         mariadb client (default /usr/bin/mariadb)
  --mariadb-user NAME   service account for the lab (default mysql)

Other:
  --stall-modes LIST    comma list of control,offline,online: replace the plain offline
                        snapshot/branch phase by commit-stall windows under load
  --stall-pre N         seconds of load before the command in a stall window (default 5)
  --stall-window N      length of a stall window in seconds (default 16)
  --stall-rate N        sysbench transactions per second during a stall window, 0 = unthrottled (default 0)
  --check               verify preconditions, change nothing
  --dry-run             print the plan and the commands, change nothing
  --keep                keep the lab and the mounted filesystem for inspection
  --force-label         replace existing artifacts for this label
  --no-summary          do not run summarize.py at the end
  --verbose             log every command
  -h, --help            this help

Examples:
  sudo bash $PROG --fs btrfs --size 20 --runs 3
  sudo bash $PROG --fs xfs --size 40 --fill dump --dump-file /var/tmp/dumps/cdc.sql
  sudo bash $PROG --fs btrfs --size 20 --check
  bash $PROG --fs btrfs --size 20 --dry-run

Exit codes: 0 ok, 1 failure, 2 usage error.
USAGE
}

# ---------------------------------------------------------------- arguments

while [ $# -gt 0 ]; do
  case $1 in
    --fs) shift; FS=${1:-}; if [ -z "$FS" ]; then mb_usage_error "--fs needs a value"; fi ;;
    --fs=*) FS=${1#*=} ;;
    --size) shift; SIZE_GIB=${1:-}; if [ -z "$SIZE_GIB" ]; then mb_usage_error "--size needs a value"; fi ;;
    --size=*) SIZE_GIB=${1#*=} ;;
    --runs) shift; RUNS=${1:-}; if [ -z "$RUNS" ]; then mb_usage_error "--runs needs a value"; fi ;;
    --runs=*) RUNS=${1#*=} ;;
    --label) shift; LABEL=${1:-}; if [ -z "$LABEL" ]; then mb_usage_error "--label needs a value"; fi ;;
    --label=*) LABEL=${1#*=} ;;
    --root) shift; MDB_ROOT=${1:-}; if [ -z "$MDB_ROOT" ]; then mb_usage_error "--root needs a path"; fi ;;
    --root=*) MDB_ROOT=${1#*=} ;;
    --extra-gib) shift; EXTRA_GIB=${1:-}; if [ -z "$EXTRA_GIB" ]; then mb_usage_error "--extra-gib needs a value"; fi ;;
    --extra-gib=*) EXTRA_GIB=${1#*=} ;;
    --min-free-gib) shift; MIN_FREE_GIB=${1:-}; if [ -z "$MIN_FREE_GIB" ]; then mb_usage_error "--min-free-gib needs a value"; fi ;;
    --min-free-gib=*) MIN_FREE_GIB=${1#*=} ;;
    --artifacts-dir) shift; ARTIFACTS_DIR=${1:-}; if [ -z "$ARTIFACTS_DIR" ]; then mb_usage_error "--artifacts-dir needs a path"; fi ;;
    --artifacts-dir=*) ARTIFACTS_DIR=${1#*=} ;;
    --fill) shift; FILL_MODE=${1:-}; if [ -z "$FILL_MODE" ]; then mb_usage_error "--fill needs sysbench or dump"; fi ;;
    --fill=*) FILL_MODE=${1#*=} ;;
    --dump-file) shift; DUMP_FILE=${1:-}; if [ -z "$DUMP_FILE" ]; then mb_usage_error "--dump-file needs a path"; fi ;;
    --dump-file=*) DUMP_FILE=${1#*=} ;;
    --tables) shift; TABLES=${1:-} ;;
    --tables=*) TABLES=${1#*=} ;;
    --table-size) shift; TABLE_SIZE=${1:-} ;;
    --table-size=*) TABLE_SIZE=${1#*=} ;;
    --fill-threads) shift; FILL_THREADS=${1:-} ;;
    --fill-threads=*) FILL_THREADS=${1#*=} ;;
    --database) shift; BENCH_DB=${1:-} ;;
    --database=*) BENCH_DB=${1#*=} ;;
    --write-workload) shift; WRITE_WORKLOAD=${1:-} ;;
    --write-workload=*) WRITE_WORKLOAD=${1#*=} ;;
    --write-seconds) shift; WRITE_SECONDS=${1:-} ;;
    --write-seconds=*) WRITE_SECONDS=${1#*=} ;;
    --write-threads) shift; WRITE_THREADS=${1:-} ;;
    --write-threads=*) WRITE_THREADS=${1#*=} ;;
    --rand-seed) shift; RAND_SEED=${1:-} ;;
    --rand-seed=*) RAND_SEED=${1#*=} ;;
    --sysbench-lua-dir) shift; SYSBENCH_LUA_DIR=${1:-} ;;
    --sysbench-lua-dir=*) SYSBENCH_LUA_DIR=${1#*=} ;;
    --branchctl) shift; MDB_BRANCHCTL=${1:-} ;;
    --branchctl=*) MDB_BRANCHCTL=${1#*=} ;;
    --server) shift; MDB_SERVER=${1:-} ;;
    --server=*) MDB_SERVER=${1#*=} ;;
    --install-db) shift; MDB_INSTALL_DB=${1:-} ;;
    --install-db=*) MDB_INSTALL_DB=${1#*=} ;;
    --client) shift; MDB_CLIENT=${1:-} ;;
    --client=*) MDB_CLIENT=${1#*=} ;;
    --mariadb-user) shift; MDB_USER=${1:-} ;;
    --mariadb-user=*) MDB_USER=${1#*=} ;;
    --baseline) shift; DO_BASELINE=${1:-} ;;
    --baseline=*) DO_BASELINE=${1#*=} ;;
    --baseline-warmup) shift; BASELINE_WARMUP_SECONDS=${1:-} ;;
    --baseline-warmup=*) BASELINE_WARMUP_SECONDS=${1#*=} ;;
    --backup-stage) shift; DO_BACKUP_STAGE=${1:-} ;;
    --backup-stage=*) DO_BACKUP_STAGE=${1#*=} ;;
    --restart-probe) shift; DO_RESTART_PROBE=${1:-} ;;
    --restart-probe=*) DO_RESTART_PROBE=${1#*=} ;;
    --stall-modes) shift; STALL_MODES=${1:-} ;;
    --stall-modes=*) STALL_MODES=${1#*=} ;;
    --stall-pre) shift; STALL_PRE=${1:-} ;;
    --stall-pre=*) STALL_PRE=${1#*=} ;;
    --stall-rate) shift; STALL_RATE=${1:-} ;;
    --stall-rate=*) STALL_RATE=${1#*=} ;;
    --stall-window) shift; STALL_WINDOW=${1:-} ;;
    --stall-window=*) STALL_WINDOW=${1#*=} ;;
    --check) CHECK_ONLY=1 ;;
    --dry-run) MDB_DRY_RUN=1 ;;
    --keep) MDB_KEEP=1 ;;
    --force-label) FORCE_LABEL=1 ;;
    --no-prepare) DO_PREPARE=0 ;;
    --no-summary) DO_SUMMARY=0 ;;
    --verbose) MDB_VERBOSE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) mb_usage_error "unknown argument: $1" ;;
  esac
  shift
done

if [ -z "$FS" ]; then mb_usage_error "--fs is required (btrfs or xfs)"; fi
if [ -z "$SIZE_GIB" ]; then mb_usage_error "--size is required (GiB)"; fi
mb_require_choice "$FS" "--fs" btrfs xfs
mb_require_range "$SIZE_GIB" "--size" 1 1024
mb_require_positive "$RUNS" "--runs"
mb_require_choice "$FILL_MODE" "--fill" sysbench dump
mb_require_choice "$DO_BASELINE" "--baseline" on off
mb_require_uint "$BASELINE_WARMUP_SECONDS" "--baseline-warmup"
mb_require_choice "$DO_BACKUP_STAGE" "--backup-stage" on off
mb_require_choice "$DO_RESTART_PROBE" "--restart-probe" on off
mb_require_positive "$TABLES" "--tables"
mb_require_positive "$STALL_PRE" "--stall-pre"
mb_require_positive "$STALL_WINDOW" "--stall-window"
mb_require_uint "$STALL_RATE" "--stall-rate"
if [ -n "$STALL_MODES" ]; then
  for stall_mode in ${STALL_MODES//,/ }; do
    mb_require_choice "$stall_mode" "--stall-modes" control offline online
  done
fi
mb_require_positive "$TABLE_SIZE" "--table-size"
mb_require_positive "$FILL_THREADS" "--fill-threads"
mb_require_positive "$WRITE_SECONDS" "--write-seconds"
mb_require_positive "$WRITE_THREADS" "--write-threads"
mb_require_uint "$RAND_SEED" "--rand-seed"
mb_require_positive "$EXTRA_GIB" "--extra-gib"
mb_require_uint "$MIN_FREE_GIB" "--min-free-gib"
mb_require_choice "$WRITE_WORKLOAD" "--write-workload" oltp_write_only oltp_update_non_index oltp_update_index
if [ "$MDB_VERBOSE" -eq 1 ]; then mb_log "verbose logging enabled"; fi
case $BENCH_DB in
  ""|*[!A-Za-z0-9_]*) mb_usage_error "--database must match [A-Za-z0-9_] (got $BENCH_DB)" ;;
esac
if [ -z "$LABEL" ]; then
  LABEL="$FS-${SIZE_GIB}g-$(date -u +%Y%m%dT%H%M%SZ)"
fi
mb_require_label "$LABEL"

if [ -z "$ARTIFACTS_DIR" ]; then ARTIFACTS_DIR=$MDB_ARTIFACTS_ROOT; fi
case $ARTIFACTS_DIR in
  /*) ;;
  *) mb_usage_error "--artifacts-dir must be absolute" ;;
esac
case $MDB_ROOT in
  /*) ;;
  *) mb_usage_error "--root must be absolute" ;;
esac

OUTER_GIB=$((SIZE_GIB + EXTRA_GIB))
IMAGE=$MDB_ROOT/images/$FS-${SIZE_GIB}g.img
MOUNTPOINT=$MDB_ROOT/mnt/$FS-${SIZE_GIB}g
LAB_ROOT=$MOUNTPOINT/lab

# ------------------------------------------------------------- branchctl

find_branchctl() {
  local candidate
  if [ -n "$MDB_BRANCHCTL" ]; then
    if [ -x "$MDB_BRANCHCTL" ]; then printf "%s\n" "$MDB_BRANCHCTL"; return 0; fi
    printf ""
    return 0
  fi
  if candidate=$(command -v branchctl 2>/dev/null); then printf "%s\n" "$candidate"; return 0; fi
  for candidate in \
    "$MDB_REPO_ROOT/../mdb-branching/target/release/branchctl" \
    "$HOME/mdb-branching/target/release/branchctl"; do
    if [ -x "$candidate" ]; then printf "%s\n" "$candidate"; return 0; fi
  done
  printf ""
}

# ------------------------------------------------------------- artifacts

artifact_root_canonical() { mb_canonical_path "$ARTIFACTS_DIR"; }

prepare_artifact_dir() {
  local dir=$1
  if [ -e "$dir" ]; then
    if mb_artifact_dir_exists "$dir"; then
      if [ "$FORCE_LABEL" -ne 1 ]; then
        mb_die "artifacts already exist for label $LABEL: $dir (pass --force-label to replace them)"
      fi
      if ! mb_path_under "$(mb_canonical_path "$dir")" "$(artifact_root_canonical)"; then
        mb_die "refusing to replace $dir: outside $ARTIFACTS_DIR"
      fi
      if [ "$dir" = "$ARTIFACTS_DIR" ]; then mb_die "refusing to replace the artifacts root itself"; fi
      mb_log "replacing existing artifacts $dir"
      if mb_is_dry; then
        printf "DRY: rm -rf --one-file-system %s\n" "$dir"
      else
        rm -rf --one-file-system -- "$dir"
      fi
    fi
  fi
  mb_artifact_init "$dir"
}

# ------------------------------------------------------------------ time

# Timed command: wall clock from fork to exit, recorded as one CSV row.
mb_timed() { # phase metric cmd...
  local phase=$1 metric=$2 start rc
  shift 2
  if mb_is_dry; then
    printf "DRY: %s\n" "$(mb_quote "$@")"
    return 0
  fi
  mb_log "+ $(mb_quote "$@")"
  start=$(mb_now_ms)
  if "$@"; then rc=0; else rc=$?; fi
  mb_metric "$phase" "$metric" "$(mb_elapsed_ms "$start")" ms
  return "$rc"
}

# Timed command with a downtime watch on one instance socket.
mb_watch() { # phase prefix socket pidfile outfile -- cmd...
  local phase=$1 prefix=$2 socket=$3 pidfile=$4 outfile=$5
  shift 5
  if [ "${1:-}" = "--" ]; then shift; fi
  if mb_is_dry; then
    printf "DRY: watch %s around: %s\n" "$prefix" "$(mb_quote "$@")"
    return 0
  fi
  python3 "$MDB_BENCH_DIR/measure.py" watch \
    --csv "$MDB_CSV" --label "$MDB_LABEL" --run "$MDB_RUN" \
    --fs "$MDB_FS" --size "$MDB_SIZE_GIB" \
    --phase "$phase" --metric-prefix "$prefix" \
    --socket "$socket" --pid-file "$pidfile" \
    --stdout-file "$outfile" \
    --json-file "${outfile%.json}.timing.json" \
    -- "$@"
}

# ------------------------------------------------------------------ probes

probe_space() { # phase tree-spec...
  local phase=$1
  shift
  local -a trees=() extra=()
  local item
  for item in "$@"; do trees+=("--tree" "$item"); done
  if [ "$FS" = btrfs ]; then extra+=(--btrfs-usage); fi
  if mb_is_dry; then
    printf "DRY: probe %s on %s\n" "$phase" "$MOUNTPOINT"
    return 0
  fi
  python3 "$MDB_BENCH_DIR/measure.py" probe \
    --csv "$MDB_CSV" --label "$MDB_LABEL" --run "$MDB_RUN" \
    --fs "$MDB_FS" --size "$MDB_SIZE_GIB" \
    --phase "$phase" --mount "$MOUNTPOINT" --image "$IMAGE" \
    ${extra[@]+"${extra[@]}"} ${trees[@]+"${trees[@]}"}
}

# --------------------------------------------------------------- sysbench

sysbench_lua() { # workload
  printf "%s/%s.lua\n" "$SYSBENCH_LUA_DIR" "$1"
}

require_sysbench_lua() {
  local lua
  lua=$(sysbench_lua "$WRITE_WORKLOAD")
  if mb_is_dry; then return 0; fi
  if [ ! -f "$lua" ]; then
    mb_die "no sysbench workload at $lua; install sysbench or pass --sysbench-lua-dir"
  fi
}

mb_sysbench() { # socket logfile extra...
  local socket=$1 logfile=$2
  shift 2
  local -a args
  args=(sysbench "$(sysbench_lua "$WRITE_WORKLOAD")" --db-driver=mysql "--mysql-socket=$socket"
    "--mysql-user=$MDB_USER" "--mysql-db=$BENCH_DB" --mysql-ssl=off
    "--tables=$TABLES" "--table-size=$TABLE_SIZE" "--rand-seed=$RAND_SEED"
    --report-interval=1 --percentile=95)
  args+=("$@")
  if mb_is_dry; then
    printf "DRY: runuser -u %s -- %s > %s\n" "$MDB_USER" "$(mb_quote "${args[@]}")" "$logfile"
    return 0
  fi
  mb_log "sysbench $(sysbench_lua "$WRITE_WORKLOAD") -> $logfile"
  mb_run_as_user "$MDB_USER" "${args[@]}" >"$logfile" 2>&1
}

parse_sysbench() { # logfile phase prefix
  local logfile=$1 phase=$2 prefix=$3
  if mb_is_dry; then return 0; fi
  if ! python3 "$MDB_BENCH_DIR/measure.py" sysbench \
    --csv "$MDB_CSV" --label "$MDB_LABEL" --run "$MDB_RUN" \
    --fs "$MDB_FS" --size "$MDB_SIZE_GIB" \
    --file "$logfile" --phase "$phase" --metric-prefix "$prefix"; then
    mb_warn "sysbench log $logfile did not contain a transactions line"
  fi
}

# ---------------------------------------------------------------- samplers

SAMPLER_PID=
STOP_FILE=

start_sampler() { # phase
  local phase=$1
  STOP_FILE=$ARTIFACT_DIR/tmp/sampler.stop
  if mb_is_dry; then
    printf "DRY: measure.py sample --phase %s --mount %s --device %s\n" \
      "$phase" "$MOUNTPOINT" "${LOOP:-/dev/loopN}"
    return 0
  fi
  mkdir -p "$ARTIFACT_DIR/tmp"
  rm -f -- "$STOP_FILE"
  python3 "$MDB_BENCH_DIR/measure.py" sample \
    --csv "$MDB_CSV" --label "$MDB_LABEL" --run "$MDB_RUN" \
    --fs "$MDB_FS" --size "$MDB_SIZE_GIB" \
    --phase "$phase" --interval 1 --mount "$MOUNTPOINT" \
    --device "$LOOP" --stop-file "$STOP_FILE" &
  SAMPLER_PID=$!
}

stop_sampler() {
  if [ -z "${SAMPLER_PID:-}" ]; then return 0; fi
  if mb_is_dry; then
    printf "DRY: touch %s; wait %s\n" "${STOP_FILE:-<stop>}" "$SAMPLER_PID"
    SAMPLER_PID=
    return 0
  fi
  if [ -n "${STOP_FILE:-}" ]; then : >"$STOP_FILE"; fi
  if wait "$SAMPLER_PID" 2>/dev/null; then :; else mb_warn "the metrics sampler exited with an error"; fi
  SAMPLER_PID=
}

# ------------------------------------------------------------------- lab

BRANCHES=()

main_socket() { mb_lab_field main socket; }
main_pidfile() { printf "%s\n" "$LAB_ROOT/run/main/server.pid"; }
instance_socket() { mb_lab_field "$1" socket; }
instance_pidfile() { printf "%s\n" "$LAB_ROOT/run/$1/server.pid"; }

lab_running() { # name
  local running
  running=$(mb_lab_field "$1" running 2>/dev/null) || return 1
  if [ "$running" = "true" ]; then return 0; fi
  return 1
}

create_database() { # socket
  local socket=$1
  mb_sql "$socket" "CREATE DATABASE IF NOT EXISTS $BENCH_DB"
}

fill_facts() { # socket
  local socket=$1 out tables bytes
  if mb_is_dry; then
    printf "DRY: read table count and estimate from information_schema\n"
    return 0
  fi
  out=$(mb_sql_db "$socket" "$BENCH_DB" "SELECT COUNT(*), COALESCE(SUM(data_length + index_length), 0) FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()")
  if [ -z "$out" ]; then mb_warn "could not read fill facts"; return 0; fi
  tables=$(printf "%s" "$out" | cut -f1)
  bytes=$(printf "%s" "$out" | cut -f2)
  mb_metric fill fill_tables "${tables:-0}" count
  mb_metric fill fill_bytes_estimate "${bytes:-0}" bytes
  mb_log "fill: ${tables:-0} tables, ${bytes:-0} bytes by information_schema"
}

lab_init() {
  local start
  mb_log "lab init: $LAB_ROOT ($((SIZE_GIB * 1024)) MiB image)"
  if mb_is_dry; then
    printf "DRY: %s --root %s init --size-mib %s --user %s --server %s --install-db %s --client %s\n" \
      "$MDB_BRANCHCTL" "$LAB_ROOT" "$((SIZE_GIB * 1024))" "$MDB_USER" "$MDB_SERVER" "$MDB_INSTALL_DB" "$MDB_CLIENT"
    return 0
  fi
  start=$(mb_now_ms)
  if ! mb_run "$MDB_BRANCHCTL" --root "$LAB_ROOT" init \
    --size-mib "$((SIZE_GIB * 1024))" \
    --user "$MDB_USER" \
    --server "$MDB_SERVER" \
    --install-db "$MDB_INSTALL_DB" \
    --client "$MDB_CLIENT" >"$ARTIFACT_DIR/lab-init.json" 2>"$ARTIFACT_DIR/lab-init.err"; then
    mb_warn "branchctl init failed: $(head -n 3 "$ARTIFACT_DIR/lab-init.err" 2>/dev/null | tr "\n" " ")"
    return 1
  fi
  mb_metric lab lab_init_ms "$(mb_elapsed_ms "$start")" ms
}

stop_lab_instances() {
  local name
  if ! mb_is_dry; then
    for name in ${BRANCHES[@]+"${BRANCHES[@]}"}; do
      "$MDB_BRANCHCTL" --root "$LAB_ROOT" stop "$name" >/dev/null 2>"$ARTIFACT_DIR/stop-$name.err" || mb_warn "stop $name: $(head -n 2 "$ARTIFACT_DIR/stop-$name.err" | tr '\n' ' ')"
    done
  fi
  "$MDB_BRANCHCTL" --root "$LAB_ROOT" stop main >/dev/null 2>"$ARTIFACT_DIR/stop-main.err" || mb_warn "stop main: $(head -n 2 "$ARTIFACT_DIR/stop-main.err" | tr '\n' ' ')"
}

copy_diagnostics() {
  local dest=$ARTIFACT_DIR/diagnostics name file
  if mb_is_dry; then
    printf "DRY: copy lab diagnostics to %s\n" "$dest"
    return 0
  fi
  mkdir -p "$dest"
  if [ -f "$LAB_ROOT/state.json" ]; then cp -a -- "$LAB_ROOT/state.json" "$dest/state.json"; fi
  for name in main ${BRANCHES[@]+"${BRANCHES[@]}"}; do
    for file in server.err server-console.log bootstrap.log; do
      if [ -f "$LAB_ROOT/run/$name/$file" ]; then
        cp -a -- "$LAB_ROOT/run/$name/$file" "$dest/$name-$file"
      fi
    done
  done
}

remove_lab() {
  mb_safe_rm_rf "$LAB_ROOT"
}

unmount_fs() {
  local source
  source=$(findmnt -M "$MOUNTPOINT" -n -o SOURCE 2>/dev/null || true)
  if [ -z "$source" ]; then return 0; fi
  mb_log "unmount $MOUNTPOINT"
  if ! mb_run umount -- "$MOUNTPOINT"; then
    mb_warn "cannot unmount $MOUNTPOINT; inspect it before the next run"
    return 0
  fi
  if [ -n "${LOOP:-}" ] && [ -e "$LOOP" ]; then mb_run losetup -d -- "$LOOP" || true; fi
}

# ---------------------------------------------------------------- cleanup

cleanup() {
  local rc=$?
  if [ "${MDB_CLEANUP_DONE:-0}" -eq 1 ]; then return 0; fi
  MDB_CLEANUP_DONE=1
  trap - EXIT INT TERM
  set +e
  stop_sampler
  if [ "$MDB_DRY_RUN" -eq 0 ] && [ -n "${LAB_ROOT:-}" ] && [ -d "$LAB_ROOT" ]; then
    copy_diagnostics
    stop_lab_instances
    "$MDB_BRANCHCTL" --root "$LAB_ROOT" unmount >/dev/null 2>&1 || true
    if [ "$MDB_KEEP" -eq 0 ]; then remove_lab; fi
  fi
  if [ "$MDB_DRY_RUN" -eq 0 ] && [ "$MDB_KEEP" -eq 0 ] && [ -n "${MOUNTPOINT:-}" ]; then
    unmount_fs
  fi
  if [ "$rc" -ne 0 ]; then
    printf "[%s] run failed with exit code %s; artifacts: %s\n" \
      "$(date +%H:%M:%S)" "$rc" "${MDB_ARTIFACT_DIR:-none}" >&2
  fi
  exit "$rc"
}

# -------------------------------------------------------------- preflight

note() { printf "%-5s %s\n" "$1" "$2"; }

preflight() {
  local failures=0 lua
  lua=$(sysbench_lua "$WRITE_WORKLOAD")
  printf "preflight: %s %sGiB, label %s\n" "$FS" "$SIZE_GIB" "$LABEL"
  if [ "$(uname -s)" = Linux ]; then
    note PASS "Linux kernel $(uname -r)"
  else
    note FAIL "not Linux ($(uname -s)); branchctl needs Linux"
    failures=$((failures + 1))
  fi
  if [ "$(id -u)" -eq 0 ]; then
    note PASS "running as root"
  else
    note FAIL "branchctl needs root; run with sudo"
    failures=$((failures + 1))
  fi
  if [ -n "$MDB_BRANCHCTL" ] && [ -x "$MDB_BRANCHCTL" ]; then
    note PASS "branchctl: $MDB_BRANCHCTL"
  else
    note FAIL "branchctl not found; build it (cargo build --release --locked) or pass --branchctl"
    failures=$((failures + 1))
  fi
  if [ -f "$MDB_ROOT/state/fs.env" ]; then
    note PASS "prepared filesystem state: $MDB_ROOT/state/fs.env"
  else
    note FAIL "no prepared filesystem; run prepare_fs.sh --fs $FS --size $SIZE_GIB"
    failures=$((failures + 1))
  fi
  if [ -d "$LAB_ROOT" ]; then
    note FAIL "lab root exists: $LAB_ROOT (remove with prepare_fs.sh --force-remove --drop-lab)"
    failures=$((failures + 1))
  else
    note PASS "lab root is free: $LAB_ROOT"
  fi
  if [ -f "$lua" ]; then
    note PASS "sysbench workload: $lua"
  else
    note FAIL "no sysbench workload at $lua"
    failures=$((failures + 1))
  fi
  if command -v sysbench >/dev/null 2>&1; then
    note PASS "sysbench: $(sysbench --version 2>/dev/null | head -n 1)"
  else
    note FAIL "sysbench is not installed"
    failures=$((failures + 1))
  fi
  if pgrep -x sysbench >/dev/null 2>&1; then
    note FAIL "another sysbench process is running"
    failures=$((failures + 1))
  else
    note PASS "no sysbench is running"
  fi
  if python3 "$MDB_BENCH_DIR/measure.py" versions \
    --server "$MDB_SERVER" --install-db "$MDB_INSTALL_DB" --client "$MDB_CLIENT" >/dev/null 2>&1; then
    note PASS "MariaDB binaries: $MDB_SERVER, $MDB_CLIENT"
  else
    note FAIL "MariaDB binaries are missing, untrusted or of different versions (run measure.py versions)"
    failures=$((failures + 1))
  fi
  if [ "$FILL_MODE" = dump ]; then
    if [ -n "$DUMP_FILE" ] && [ -r "$DUMP_FILE" ]; then
      note PASS "dump file: $DUMP_FILE"
    else
      note FAIL "--fill dump needs a readable --dump-file"
      failures=$((failures + 1))
    fi
  fi
  if [ "$failures" -gt 0 ]; then
    printf "preflight: %s failure(s)\n" "$failures"
    return 1
  fi
  printf "preflight: ok\n"
  return 0
}

# ------------------------------------------------------------------ plan

print_plan() {
  local run
  printf "dry run: nothing below is executed\n"
  printf "\n  filesystem  %s, lab image %s GiB, outer image %s GiB\n" "$FS" "$SIZE_GIB" "$OUTER_GIB"
  printf "  root        %s\n" "$MDB_ROOT"
  printf "  mount       %s\n" "$MOUNTPOINT"
  printf "  lab         %s\n" "$LAB_ROOT"
  printf "  artifacts   %s/%s\n" "$ARTIFACTS_DIR" "$LABEL"
  printf "  branchctl   %s\n" "${MDB_BRANCHCTL:-<not found>}"
  printf "  fill        %s, %s tables x %s rows, %s thread(s)\n" \
    "$FILL_MODE" "$TABLES" "$TABLE_SIZE" "$FILL_THREADS"
  printf "  write       %s, %ss, %s thread(s), seed %s\n" \
    "$WRITE_WORKLOAD" "$WRITE_SECONDS" "$WRITE_THREADS" "$RAND_SEED"
  printf "  runs        %s\n" "$RUNS"
  printf "\n"
  if [ "$DO_PREPARE" -eq 1 ]; then
    printf "DRY: bash %s/prepare_fs.sh --fs %s --size %s --root %s --extra-gib %s\n" \
      "$MDB_SCRIPT_DIR" "$FS" "$SIZE_GIB" "$MDB_ROOT" "$EXTRA_GIB"
  fi
  if [ "$FILL_MODE" = dump ]; then
    printf "DRY: restore %s into %s\n" "$DUMP_FILE" "$BENCH_DB"
  else
    printf "DRY: sysbench %s ... --threads %s prepare\n" "$(sysbench_lua "$WRITE_WORKLOAD")" "$FILL_THREADS"
  fi
  printf "DRY: probe space (after-fill)\n"
  if [ "$DO_BASELINE" = on ]; then
    printf "DRY: sysbench ... --threads %s --time %ss run on main (baseline)\n" "$WRITE_THREADS" "$WRITE_SECONDS"
  fi
  if [ "$DO_BACKUP_STAGE" = on ]; then
    printf "DRY: measure.py backup-stage on main (START / BLOCK_COMMIT / END)\n"
  fi
  run=1
  while [ "$run" -le "$RUNS" ]; do
    printf "DRY: run %s: watch snapshot of main, probe, branch create, probe, restart, write %ss, probe\n" \
      "$run" "$WRITE_SECONDS"
    run=$((run + 1))
  done
  if [ "$MDB_KEEP" -eq 1 ]; then
    printf "DRY: stop instances, keep lab and mount (--keep)\n"
  else
    printf "DRY: stop instances, unmount lab, remove lab, unmount filesystem\n"
  fi
  if [ "$DO_SUMMARY" -eq 1 ]; then
    printf "DRY: python3 %s/summarize.py %s/%s\n" "$MDB_SCRIPT_DIR" "$ARTIFACTS_DIR" "$LABEL"
  fi
}

# ----------------------------------------------------------------- phases

phase_fill() {
  local socket start
  socket=$1
  if [ "$FILL_MODE" = sysbench ]; then
    start=$(mb_now_ms)
    mb_sysbench "$socket" "$ARTIFACT_DIR/fill.txt" "--threads=$FILL_THREADS" prepare || return 1
    if ! mb_is_dry; then mb_metric fill fill_ms "$(mb_elapsed_ms "$start")" ms; fi
  else
    if [ ! -r "$DUMP_FILE" ]; then mb_die "cannot read dump file: $DUMP_FILE"; fi
    start=$(mb_now_ms)
    mb_sql_file "$socket" "$DUMP_FILE" || return 1
    if ! mb_is_dry; then mb_metric fill fill_ms "$(mb_elapsed_ms "$start")" ms; fi
  fi
  fill_facts "$socket"
}

phase_write() { # socket logfile phase prefix
  local socket=$1 logfile=$2 phase=$3 prefix=$4
  start_sampler ts
  if ! mb_sysbench "$socket" "$logfile" "--threads=$WRITE_THREADS" "--time=$WRITE_SECONDS" run; then
    stop_sampler
    return 1
  fi
  stop_sampler
  parse_sysbench "$logfile" "$phase" "$prefix"
  return 0
}

phase_backup_stage() {
  local socket
  socket=$(main_socket)
  if mb_is_dry; then
    printf "DRY: measure.py backup-stage --socket %s\n" "$socket"
    return 0
  fi
  mb_log "BACKUP STAGE reference on main"
  if ! python3 "$MDB_BENCH_DIR/measure.py" backup-stage \
    --csv "$MDB_CSV" --label "$MDB_LABEL" --run 0 \
    --fs "$MDB_FS" --size "$MDB_SIZE_GIB" \
    --socket "$socket" --client "$MDB_CLIENT" --user "$MDB_USER" --run-as "$MDB_USER"; then
    mb_warn "the BACKUP STAGE reference could not be measured"
  fi
}

stall_setup() { # socket
  local socket=$1 sqlfile=$ARTIFACT_DIR/probe-setup.sql
  if mb_is_dry; then
    printf "DRY: create probe.t and probe.run on %s\n" "$socket"
    return 0
  fi
  cat >"$sqlfile" <<'SQL'
CREATE DATABASE IF NOT EXISTS probe;
CREATE TABLE IF NOT EXISTS probe.t (id BIGINT AUTO_INCREMENT PRIMARY KEY, sid INT NOT NULL, w INT NOT NULL, t DATETIME(6) NOT NULL, KEY (w, sid, t)) ENGINE=InnoDB;
DROP PROCEDURE IF EXISTS probe.run;
DELIMITER $$
CREATE PROCEDURE probe.run(IN p_sid INT, IN p_w INT, IN p_ms INT)
BEGIN
  DECLARE v_end DATETIME(6);
  SET v_end = SYSDATE(6) + INTERVAL (p_ms * 1000) MICROSECOND;
  WHILE SYSDATE(6) < v_end DO
    INSERT INTO probe.t (sid, w, t) VALUES (p_sid, p_w, SYSDATE(6));
    DO SLEEP(0.002);
  END WHILE;
END$$
DELIMITER ;
SQL
  mb_sql_file "$socket" "$sqlfile"
}

stall_probe_loop() { # socket sid window deadline_us
  local socket=$1 sid=$2 window=$3 deadline=$4 now left
  while :; do
    now=${EPOCHREALTIME/[.,]/}
    left=$(((deadline - now) / 1000))
    if [ "$left" -le 50 ]; then break; fi
    runuser -u "$MDB_USER" -- "$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$socket" \
      "--user=$MDB_USER" --skip-reconnect --connect-timeout=2 \
      -e "CALL probe.run($sid, $window, $left)" >/dev/null 2>&1 || sleep 0.02
  done
}

stall_window() { # run kind mode name
  local run=$1 kind=$2 mode=$3 name=$4 phase window deadline socket run_dir
  local -a pids cmd
  local sid start rc=0 errfile line v1 v2 gap
  STALL_COUNTER=$((STALL_COUNTER + 1))
  window=$STALL_COUNTER
  phase=stall-$kind-$mode
  run_dir=$ARTIFACT_DIR/run-$run
  mkdir -p "$run_dir"
  socket=$(main_socket)
  errfile=$run_dir/$kind-$mode.err
  case $kind in
    snapshot) cmd=("$MDB_BRANCHCTL" --root "$LAB_ROOT" snapshot "$name" --from main) ;;
    branch) cmd=("$MDB_BRANCHCTL" --root "$LAB_ROOT" branch create "$name" --from main) ;;
  esac
  if [ "$mode" = online ]; then cmd+=(--online); fi
  if [ "$mode" = control ]; then cmd=(true); fi
  mb_log "run $run: stall window $window ($kind/$mode)"
  deadline=$(( ${EPOCHREALTIME/[.,]/} + STALL_WINDOW * 1000000 ))
  pids=()
  sid=1
  while [ "$sid" -le "$STALL_PROBES" ]; do
    stall_probe_loop "$socket" "$sid" "$window" "$deadline" &
    pids+=("$!")
    sid=$((sid + 1))
  done
  mb_sysbench "$socket" "$run_dir/sysbench-$kind-$mode.txt" "--threads=$WRITE_THREADS" \
    "--time=$STALL_WINDOW" "--rate=$STALL_RATE" --mysql-ignore-errors=all run >/dev/null 2>&1 &
  pids+=("$!")
  sleep "$STALL_PRE"
  start=$(mb_now_ms)
  if "${cmd[@]}" >"$run_dir/$kind-$mode.out" 2>"$errfile"; then rc=0; else rc=$?; fi
  mb_metric "$phase" cmd_ms "$(mb_elapsed_ms "$start")" ms
  mb_metric "$phase" cmd_rc "$rc" code
  wait "${pids[@]}" || true
  line=$(grep -E 'online backup lock wait' "$errfile" | tail -n 1 || true)
  if [ -n "$line" ]; then
    v1=$(printf "%s" "$line" | sed -E 's/.*lock wait: ([0-9]+) ms.*/\1/')
    v2=$(printf "%s" "$line" | sed -E 's/.*held through snapshot\/release: ([0-9]+) ms.*/\1/')
    mb_metric "$phase" lock_wait_ms "$v1" ms
    mb_metric "$phase" lock_held_ms "$v2" ms
  fi
  line=$(grep -E 'offline shutdown/snapshot/restart' "$errfile" | tail -n 1 || true)
  if [ -n "$line" ]; then
    v1=$(printf "%s" "$line" | sed -E 's/.*restart: ([0-9]+) ms.*/\1/')
    mb_metric "$phase" offline_cycle_ms "$v1" ms
  fi
  gap=$(mb_sql "$socket" "SELECT MAX(g) / 1000, SUM(g > 100000), SUM(g > 20000), COUNT(*) FROM (SELECT TIMESTAMPDIFF(MICROSECOND, LAG(t) OVER (PARTITION BY sid ORDER BY t), t) AS g FROM probe.t WHERE w = $window) x")
  mb_metric "$phase" stall_max_gap_ms "$(printf "%s" "$gap" | cut -f1)" ms
  mb_metric "$phase" stall_gaps_over_100ms "$(printf "%s" "$gap" | cut -f2)" count
  mb_metric "$phase" stall_gaps_over_20ms "$(printf "%s" "$gap" | cut -f3)" count
  mb_metric "$phase" probe_rows "$(printf "%s" "$gap" | cut -f4)" count
  python3 - "$run_dir/sysbench-$kind-$mode.txt" "$MDB_CSV" "$MDB_LABEL" "$run" "$phase" "$MDB_FS" "$MDB_SIZE_GIB" <<'PY'
import re, sys, datetime
log, csv, label, run, phase, fs, size = sys.argv[1:8]
tps = []
for line in open(log, errors="replace"):
    m = re.search(r"\] thds: \d+ tps: ([0-9.]+)", line)
    if m:
        tps.append(float(m.group(1)))
if tps:
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    with open(csv, "a") as f:
        f.write("%s,%s,%s,%s,sysbench_min_tps_1s,%.2f,tps,%s,%s,\n" % (ts, label, run, phase, min(tps), fs, size))
        f.write("%s,%s,%s,%s,sysbench_zero_seconds,%d,count,%s,%s,\n" % (ts, label, run, phase, sum(1 for t in tps if t == 0), fs, size))
PY
  if [ "$kind" = branch ] && [ "$mode" != control ]; then
    BRANCHES+=("$name")
    mb_run "$MDB_BRANCHCTL" --root "$LAB_ROOT" stop "$name" >/dev/null 2>"$run_dir/stop-$name.err" || mb_warn "could not stop $name: $(head -n 2 "$run_dir/stop-$name.err" | tr '\n' ' ')"
  fi
}

phase_stall_run() { # run_number
  local run=$1 kind mode
  MDB_RUN=$run
  for kind in snapshot branch; do
    for mode in ${STALL_MODES//,/ }; do
      stall_window "$run" "$kind" "$mode" "${kind:0:1}${run}${mode}" || return 1
    done
  done
  return 0
}

phase_run() { # run_number
  local run=$1 run_dir snap branch socket pidfile datadir_main datadir_branch snap_dir
  MDB_RUN=$run
  run_dir=$ARTIFACT_DIR/run-$run
  snap=s$run
  branch=b$run
  if ! mb_is_dry; then mkdir -p "$run_dir"; fi
  datadir_main=$(mb_lab_field main datadir)
  datadir_branch=$LAB_ROOT/fs/instances/$branch
  snap_dir=$LAB_ROOT/fs/snapshots/$snap
  pidfile=$(main_pidfile)

  socket=$(main_socket)
  mb_log "run $run: offline snapshot $snap of main"
  mb_watch snapshot snapshot "$socket" "$pidfile" "$run_dir/snapshot.json" -- \
    "$MDB_BRANCHCTL" --root "$LAB_ROOT" snapshot "$snap" --from main || return 1
  probe_space after-snapshot "main=$datadir_main" "snapshot=$snap_dir" || return 1

  mb_log "run $run: offline branch $branch from main"
  mb_watch branch branch "$socket" "$pidfile" "$run_dir/branch.json" -- \
    "$MDB_BRANCHCTL" --root "$LAB_ROOT" branch create "$branch" --from main || return 1
  BRANCHES+=("$branch")
  datadir_branch=$(mb_lab_field "$branch" datadir)
  socket=$(instance_socket "$branch")
  pidfile=$(instance_pidfile "$branch")
  probe_space after-branch "main=$datadir_main" "snapshot=$snap_dir" "branch=$datadir_branch" || return 1

  if [ "$DO_RESTART_PROBE" = on ]; then
    mb_log "run $run: cold restart of $branch"
    mb_timed startup branch_stop_ms "$MDB_BRANCHCTL" --root "$LAB_ROOT" stop "$branch" || return 1
    mb_timed startup branch_start_ms "$MDB_BRANCHCTL" --root "$LAB_ROOT" start "$branch" || return 1
  fi

  mb_log "run $run: write load on $branch"
  phase_write "$socket" "$run_dir/sysbench-branch.txt" write write_branch || return 1
  probe_space after-write "main=$datadir_main" "snapshot=$snap_dir" "branch=$datadir_branch" || return 1
  return 0
}

lab_init_then_fill() {
  local socket
  lab_init || return 1
  socket=$(main_socket) || return 1
  if ! lab_running main; then mb_die "main is not running after init; see $ARTIFACT_DIR/lab-init.err"; fi
  create_database "$socket" || return 1
  mb_log "fill: $FILL_MODE"
  phase_fill "$socket" || return 1
  if [ -n "$STALL_MODES" ]; then stall_setup "$socket" || return 1; fi
  probe_space after-fill "main=$(mb_lab_field main datadir)" || return 1
  if [ "$DO_BASELINE" = on ] && [ "$FILL_MODE" = sysbench ]; then
    if [ "$BASELINE_WARMUP_SECONDS" -gt 0 ]; then
      # The baseline runs right after the fill, with a cold buffer pool; a branch
      # starts warm. Warm the pool with an unrecorded write pass first.
      mb_log "baseline warm-up write load on main (${BASELINE_WARMUP_SECONDS}s, not recorded)"
      if ! mb_sysbench "$socket" "$ARTIFACT_DIR/sysbench-warmup.txt" "--threads=$WRITE_THREADS" "--time=$BASELINE_WARMUP_SECONDS" run; then
        return 1
      fi
    fi
    mb_log "baseline write load on main"
    phase_write "$socket" "$ARTIFACT_DIR/sysbench-baseline.txt" baseline write_baseline || return 1
    probe_space after-baseline "main=$(mb_lab_field main datadir)" || return 1
  else
    mb_log "baseline write load skipped"
  fi
}

# ------------------------------------------------------------------ main

main() {
  local rc run requested_fs requested_size
  MDB_LABEL=$LABEL
  MDB_FS=$FS
  MDB_SIZE_GIB=$SIZE_GIB
  MDB_RUN=0

  if [ "$CHECK_ONLY" -eq 1 ]; then
    preflight
    return $?
  fi

  if mb_is_dry; then
    print_plan
    return 0
  fi

  mb_require_root
  mb_require_cmd flock "util-linux"
  mb_require_cmd runuser "util-linux"
  require_sysbench_lua
  if [ -z "$MDB_BRANCHCTL" ] || [ ! -x "$MDB_BRANCHCTL" ]; then
    mb_die "branchctl not found: build it with cargo build --release --locked and pass --branchctl"
  fi

  if [ "$DO_PREPARE" -eq 1 ]; then
    mb_run bash "$MDB_SCRIPT_DIR/prepare_fs.sh" --fs "$FS" --size "$SIZE_GIB" \
      --root "$MDB_ROOT" --extra-gib "$EXTRA_GIB" --min-free-gib "$MIN_FREE_GIB"
  fi
  requested_fs=$FS
  requested_size=$SIZE_GIB
  mb_state_load
  if [ "$FS" != "$requested_fs" ] || [ "$SIZE_GIB" != "$requested_size" ]; then
    mb_die "prepared filesystem is $FS ${SIZE_GIB}GiB but this run asks for $requested_fs ${requested_size}GiB; run prepare_fs.sh for that pair or drop --no-prepare"
  fi
  MDB_FS=$FS
  MDB_SIZE_GIB=$SIZE_GIB
  if [ -d "$LAB_ROOT" ]; then
    mb_die "lab root already exists: $LAB_ROOT; inspect it, then remove it with prepare_fs.sh --force-remove --drop-lab"
  fi

  mkdir -p "$MDB_ROOT/locks"
  exec 9>"$MDB_ROOT/locks/bench.lock"
  if ! flock -n 9; then
    mb_die "another branching run holds $MDB_ROOT/locks/bench.lock"
  fi

  ARTIFACT_DIR=$ARTIFACTS_DIR/$LABEL
  prepare_artifact_dir "$ARTIFACT_DIR"
  trap cleanup EXIT INT TERM

  mb_meta_set label "$LABEL"
  mb_meta_set fs "$FS"
  mb_meta_set size_gib "$SIZE_GIB"
  mb_meta_set outer_gib "$OUTER_GIB"
  mb_meta_set runs "$RUNS"
  mb_meta_set image "$IMAGE"
  mb_meta_set mountpoint "$MOUNTPOINT"
  mb_meta_set lab_root "$LAB_ROOT"
  mb_meta_set branchctl "$MDB_BRANCHCTL"
  mb_meta_set branchctl_version "$("$MDB_BRANCHCTL" --version 2>/dev/null | head -n 1)"
  mb_meta_set mariadb_server "$MDB_SERVER"
  mb_meta_set mariadb_client "$MDB_CLIENT"
  mb_meta_set mariadb_version "$("$MDB_SERVER" --no-defaults --version 2>/dev/null | head -n 1)"
  mb_meta_set mariadb_user "$MDB_USER"
  mb_meta_set sysbench_version "$(sysbench --version 2>/dev/null | head -n 1)"
  mb_meta_set fill_mode "$FILL_MODE"
  mb_meta_set tables "$TABLES"
  mb_meta_set table_size "$TABLE_SIZE"
  mb_meta_set fill_threads "$FILL_THREADS"
  mb_meta_set write_workload "$WRITE_WORKLOAD"
  mb_meta_set write_seconds "$WRITE_SECONDS"
  mb_meta_set baseline_warmup_seconds "$BASELINE_WARMUP_SECONDS"
  mb_meta_set write_threads "$WRITE_THREADS"
  mb_meta_set rand_seed "$RAND_SEED"
  mb_meta_set started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mb_meta_set kernel "$(uname -r)"
  mb_meta_set cpu_count "$(nproc 2>/dev/null || echo unknown)"
  mb_csv_init "$ARTIFACT_DIR/metrics.csv"

  mb_log "start: $FS ${SIZE_GIB}GiB, $RUNS runs, label $LABEL"
  probe_space before-fill

  rc=0
  if ! lab_init_then_fill; then rc=1; fi
  if [ "$rc" -eq 0 ] && [ "$DO_BACKUP_STAGE" = on ]; then phase_backup_stage || rc=1; fi
  run=1
  while [ "$run" -le "$RUNS" ] && [ "$rc" -eq 0 ]; do
    if [ -n "$STALL_MODES" ]; then
      if ! phase_stall_run "$run"; then rc=1; break; fi
    elif ! phase_run "$run"; then rc=1; break; fi
    run=$((run + 1))
  done

  MDB_RUN=0
  mb_meta_set finished_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ "$rc" -eq 0 ]; then
    mb_meta_set status ok
  else
    mb_meta_set status failed
  fi
  mb_meta_flush || mb_warn "could not write meta.json"

  stop_sampler
  copy_diagnostics
  stop_lab_instances
  "$MDB_BRANCHCTL" --root "$LAB_ROOT" unmount >/dev/null 2>"$ARTIFACT_DIR/unmount.err" || mb_warn "branchctl unmount failed: $(head -n 2 "$ARTIFACT_DIR/unmount.err" | tr '\n' ' ')"
  if [ "$MDB_KEEP" -eq 0 ]; then
    remove_lab
    unmount_fs
  else
    mb_log "--keep: lab and mount retained at $LAB_ROOT"
  fi

  if [ "$DO_SUMMARY" -eq 1 ]; then
    if ! python3 "$MDB_SCRIPT_DIR/summarize.py" "$ARTIFACT_DIR"; then
      mb_warn "summarize.py failed; raw CSV is in $ARTIFACT_DIR/metrics.csv"
    fi
  fi

  printf "\nartifacts: %s\n" "$ARTIFACT_DIR" >&2
  if [ "$rc" -eq 0 ]; then
    mb_log "done: $FS ${SIZE_GIB}GiB, $RUNS runs"
  else
    mb_log "done with failures; see $ARTIFACT_DIR/run.log"
  fi
  return "$rc"
}

MDB_BRANCHCTL=$(find_branchctl)
main "$@"