#!/usr/bin/env bash
# run_raw_branch.sh - measure Btrfs CoW branching without branchctl.
#
# Why this exists: the raw mode needs neither cargo nor branchctl, whose online
# path demands exactly MariaDB 13.2.2 (built from the 13.2 branch, see
# build_mariadb_13_2.sh). The raw mode
# measures the two costs the online path is really about, on the stand that
# does exist: a Btrfs subvolume snapshot of a MariaDB datadir and the start of
# a second mariadbd on that snapshot until it accepts connections. It is not a
# replacement for run_branch_bench.sh: branchctl does read-only snapshot +
# reflink clone + start, while this script times one writable snapshot + start,
# so its numbers are a lower bound and must not be compared with branch_cmd_ms.
#
# Method (one scenario, --runs repetitions):
#   1. fallocate a loop image, mkfs.btrfs, losetup, mount under --root;
#   2. stop cdc-bench-replica, docker cp its datadir into a Btrfs subvolume,
#      start the container again. A stopped server is the only consistent copy
#      this host can make without extra tooling; mariadb-backup would need the
#      backup tooling inside a second image and a restore step, and the copy is
#      still offline. The container downtime is measured and reported;
#   3. boot the copy once with the host mariadbd, create a small InnoDB sysbench
#      fixture and an empty table for the fixed-row write, then shut it down;
#   4. per run: timed writable snapshot, second mariadbd on the snapshot, poll
#      the socket until it answers, insert --space-rows rows, run sysbench, and
#      measure btrfs filesystem du before and after each write step;
#   5. during sysbench, probe the live replica with SELECT 1 through docker exec
#      and compare its latency with the same probe taken before the load.
#
# Artifacts: bench/branching/artifacts/<label>/{metrics.csv,summary.md,meta.*,
# run.log,run-N/}. The script never removes anything outside --root.

set -euo pipefail

PROG=${0##*/}
RAW_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export MDB_DEFAULT_ROOT=${MDB_DEFAULT_ROOT:-/var/tmp/branch-raw}
export MDB_ARTIFACTS_ROOT=${MDB_ARTIFACTS_ROOT:-"$RAW_SCRIPT_DIR/artifacts"}
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/common.sh
. "$RAW_SCRIPT_DIR/lib/common.sh"

# A separate marker and text keep the raw root distinct from the branchctl lab
# root, even though both use the same safety helpers from lib/common.sh.
MDB_ROOT_MARKER=.branch-raw-root
MDB_MARKER_TEXT="branch-raw root v1"

SIZE_GIB=1
RUNS=3
LABEL=
ARTIFACTS_DIR=$MDB_ARTIFACTS_ROOT
CONTAINER=${MDB_RAW_CONTAINER:-cdc-bench-replica}
DATADIR_SRC=
SERVER_SET=0
CLIENT_SET=0
MDB_USER=${MDB_USER:-mysql}

TABLES=2
TABLE_SIZE=20000
SPACE_ROWS=20000
BENCH_DB=raw_branch
WRITE_WORKLOAD=oltp_write_only
WRITE_SECONDS=10
WRITE_THREADS=4
SYSBENCH_LUA_DIR=/usr/share/sysbench
PROBE_SECONDS=3
READY_TIMEOUT=120
FORCE_LABEL=0
CHECK_ONLY=0

CONTAINER_STOPPED=0
ACTIVE_PID=
ACTIVE_RUNDIR=
LAST_SOCKET=
LAST_START_MS=
LAST_START_AT=
CONTAINER_STOP_AT=
DATADIR_BYTES=

usage() {
  cat <<USAGE
Usage: $PROG [options]

Measures Btrfs CoW branching without branchctl: a writable subvolume snapshot
of a copy of the cdc-bench-replica datadir, the start of a second mariadbd on
that snapshot, the space a fixed write adds and the write/degradation numbers.

Required preconditions: Linux, root, btrfs-progs, docker with a running
$CONTAINER container, host MariaDB server and client of the same version as
the container (13.2.1 on the local stand), the mysql service account and
sysbench. The host binaries are the same ones branchctl would use; see
README.md section 5.1 for installing or extracting them.

Core options:
  --size-gib N          size of the Btrfs loop image in GiB (default 1)
  --runs N              repetitions of snapshot + start + write (default 3)
  --label NAME          artifact directory name (default raw-<size>g-<utc>)
  --root DIR            work root (default /var/tmp/branch-raw)
  --keep                keep the mounted image and every snapshot for review
  --dry-run             print the plan and the commands, change nothing

Stand and fixture:
  --container NAME      Docker container with the source datadir (default cdc-bench-replica)
  --datadir-src DIR     copy the datadir from DIR instead of docker (container untouched)
  --server PATH         mariadbd binary (default: auto-detect, then /usr/sbin/mariadbd)
  --client PATH         mariadb client (default: auto-detect, then /usr/bin/mariadb)
  --mariadb-user NAME   service account for the branch instances (default mysql)
  --tables N            sysbench tables in the InnoDB fixture (default 2)
  --table-size N        rows in every sysbench table (default 20000)
  --space-rows N        fixed rows written per run for the space delta (default 20000)
  --write-workload W    sysbench oltp workload (default oltp_write_only)
  --write-seconds N     sysbench measurement window (default 10)
  --write-threads N     sysbench threads (default 4)
  --sysbench-lua-dir D  directory with the sysbench lua scripts (/usr/share/sysbench)
  --probe-seconds N     baseline SELECT 1 probe on the live replica (default 3)
  --ready-timeout N     seconds to wait for a socket (default 120)

Other:
  --check               verify preconditions, change nothing
  --force-label         replace artifacts for the same label
  --verbose             log every command
  -h, --help            this help

Examples:
  sudo bash $PROG --size-gib 20 --runs 3 --label raw-btrfs-20g
  sudo bash $PROG --size-gib 1 --runs 1 --dry-run
  sudo bash $PROG --size-gib 20 --check

The script stops $CONTAINER for the datadir copy. The downtime is measured
and written to metrics.csv as prepare.stand_downtime_ms; the container is
started again even when the run fails. This is a measurement of snapshot and
second-base cost, not a branchctl replacement; see README.md section 5.4.

Exit codes: 0 ok, 1 failure, 2 usage error.
USAGE
}

# ---------------------------------------------------------------- arguments

while [ $# -gt 0 ]; do
  case $1 in
    --size-gib) shift; SIZE_GIB=${1:-}; [ -n "$SIZE_GIB" ] || mb_usage_error "--size-gib needs a value" ;;
    --size-gib=*) SIZE_GIB=${1#*=} ;;
    --runs) shift; RUNS=${1:-}; [ -n "$RUNS" ] || mb_usage_error "--runs needs a value" ;;
    --runs=*) RUNS=${1#*=} ;;
    --label) shift; LABEL=${1:-}; [ -n "$LABEL" ] || mb_usage_error "--label needs a value" ;;
    --label=*) LABEL=${1#*=} ;;
    --root) shift; MDB_ROOT=${1:-}; [ -n "$MDB_ROOT" ] || mb_usage_error "--root needs a path" ;;
    --root=*) MDB_ROOT=${1#*=} ;;
    --container) shift; CONTAINER=${1:-}; [ -n "$CONTAINER" ] || mb_usage_error "--container needs a name" ;;
    --container=*) CONTAINER=${1#*=} ;;
    --datadir-src) shift; DATADIR_SRC=${1:-}; [ -n "$DATADIR_SRC" ] || mb_usage_error "--datadir-src needs a path" ;;
    --datadir-src=*) DATADIR_SRC=${1#*=} ;;
    --server) shift; MDB_SERVER=${1:-}; SERVER_SET=1; [ -n "$MDB_SERVER" ] || mb_usage_error "--server needs a path" ;;
    --server=*) MDB_SERVER=${1#*=}; SERVER_SET=1 ;;
    --client) shift; MDB_CLIENT=${1:-}; CLIENT_SET=1; [ -n "$MDB_CLIENT" ] || mb_usage_error "--client needs a path" ;;
    --client=*) MDB_CLIENT=${1#*=}; CLIENT_SET=1 ;;
    --mariadb-user) shift; MDB_USER=${1:-}; [ -n "$MDB_USER" ] || mb_usage_error "--mariadb-user needs a name" ;;
    --mariadb-user=*) MDB_USER=${1#*=} ;;
    --tables) shift; TABLES=${1:-}; [ -n "$TABLES" ] || mb_usage_error "--tables needs a value" ;;
    --tables=*) TABLES=${1#*=} ;;
    --table-size) shift; TABLE_SIZE=${1:-}; [ -n "$TABLE_SIZE" ] || mb_usage_error "--table-size needs a value" ;;
    --table-size=*) TABLE_SIZE=${1#*=} ;;
    --space-rows) shift; SPACE_ROWS=${1:-}; [ -n "$SPACE_ROWS" ] || mb_usage_error "--space-rows needs a value" ;;
    --space-rows=*) SPACE_ROWS=${1#*=} ;;
    --write-workload) shift; WRITE_WORKLOAD=${1:-}; [ -n "$WRITE_WORKLOAD" ] || mb_usage_error "--write-workload needs a value" ;;
    --write-workload=*) WRITE_WORKLOAD=${1#*=} ;;
    --write-seconds) shift; WRITE_SECONDS=${1:-}; [ -n "$WRITE_SECONDS" ] || mb_usage_error "--write-seconds needs a value" ;;
    --write-seconds=*) WRITE_SECONDS=${1#*=} ;;
    --write-threads) shift; WRITE_THREADS=${1:-}; [ -n "$WRITE_THREADS" ] || mb_usage_error "--write-threads needs a value" ;;
    --write-threads=*) WRITE_THREADS=${1#*=} ;;
    --sysbench-lua-dir) shift; SYSBENCH_LUA_DIR=${1:-}; [ -n "$SYSBENCH_LUA_DIR" ] || mb_usage_error "--sysbench-lua-dir needs a path" ;;
    --sysbench-lua-dir=*) SYSBENCH_LUA_DIR=${1#*=} ;;
    --probe-seconds) shift; PROBE_SECONDS=${1:-}; [ -n "$PROBE_SECONDS" ] || mb_usage_error "--probe-seconds needs a value" ;;
    --probe-seconds=*) PROBE_SECONDS=${1#*=} ;;
    --ready-timeout) shift; READY_TIMEOUT=${1:-}; [ -n "$READY_TIMEOUT" ] || mb_usage_error "--ready-timeout needs a value" ;;
    --ready-timeout=*) READY_TIMEOUT=${1#*=} ;;
    --check) CHECK_ONLY=1 ;;
    --dry-run) MDB_DRY_RUN=1 ;;
    --keep) MDB_KEEP=1 ;;
    --force-label) FORCE_LABEL=1 ;;
    --verbose) MDB_VERBOSE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) mb_usage_error "unknown argument: $1" ;;
  esac
  shift
done

mb_require_range "$SIZE_GIB" "--size-gib" 1 1024
mb_require_range "$RUNS" "--runs" 1 100
mb_require_range "$TABLES" "--tables" 1 64
mb_require_range "$TABLE_SIZE" "--table-size" 1 10000000
mb_require_range "$SPACE_ROWS" "--space-rows" 1 1000000
mb_require_range "$WRITE_SECONDS" "--write-seconds" 1 3600
mb_require_range "$WRITE_THREADS" "--write-threads" 1 256
mb_require_range "$PROBE_SECONDS" "--probe-seconds" 1 300
mb_require_range "$READY_TIMEOUT" "--ready-timeout" 5 1800
mb_require_choice "$WRITE_WORKLOAD" "--write-workload" oltp_write_only oltp_read_write oltp_read_only oltp_update_index oltp_update_non_index oltp_insert
case $BENCH_DB in
  ""|*[!A-Za-z0-9_]*) mb_usage_error "database name must match [A-Za-z0-9_] (got $BENCH_DB)" ;;
esac

if [ -z "$LABEL" ]; then
  LABEL="raw-btrfs-${SIZE_GIB}g-$(date -u +%Y%m%dT%H%M%SZ)"
fi
mb_require_label "$LABEL"

case $MDB_ROOT in
  /) mb_usage_error "--root must not be /";;
  /tmp|/var|/var/tmp|/usr|/etc|/home|/root|/opt) mb_usage_error "--root must be a dedicated directory, not $MDB_ROOT";;
esac
MDB_ROOT=${MDB_ROOT%/}
if [ "$MDB_ROOT" = / ]; then mb_usage_error "--root must be a dedicated directory, not /"; fi
case $MDB_ROOT in
  "") mb_usage_error "--root must not be empty";;
  *[[:space:]]*) mb_usage_error "--root must not contain whitespace";;
  /*) ;;
  *) mb_usage_error "--root must be absolute";;
esac
case $ARTIFACTS_DIR in
  /*) ;;
  *) mb_usage_error "MDB_ARTIFACTS_ROOT must be absolute";;
esac

SIZE_BYTES=$((SIZE_GIB * 1024 * 1024 * 1024))
IMAGE=$MDB_ROOT/images/raw-${SIZE_GIB}g.img
MOUNTPOINT=$MDB_ROOT/mnt/raw-${SIZE_GIB}g
MAIN_DIR=$MOUNTPOINT/main
SNAPS_DIR=$MOUNTPOINT/snapshots
RUNROOT=$MDB_ROOT/run
STATE_FILE=$MDB_ROOT/state/raw.env
LOCK_FILE=$MDB_ROOT/locks/raw.lock
ARTIFACT_DIR=$ARTIFACTS_DIR/$LABEL

# unix socket paths are limited to 107 bytes on Linux; keep a margin.
LONGEST_SOCKET=$RUNROOT/main/mysqld.sock
LONGEST_RUN_SOCKET=$RUNROOT/r$RUNS/mysqld.sock
if [ "${#LONGEST_RUN_SOCKET}" -gt "${#LONGEST_SOCKET}" ]; then LONGEST_SOCKET=$LONGEST_RUN_SOCKET; fi
if [ "${#LONGEST_SOCKET}" -ge 100 ]; then
  mb_usage_error "--root is too long for unix sockets (${#LONGEST_SOCKET} bytes at $LONGEST_SOCKET); use a shorter --root"
fi

if [ "$MDB_VERBOSE" -eq 1 ]; then mb_log "verbose logging enabled"; fi

# --------------------------------------------------------------- binaries

pick_server() {
  local candidate
  for candidate in /opt/mdb-13.2.1/bin/mariadbd /opt/mariadb-13.2.1/bin/mariadbd /usr/sbin/mariadbd /usr/local/sbin/mariadbd; do
    if [ -x "$candidate" ]; then printf "%s\n" "$candidate"; return 0; fi
  done
  candidate=$(command -v mariadbd 2>/dev/null || true)
  if [ -n "$candidate" ]; then printf "%s\n" "$candidate"; return 0; fi
  printf "%s\n" /usr/sbin/mariadbd
}

pick_client() {
  local candidate
  for candidate in /opt/mdb-13.2.1/bin/mariadb /opt/mariadb-13.2.1/bin/mariadb /usr/bin/mariadb /usr/local/bin/mariadb; do
    if [ -x "$candidate" ]; then printf "%s\n" "$candidate"; return 0; fi
  done
  candidate=$(command -v mariadb 2>/dev/null || true)
  if [ -n "$candidate" ]; then printf "%s\n" "$candidate"; return 0; fi
  printf "%s\n" /usr/bin/mariadb
}

if [ "$SERVER_SET" -eq 0 ]; then MDB_SERVER=$(pick_server); fi
if [ "$CLIENT_SET" -eq 0 ]; then MDB_CLIENT=$(pick_client); fi

# ---------------------------------------------------------------- helpers

have() { command -v "$1" >/dev/null 2>&1; }

require_root() {
  if [ "$(id -u)" -eq 0 ]; then return 0; fi
  printf "%s: needs root for loop devices, mounts and the datadir copy; run: sudo bash %s ...\n" "$PROG" "$0" >&2
  exit 1
}

require_linux() {
  case $(uname -s) in
    Linux) return 0 ;;
    *) printf "%s: this harness runs on Linux only (loop devices, Btrfs, docker); host is %s\n" "$PROG" "$(uname -s)" >&2; exit 1 ;;
  esac
}

mounted() {
  [ -n "$(findmnt -M "$MOUNTPOINT" -n -o SOURCE 2>/dev/null || true)" ]
}

mount_source() { findmnt -M "$MOUNTPOINT" -n -o SOURCE 2>/dev/null || true; }

mount_fstype() { findmnt -M "$MOUNTPOINT" -n -o FSTYPE 2>/dev/null || true; }

loop_for_image() {
  losetup -j "$IMAGE" 2>/dev/null | sed -n "1s/:.*//p"
}

nearest_existing_dir() {
  local dir=$1
  while [ ! -d "$dir" ] && [ "$dir" != / ]; do dir=$(dirname "$dir"); done
  printf "%s\n" "$dir"
}

free_bytes_at() {
  python3 -c "import os,sys; s=os.statvfs(sys.argv[1]); print(s.f_bavail * s.f_frsize)" "$1"
}

server_version() {
  "$1" --no-defaults --version 2>/dev/null | sed -n "s/.*Ver \([0-9][0-9.]*\).*/\1/p" | head -n 1
}

client_version() {
  # Distribution builds print "Distrib 13.2.1", tarballs print
  # "from 13.2.1-MariaDB": accept either, otherwise a perfectly usable client
  # is reported as missing and the whole preflight fails.
  "$1" --no-defaults --version 2>/dev/null | sed -n 's/.*Distrib \([0-9][0-9.]*\).*/\1/p; s/.*from \([0-9][0-9.]*\).*/\1/p' | head -n 1
}

container_server_version() {
  docker exec "$CONTAINER" /usr/sbin/mariadbd --version 2>/dev/null | sed -n "s/.*Ver \([0-9][0-9.]*\).*/\1/p" | head -n 1
}

container_running() {
  [ "$(docker inspect -f "{{.State.Running}}" "$CONTAINER" 2>/dev/null || true)" = true ]
}

sysbench_lua() { printf "%s/%s.lua\n" "$SYSBENCH_LUA_DIR" "$WRITE_WORKLOAD"; }

# ------------------------------------------------------------------- time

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
# ------------------------------------------------------------------- plan

print_plan() {
  local need free_dir
  need=$((2 * SIZE_BYTES + 2 * 1024 * 1024 * 1024))
  free_dir=$(nearest_existing_dir "$MDB_ROOT")
  printf "dry run: nothing below is executed\n"
  printf "  root        %s\n" "$MDB_ROOT"
  printf "  image       %s (%s GiB, preallocated)\n" "$IMAGE" "$SIZE_GIB"
  printf "  mount       %s\n" "$MOUNTPOINT"
  printf "  datadir     docker cp %s:/var/lib/mysql/. -> %s\n" "$CONTAINER" "$MAIN_DIR"
  printf "  server      %s (host; must match the container version)\n" "$MDB_SERVER"
  printf "  client      %s\n" "$MDB_CLIENT"
  printf "  fixture     InnoDB %s, %s tables x %s rows; %s fixed rows per run\n" "$BENCH_DB" "$TABLES" "$TABLE_SIZE" "$SPACE_ROWS"
  printf "  write       sysbench %s, %ss, %s thread(s)\n" "$WRITE_WORKLOAD" "$WRITE_SECONDS" "$WRITE_THREADS"
  printf "  artifacts   %s\n" "$ARTIFACT_DIR"
  printf "  runs        %s\n" "$RUNS"
  printf "\n"
  printf "DRY: check %s bytes free under %s (2*size + 2 GiB)\n" "$need" "$free_dir"
  printf "DRY: mkdir -p %s\n" "$MDB_ROOT"
  printf "DRY: fallocate -l %s %s; mkfs.btrfs -f -L raw-%sg %s\n" "$SIZE_BYTES" "$IMAGE" "$SIZE_GIB" "$IMAGE"
  printf "DRY: losetup --find --show --nooverlap %s; mount -t btrfs -o noatime,nodiratime /dev/loopN %s\n" "$IMAGE" "$MOUNTPOINT"
  printf "DRY: mkdir -p %s\n" "$SNAPS_DIR"
  printf "DRY: docker stop --time 120 %s\n" "$CONTAINER"
  printf "DRY: docker cp %s:/var/lib/mysql/. %s/\n" "$CONTAINER" "$MAIN_DIR"
  printf "DRY: chown -R %s:%s %s; docker start %s; poll SELECT 1\n" "$MDB_USER" "$MDB_USER" "$MAIN_DIR" "$CONTAINER"
  printf "DRY: mariadbd --defaults-file=%s/main/server.cnf --user=%s (boot the copy once)\n" "$RUNROOT" "$MDB_USER"
  printf "DRY: sysbench %s prepare; CREATE/TRUNCATE %s.fixed_rows; SHUTDOWN\n" "$(sysbench_lua)" "$BENCH_DB"
  printf "DRY: per run: btrfs subvolume snapshot %s %s/<label>-run-N\n" "$MAIN_DIR" "$SNAPS_DIR"
  printf "DRY: per run: btrfs filesystem sync %s; start mariadbd on the snapshot and poll its socket\n" "$MOUNTPOINT"
  printf "DRY: per run: INSERT %s rows INTO %s.fixed_rows; btrfs filesystem du before/after\n" "$SPACE_ROWS" "$BENCH_DB"
  printf "DRY: per run: sysbench %s run for %ss; docker exec %s mariadb SELECT 1 before/during\n" "$WRITE_WORKLOAD" "$WRITE_SECONDS" "$CONTAINER"
  if [ "$MDB_KEEP" -eq 1 ]; then
    printf "DRY: stop the second mariadbd; keep the image and every snapshot (--keep)\n"
  else
    printf "DRY: stop the second mariadbd; btrfs subvolume delete every snapshot; unmount and remove the image\n"
  fi
  printf "DRY: write %s/metrics.csv and summary.md\n" "$ARTIFACT_DIR"
}

# -------------------------------------------------------------- preflight

note() { printf "%-5s %s\n" "$1" "$2"; }

preflight() {
  local failures=0 missing="" cmd uid estimate free need server_v client_v container_v
  printf "preflight: %s, %s GiB image, label %s\n" "$CONTAINER" "$SIZE_GIB" "$LABEL"
  if [ "$(uname -s)" = Linux ]; then note PASS "Linux kernel $(uname -r)"; else note FAIL "not Linux ($(uname -s)); Btrfs, loop devices and mounts are Linux-only"; failures=$((failures + 1)); fi
  if [ "$(id -u)" -eq 0 ]; then note PASS "running as root"; else note FAIL "root is required for loop devices, mounts and the datadir copy; run with sudo"; failures=$((failures + 1)); fi
  if have flock; then note PASS "flock"; else note FAIL "flock is missing (util-linux)"; failures=$((failures + 1)); fi
  if [ -e /dev/loop-control ]; then note PASS "/dev/loop-control"; else note FAIL "/dev/loop-control is missing; load the loop module"; failures=$((failures + 1)); fi
  if have losetup; then
    if losetup -f >/dev/null 2>&1; then note PASS "free loop device"; else note FAIL "no free loop device (losetup -f)"; failures=$((failures + 1)); fi
  fi
  for cmd in btrfs mkfs.btrfs losetup mount umount findmnt blkid fallocate docker python3 sysbench du stat chown; do
    if ! have "$cmd"; then missing="$missing $cmd"; fi
  done
  if [ -z "$missing" ]; then note PASS "required commands"; else note FAIL "missing commands:$missing"; failures=$((failures + 1)); fi
  if [ ! -e "$MDB_ROOT" ]; then
    note PASS "root marker: $MDB_ROOT does not exist yet"
  elif [ -z "$(find "$MDB_ROOT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
    note PASS "root marker: $MDB_ROOT is empty"
  elif [ ! -f "$MDB_ROOT/$MDB_ROOT_MARKER" ]; then
    note FAIL "$MDB_ROOT is not empty and has no $MDB_ROOT_MARKER; pick another --root"; failures=$((failures + 1))
  elif [ "$(cat "$MDB_ROOT/$MDB_ROOT_MARKER" 2>/dev/null || true)" != "$MDB_MARKER_TEXT" ]; then
    note FAIL "$MDB_ROOT/$MDB_ROOT_MARKER does not contain $MDB_MARKER_TEXT; pick another --root"; failures=$((failures + 1))
  else
    note PASS "root marker: $MDB_ROOT is ours"
  fi
  if mounted; then
    if [ "$(mount_fstype)" = btrfs ]; then note PASS "reusing mounted image at $MOUNTPOINT"; else note FAIL "$MOUNTPOINT is mounted as $(mount_fstype), not btrfs"; failures=$((failures + 1)); fi
  else
    note PASS "no mount at $MOUNTPOINT yet"
  fi
  uid=$(id -u "$MDB_USER" 2>/dev/null || true)
  if [ -n "$uid" ] && [ "$uid" -ne 0 ]; then note PASS "service account $MDB_USER (uid $uid)"; else note FAIL "service account $MDB_USER does not exist or is root"; failures=$((failures + 1)); fi
  if [ -x "$MDB_SERVER" ]; then server_v=$(server_version "$MDB_SERVER"); else server_v=""; fi
  if [ -n "$server_v" ]; then note PASS "host server $MDB_SERVER ($server_v)"; else note FAIL "host mariadbd is missing or unreadable: $MDB_SERVER (see README 5.1)"; failures=$((failures + 1)); fi
  if [ -x "$MDB_CLIENT" ]; then client_v=$(client_version "$MDB_CLIENT"); else client_v=""; fi
  if [ -n "$client_v" ]; then note PASS "host client $MDB_CLIENT ($client_v)"; else note FAIL "host mariadb client is missing or unreadable: $MDB_CLIENT (see README 5.1)"; failures=$((failures + 1)); fi
  if [ -n "$server_v" ] && [ -n "$client_v" ] && [ "$server_v" = "$client_v" ]; then
    note PASS "host server and client versions match ($server_v)"
  elif [ -n "$server_v" ] && [ -n "$client_v" ]; then
    note FAIL "host server ($server_v) and client ($client_v) versions differ"; failures=$((failures + 1))
  fi
  if have docker && container_running; then
    note PASS "container $CONTAINER is running"
    container_v=$(container_server_version)
    if [ -z "$container_v" ]; then
      note FAIL "cannot read the server version inside $CONTAINER"; failures=$((failures + 1))
    elif [ -z "$server_v" ]; then
      note SKIP "host server version is unknown; cannot compare it with $container_v"
    elif [ "$container_v" = "$server_v" ]; then
      note PASS "container server version matches the host ($container_v)"
    else
      note FAIL "container server is $container_v but the host server is $server_v; a different version will upgrade the copied datadir"; failures=$((failures + 1))
    fi
    if docker exec "$CONTAINER" mariadb --batch --skip-column-names -e "SELECT 1" >/dev/null 2>&1; then
      note PASS "replica answers SELECT 1 over its socket"
      estimate=$(docker exec "$CONTAINER" du -sb /var/lib/mysql 2>/dev/null | cut -f1)
      case $estimate in
        ""|*[!0-9]*) note SKIP "cannot estimate the container datadir size";;
        *) if [ "$estimate" -gt $((SIZE_BYTES * 3 / 4)) ]; then
             note FAIL "container datadir is $estimate bytes, over 75% of the ${SIZE_GIB}GiB image; raise --size-gib"; failures=$((failures + 1))
           else
             note PASS "container datadir $estimate bytes fits the image"
           fi ;;
      esac
    else
      note FAIL "container $CONTAINER does not answer SELECT 1 as root over its socket"; failures=$((failures + 1))
    fi
  elif have docker; then
    note FAIL "container $CONTAINER is not running; start the stand first (local/up.sh --no-build)"; failures=$((failures + 1))
  else
    note FAIL "docker is missing"; failures=$((failures + 1))
  fi
  if [ -f "$(sysbench_lua)" ]; then note PASS "sysbench workload: $(sysbench_lua)"; else note FAIL "no sysbench workload at $(sysbench_lua); install sysbench or pass --sysbench-lua-dir"; failures=$((failures + 1)); fi
  if pgrep -x sysbench >/dev/null 2>&1; then note FAIL "another sysbench process is running"; failures=$((failures + 1)); else note PASS "no sysbench is running"; fi
  free=$(free_bytes_at "$(nearest_existing_dir "$MDB_ROOT")" 2>/dev/null || true)
  need=$((2 * SIZE_BYTES + 2 * 1024 * 1024 * 1024))
  case $free in
    ""|*[!0-9]*) note FAIL "cannot read free space for $MDB_ROOT"; failures=$((failures + 1)) ;;
    *) if [ "$free" -lt "$need" ]; then
         note FAIL "free space $free bytes is below the $need bytes gate (2*size + 2 GiB)"; failures=$((failures + 1))
       else
         note PASS "free space $free bytes is above the $need bytes gate"
       fi ;;
  esac
  if [ "$failures" -gt 0 ]; then printf "preflight: %s failure(s)\n" "$failures"; return 1; fi
  printf "preflight: ok\n"
  return 0
}

# ---------------------------------------------------------------- artifacts

prepare_artifact_dir() {
  local canon root
  if [ -e "$ARTIFACT_DIR" ]; then
    if [ "$FORCE_LABEL" -ne 1 ]; then
      mb_die "artifacts already exist for label $LABEL: $ARTIFACT_DIR (pass --force-label to replace them)"
    fi
    canon=$(mb_canonical_path "$ARTIFACT_DIR")
    root=$(mb_canonical_path "$ARTIFACTS_DIR")
    if ! mb_path_under "$canon" "$root" || [ "$canon" = "$root" ]; then
      mb_die "refusing to replace $canon: outside $ARTIFACTS_DIR"
    fi
    mb_log "replacing existing artifacts $canon"
    rm -rf --one-file-system -- "$canon"
  fi
  mb_artifact_init "$ARTIFACT_DIR"
}

# ------------------------------------------------------------------- root

ensure_root() {
  mb_init_root
  if [ ! -d "$RUNROOT" ]; then mkdir -p "$RUNROOT"; fi
}

write_state() {
  if mb_is_dry; then return 0; fi
  {
    printf "IMAGE=%s\n" "$IMAGE"
    printf "MOUNTPOINT=%s\n" "$MOUNTPOINT"
    printf "LOOP=%s\n" "${LOOP:-}"
    printf "SIZE_GIB=%s\n" "$SIZE_GIB"
    printf "CONTAINER=%s\n" "$CONTAINER"
    printf "CREATED_AT=%s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } >"$STATE_FILE"
}

# ---------------------------------------------------------------- storages

prepare_storage() {
  local start actual fstype
  if mounted; then
    fstype=$(mount_fstype)
    if [ "$fstype" != btrfs ]; then mb_die "$MOUNTPOINT is mounted as $fstype, not btrfs"; fi
    LOOP=$(mount_source)
    mb_log "reusing mounted image at $MOUNTPOINT ($LOOP)"
  else
    mkdir -p "$MDB_ROOT/images" "$MDB_ROOT/mnt"
    if [ ! -e "$IMAGE" ]; then
      mb_log "creating $IMAGE ($SIZE_GIB GiB, preallocated)"
      start=$(mb_now_ms)
      if ! mb_run fallocate -l "$SIZE_BYTES" "$IMAGE"; then mb_die "fallocate failed for $IMAGE; free space on the outer filesystem?"; fi
      mb_metric prepare image_create_ms "$(mb_elapsed_ms "$start")" ms
      start=$(mb_now_ms)
      if ! mb_run mkfs.btrfs -f -L "raw-${SIZE_GIB}g" "$IMAGE"; then mb_die "mkfs.btrfs failed for $IMAGE"; fi
      mb_metric prepare image_mkfs_ms "$(mb_elapsed_ms "$start")" ms
    else
      actual=$(stat -c %s "$IMAGE")
      if [ "$actual" != "$SIZE_BYTES" ]; then
        mb_die "$IMAGE is $actual bytes but --size-gib $SIZE_GIB needs $SIZE_BYTES; use another --root or remove the image"
      fi
      if [ "$(blkid -p -o value -s TYPE "$IMAGE" 2>/dev/null || true)" != btrfs ]; then mb_die "$IMAGE is not a Btrfs image; remove it or use another --root"; fi
    fi
    LOOP=$(loop_for_image)
    if [ -z "$LOOP" ]; then LOOP=$(mb_run losetup --find --show --nooverlap "$IMAGE") || mb_die "losetup failed for $IMAGE"; fi
    if [ -z "$LOOP" ]; then mb_die "losetup returned an empty device for $IMAGE"; fi
    if [ -n "$(findmnt -S "$LOOP" -n -o TARGET 2>/dev/null || true)" ]; then
      mb_die "$LOOP is already mounted at $(findmnt -S "$LOOP" -n -o TARGET 2>/dev/null); detach it first"
    fi
    mkdir -p "$MOUNTPOINT"
    start=$(mb_now_ms)
    if ! mb_run mount -t btrfs -o noatime,nodiratime "$LOOP" "$MOUNTPOINT"; then mb_die "mount failed for $LOOP on $MOUNTPOINT"; fi
    mb_metric prepare mount_ms "$(mb_elapsed_ms "$start")" ms
    mb_log "mounted $LOOP at $MOUNTPOINT"
  fi
  if [ ! -d "$SNAPS_DIR" ]; then mkdir -p "$SNAPS_DIR"; fi
  write_state
}

check_datadir_fit() {
  local limit
  limit=$((SIZE_BYTES * 3 / 4))
  if [ "$1" -gt "$limit" ]; then
    mb_die "datadir is $1 bytes, over 75% of the ${SIZE_GIB}GiB image ($SIZE_BYTES); raise --size-gib"
  fi
}

check_headroom() {
  local avail limit
  avail=$(python3 -c "import os,sys; s=os.statvfs(sys.argv[1]); print(s.f_bavail * s.f_frsize)" "$MOUNTPOINT")
  case $avail in
    ""|*[!0-9]*) mb_warn "cannot measure free space inside $MOUNTPOINT"; return 0 ;;
  esac
  limit=$((SIZE_BYTES / 10))
  if [ "$limit" -lt $((128 * 1024 * 1024)) ]; then limit=$((128 * 1024 * 1024)); fi
  mb_metric prepare free_inside_image_bytes "$avail" bytes
  if [ "$avail" -lt "$limit" ]; then
    mb_die "only $avail bytes free inside the image after the fixture; raise --size-gib (need about $limit)"
  fi
}

# ------------------------------------------------------------------ docker

stop_container() {
  local start
  if ! container_running; then mb_die "container $CONTAINER is not running; start the stand first (local/up.sh --no-build)"; fi
  mb_log "stopping $CONTAINER for a consistent datadir copy"
  CONTAINER_STOP_AT=$(mb_now_ms)
  start=$CONTAINER_STOP_AT
  if ! mb_run docker stop --time 120 "$CONTAINER" >/dev/null; then mb_die "docker stop $CONTAINER failed"; fi
  CONTAINER_STOPPED=1
  mb_metric prepare stand_stop_ms "$(mb_elapsed_ms "$start")" ms
}

wait_container_ready() {
  local n=0
  while [ "$n" -lt 480 ]; do
    if docker exec "$CONTAINER" mariadb --batch --skip-column-names -e "SELECT 1" >/dev/null 2>&1; then return 0; fi
    sleep 0.25
    n=$((n + 1))
  done
  return 1
}

start_container() {
  local start
  if [ "${CONTAINER_STOPPED:-0}" -eq 0 ]; then return 0; fi
  mb_log "starting $CONTAINER"
  start=$(mb_now_ms)
  if ! mb_run docker start "$CONTAINER" >/dev/null; then mb_warn "could not start $CONTAINER; start it manually"; return 1; fi
  CONTAINER_STOPPED=0
  if ! wait_container_ready; then mb_warn "$CONTAINER did not answer SELECT 1 after start"; return 1; fi
  mb_metric prepare stand_start_ms "$(mb_elapsed_ms "$start")" ms
  return 0
}

# -------------------------------------------------------------------- sql

raw_sql() { # socket sql
  local socket=$1 sql=$2
  local -a args
  args=("$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$socket"
    --user=root --batch --raw --skip-column-names --skip-reconnect
    --connect-timeout=10 -e "$sql")
  mb_run "${args[@]}"
}

raw_sql_db() { # socket database sql
  local socket=$1 database=$2 sql=$3
  local -a args
  args=("$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$socket"
    --user=root "--database=$database" --batch --raw --skip-column-names
    --skip-reconnect --connect-timeout=10 -e "$sql")
  mb_run "${args[@]}"
}
# --------------------------------------------------------------- instances

pid_state() { # pid -> one-character process state
  local pid=$1 line
  [ -n "$pid" ] || return 1
  line=$(cat "/proc/$pid/stat" 2>/dev/null) || return 1
  line=${line##*) }
  printf "%s\n" "${line%% *}"
}

pid_alive() { # pid; a zombie counts as dead
  local state
  state=$(pid_state "$1") || return 1
  [ "$state" != Z ]
}

wait_ready() { # socket timeout_seconds pid
  python3 - "$1" "$2" "$3" <<'PY'
import os
import socket
import sys
import time

path, timeout, pid = sys.argv[1], float(sys.argv[2]), int(sys.argv[3])
deadline = time.monotonic() + timeout
while time.monotonic() < deadline:
    try:
        with open('/proc/%d/stat' % pid, 'r') as handle:
            state = handle.read().split()[2]
        if state == 'Z':
            raise SystemExit(3)
    except OSError:
        raise SystemExit(3)
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(0.2)
    try:
        sock.connect(path)
        if sock.recv(1):
            raise SystemExit(0)
    except OSError:
        pass
    finally:
        sock.close()
    time.sleep(0.01)
raise SystemExit(1)
PY
}

start_instance() { # name datadir rundir
  local name=$1 datadir=$2 rundir=$3 socket pidfile cnf rc
  socket=$rundir/mysqld.sock
  pidfile=$rundir/mysqld.pid
  if [ -e "$pidfile" ] || [ -S "$socket" ]; then
    stop_instance "$rundir"
  fi
  mkdir -p "$rundir"
  chown "$MDB_USER:$MDB_USER" "$rundir"
  chmod 0750 "$rundir"
  cnf=$rundir/server.cnf
  {
    printf "[mariadbd]\n"
    printf "datadir=%s\n" "$datadir"
    printf "socket=%s\n" "$socket"
    printf "pid-file=%s\n" "$pidfile"
    printf "log-error=%s\n" "$rundir/mysqld.err"
    printf "skip-networking\n"
    printf "skip-log-bin\n"
    printf "skip-name-resolve\n"
    printf "plugin-maturity=gamma\n"
    printf "character-set-server=utf8mb4\n"
    printf "collation-server=utf8mb4_general_ci\n"
    printf "innodb-buffer-pool-size=128M\n"
  } >"$cnf"
  chmod 0644 "$cnf"
  : >"$rundir/server-console.log"
  chown "$MDB_USER:$MDB_USER" "$rundir/server-console.log"
  mb_log "starting $name on $datadir"
  LAST_START_AT=$(mb_now_ms)
  "$MDB_SERVER" --defaults-file="$cnf" --user="$MDB_USER" >>"$rundir/server-console.log" 2>&1 &
  ACTIVE_PID=$!
  ACTIVE_RUNDIR=$rundir
  LAST_SOCKET=$socket
  rc=0
  wait_ready "$socket" "$READY_TIMEOUT" "$ACTIVE_PID" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 3 ]; then
      mb_warn "mariadbd for $name exited before the socket appeared"
    else
      mb_warn "mariadbd for $name did not answer on $socket within ${READY_TIMEOUT}s"
    fi
    copy_instance_logs "$rundir" "$ARTIFACT_DIR/diagnostics/$name"
    stop_instance "$rundir"
    return 1
  fi
  LAST_START_MS=$(mb_elapsed_ms "$LAST_START_AT")
  return 0
}

stop_instance() { # rundir
  local rundir=$1 socket pidfile pid n
  socket=$rundir/mysqld.sock
  pidfile=$rundir/mysqld.pid
  pid=
  if [ -f "$pidfile" ]; then pid=$(cat "$pidfile" 2>/dev/null || true); fi
  if [ -z "$pid" ] && [ "${ACTIVE_RUNDIR:-}" = "$rundir" ] && [ -n "${ACTIVE_PID:-}" ]; then
    pid=$ACTIVE_PID
  fi
  if [ -n "$pid" ] && pid_alive "$pid"; then
    if [ -r "/proc/$pid/comm" ] && [ "$(cat "/proc/$pid/comm" 2>/dev/null || true)" != mariadbd ]; then
      mb_warn "pid $pid at $pidfile is not mariadbd; not killing it"
      pid=
    fi
  fi
  if [ -n "$pid" ] && pid_alive "$pid"; then
    mb_log "stopping $rundir (pid $pid)"
    if [ -S "$socket" ]; then
      "$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$socket" --user=root --connect-timeout=5 -e "SHUTDOWN" >/dev/null 2>&1 || true
    fi
    n=0
    while [ "$n" -lt 600 ] && pid_alive "$pid"; do
      sleep 0.1
      n=$((n + 1))
    done
    if pid_alive "$pid"; then
      mb_warn "mariadbd $pid did not exit after SHUTDOWN; sending SIGTERM"
      kill -TERM "$pid" 2>/dev/null || true
      n=0
      while [ "$n" -lt 100 ] && pid_alive "$pid"; do
        sleep 0.1
        n=$((n + 1))
      done
    fi
    if pid_alive "$pid"; then
      mb_warn "killing mariadbd $pid"
      kill -KILL "$pid" 2>/dev/null || true
      n=0
      while [ "$n" -lt 50 ] && pid_alive "$pid"; do
        sleep 0.1
        n=$((n + 1))
      done
    fi
  fi
  if [ -n "$pid" ] && ! pid_alive "$pid"; then
    wait "$pid" 2>/dev/null || true
    rm -f -- "$socket" "$pidfile" 2>/dev/null || true
  elif [ -z "$pid" ]; then
    rm -f -- "$socket" "$pidfile" 2>/dev/null || true
  fi
  if [ "${ACTIVE_RUNDIR:-}" = "$rundir" ]; then
    ACTIVE_RUNDIR=""
    ACTIVE_PID=""
  fi
  return 0
}

copy_instance_logs() { # rundir destination
  local rundir=$1 dest=$2 file
  [ -d "$rundir" ] || return 0
  mkdir -p "$dest"
  for file in mysqld.err server-console.log server.cnf; do
    if [ -f "$rundir/$file" ]; then
      cp -a -- "$rundir/$file" "$dest/$file" 2>/dev/null || true
    fi
  done
}

# ------------------------------------------------------------------- copy

copy_datadir() {
  local start
  if [ -n "$DATADIR_SRC" ]; then
    # A pre-built datadir (a scaled fixture) is copied straight from the host:
    # no container stop, no docker cp, the stand keeps running.
    if [ ! -d "$DATADIR_SRC" ]; then mb_die "--datadir-src $DATADIR_SRC is not a directory"; fi
    mb_log "copying datadir $DATADIR_SRC into $MAIN_DIR (container untouched)"
    start=$(mb_now_ms)
    if ! mb_run cp -a -- "$DATADIR_SRC/." "$MAIN_DIR/"; then
      mb_warn "copy from --datadir-src $DATADIR_SRC failed"
      return 1
    fi
    mb_metric prepare copy_ms "$(mb_elapsed_ms "$start")" ms
    start=$(mb_now_ms)
    if ! mb_run chown -R "$MDB_USER:$MDB_USER" "$MAIN_DIR"; then
      mb_die "chown -R $MDB_USER:$MDB_USER $MAIN_DIR failed"
    fi
    mb_metric prepare chown_ms "$(mb_elapsed_ms "$start")" ms
    return 0
  fi
  start=$(mb_now_ms)
  stop_container || return 1
  mb_log "copying $CONTAINER:/var/lib/mysql into $MAIN_DIR"
  start=$(mb_now_ms)
  if ! mb_run docker cp "$CONTAINER:/var/lib/mysql/." "$MAIN_DIR/"; then
    mb_warn "docker cp failed; starting $CONTAINER again"
    start_container || true
    return 1
  fi
  mb_metric prepare copy_ms "$(mb_elapsed_ms "$start")" ms
  mb_log "restoring datadir ownership to $MDB_USER"
  start=$(mb_now_ms)
  if ! mb_run chown -R "$MDB_USER:$MDB_USER" "$MAIN_DIR"; then
    mb_die "chown -R $MDB_USER:$MDB_USER $MAIN_DIR failed"
  fi
  mb_metric prepare chown_ms "$(mb_elapsed_ms "$start")" ms
  if ! start_container; then
    mb_warn "$CONTAINER did not come back cleanly after the copy"
    return 1
  fi
  if [ -n "${CONTAINER_STOP_AT:-}" ]; then
    mb_metric prepare stand_downtime_ms "$(mb_elapsed_ms "$CONTAINER_STOP_AT")" ms
  fi
  return 0
}

prepare_main() {
  local bytes files
  if [ -d "$MAIN_DIR/mysql" ]; then
    mb_metric prepare datadir_reused 1 bool
    mb_log "reusing the datadir copy in $MAIN_DIR"
  else
    if [ -e "$MAIN_DIR" ]; then
      if btrfs subvolume show "$MAIN_DIR" >/dev/null 2>&1; then
        if [ -n "$(find "$MAIN_DIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
          mb_warn "removing the incomplete datadir copy in $MAIN_DIR"
          mb_run btrfs subvolume delete "$MAIN_DIR" || mb_die "cannot remove $MAIN_DIR"
        fi
      else
        if [ -n "$(find "$MAIN_DIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
          mb_die "$MAIN_DIR exists and is not a Btrfs subvolume; remove it manually or use another --root"
        fi
        rmdir "$MAIN_DIR" || mb_die "cannot remove the empty directory $MAIN_DIR"
      fi
    fi
    if [ ! -d "$MAIN_DIR" ]; then
      mb_run btrfs subvolume create "$MAIN_DIR" || mb_die "cannot create the Btrfs subvolume $MAIN_DIR"
    fi
    copy_datadir || return 1
  fi
  if [ ! -d "$MAIN_DIR/mysql" ]; then
    mb_die "the datadir copy at $MAIN_DIR has no mysql/ directory"
  fi
  bytes=$(du -sb "$MAIN_DIR" | cut -f1)
  case $bytes in
    ""|*[!0-9]*) mb_die "cannot measure the size of $MAIN_DIR";;
  esac
  check_datadir_fit "$bytes"
  DATADIR_BYTES=$bytes
  files=$(find "$MAIN_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')
  if [ -z "$files" ]; then files=0; fi
  mb_metric prepare datadir_bytes "$bytes" bytes
  mb_metric prepare datadir_files "$files" count
  mb_log "datadir copy: $bytes bytes, $files files"
}

# ----------------------------------------------------------------- fixture

sysbench_prepare() { # socket logfile
  local socket=$1 logfile=$2
  local -a args
  args=(sysbench "$(sysbench_lua)" --db-driver=mysql "--mysql-socket=$socket"
    --mysql-user=root "--mysql-db=$BENCH_DB" --mysql-ssl=off
    "--tables=$TABLES" "--table-size=$TABLE_SIZE" --rand-seed=1 --threads=1 prepare)
  mb_log "sysbench prepare: $TABLES x $TABLE_SIZE rows into $BENCH_DB"
  "${args[@]}" >"$logfile" 2>&1
}

prepare_fixture() {
  local start count
  start=$(mb_now_ms)
  if ! start_instance main "$MAIN_DIR" "$RUNROOT/main"; then
    copy_instance_logs "$RUNROOT/main" "$ARTIFACT_DIR/main"
    return 1
  fi
  mb_metric prepare main_start_ms "$LAST_START_MS" ms
  if ! raw_sql "$LAST_SOCKET" "SELECT 1" >/dev/null; then
    mb_warn "host root cannot connect to the copied datadir over the socket (unix_socket); cannot prepare the fixture"
    copy_instance_logs "$RUNROOT/main" "$ARTIFACT_DIR/main"
    stop_instance "$RUNROOT/main"
    return 1
  fi
  mb_metric prepare main_ready_ms "$(mb_elapsed_ms "$LAST_START_AT")" ms
  count=$(raw_sql "$LAST_SOCKET" "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$BENCH_DB' AND TABLE_NAME LIKE 'sbtest%' AND ENGINE='InnoDB'") || count=
  case $count in
    ""|*[!0-9]*) mb_warn "cannot count the sysbench fixture tables; preparing from scratch"; count=0 ;;
  esac
  if [ "$count" -ne "$TABLES" ]; then
    mb_log "preparing InnoDB fixture $BENCH_DB ($TABLES x $TABLE_SIZE rows)"
    raw_sql "$LAST_SOCKET" "DROP DATABASE IF EXISTS $BENCH_DB" || { stop_instance "$RUNROOT/main"; return 1; }
    raw_sql "$LAST_SOCKET" "CREATE DATABASE $BENCH_DB" || { stop_instance "$RUNROOT/main"; return 1; }
    if ! sysbench_prepare "$LAST_SOCKET" "$ARTIFACT_DIR/sysbench-prepare.txt"; then
      mb_warn "sysbench prepare failed; see $ARTIFACT_DIR/sysbench-prepare.txt"
      copy_instance_logs "$RUNROOT/main" "$ARTIFACT_DIR/main"
      stop_instance "$RUNROOT/main"
      return 1
    fi
    mb_metric prepare fixture_created 1 bool
  else
    mb_metric prepare fixture_reused 1 bool
    mb_log "reusing the InnoDB fixture $BENCH_DB ($count tables)"
  fi
  if ! raw_sql "$LAST_SOCKET" "CREATE TABLE IF NOT EXISTS $BENCH_DB.fixed_rows (id BIGINT UNSIGNED NOT NULL, payload VARCHAR(200) NOT NULL, PRIMARY KEY (id)) ENGINE=InnoDB"; then
    mb_warn "cannot create $BENCH_DB.fixed_rows"
    stop_instance "$RUNROOT/main"
    return 1
  fi
  if ! raw_sql "$LAST_SOCKET" "TRUNCATE TABLE $BENCH_DB.fixed_rows"; then
    mb_warn "cannot truncate $BENCH_DB.fixed_rows"
    stop_instance "$RUNROOT/main"
    return 1
  fi
  count=$(raw_sql_db "$LAST_SOCKET" "$BENCH_DB" "SELECT COUNT(*) FROM fixed_rows") || count=
  if [ "$count" != 0 ]; then
    mb_warn "fixed_rows is not empty after TRUNCATE (count=$count)"
  fi
  start=$(mb_now_ms)
  stop_instance "$RUNROOT/main"
  mb_metric prepare main_stop_ms "$(mb_elapsed_ms "$start")" ms
  copy_instance_logs "$RUNROOT/main" "$ARTIFACT_DIR/main"
  probe_space after-fixture "main=$MAIN_DIR"
  return 0
}

# ------------------------------------------------------------------ probes

probe_main() { # outfile max_seconds stop_file
  python3 - "$CONTAINER" "$1" "$2" "$3" <<'PY'
import os
import subprocess
import sys
import time

container, out, duration, stop_file = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4]
cmd = ['docker', 'exec', container, 'mariadb', '--batch', '--skip-column-names',
       '-e', 'SELECT 1']
start = time.monotonic()
with open(out, 'w', encoding='utf-8') as handle:
    handle.write('elapsed_ms,duration_ms,rc\n')
    while True:
        begin = time.monotonic()
        try:
            proc = subprocess.run(cmd, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL, timeout=10)
            rc = proc.returncode
        except subprocess.TimeoutExpired:
            rc = 124
        end = time.monotonic()
        handle.write('%.3f,%.3f,%d\n' % ((begin - start) * 1000.0,
                                          (end - begin) * 1000.0, rc))
        handle.flush()
        if stop_file and os.path.exists(stop_file):
            break
        if time.monotonic() - start >= duration:
            break
        time.sleep(0.05)
PY
}

probe_stats() { # baseline_file load_file
  local out
  out=$(python3 - "$1" "$2" <<'PY'
import csv
import sys


def read(path):
    values = []
    errors = 0
    try:
        with open(path, newline='') as handle:
            for row in csv.DictReader(handle):
                try:
                    value = float(row.get('duration_ms', ''))
                except (TypeError, ValueError):
                    continue
                if row.get('rc', '0').strip() == '0':
                    values.append(value)
                else:
                    errors += 1
    except OSError:
        return [], 0
    return values, errors


def percentile(values, q):
    if not values:
        return None
    ordered = sorted(values)
    if len(ordered) == 1:
        return ordered[0]
    position = (len(ordered) - 1) * q
    low = int(position)
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def emit(name, value, unit):
    if value is None:
        return
    print('%s %.6f %s' % (name, value, unit))


base, base_errors = read(sys.argv[1])
load, load_errors = read(sys.argv[2])
emit('main_probe_baseline_n', len(base), 'count')
emit('main_probe_baseline_p50_ms', percentile(base, 0.50), 'ms')
emit('main_probe_baseline_p95_ms', percentile(base, 0.95), 'ms')
emit('main_probe_baseline_errors', base_errors, 'count')
emit('main_probe_load_n', len(load), 'count')
emit('main_probe_load_p50_ms', percentile(load, 0.50), 'ms')
emit('main_probe_load_p95_ms', percentile(load, 0.95), 'ms')
emit('main_probe_load_errors', load_errors, 'count')
base_p50 = percentile(base, 0.50)
load_p50 = percentile(load, 0.50)
base_p95 = percentile(base, 0.95)
load_p95 = percentile(load, 0.95)
if base_p50 and load_p50:
    emit('main_probe_p50_ratio', load_p50 / base_p50, 'x')
if base_p95 and load_p95:
    emit('main_probe_p95_ratio', load_p95 / base_p95, 'x')
PY
  ) || return 0
  if [ -z "$out" ]; then return 0; fi
  while IFS=' ' read -r metric value unit; do
    if [ -n "$metric" ]; then mb_metric degradation "$metric" "$value" "$unit"; fi
  done <<<"$out"
}

du_excl() { # path -> exclusive bytes on stdout, or nothing
  btrfs filesystem du -s --raw "$1" 2>/dev/null | awk 'END { if (NF >= 3) print $2 }'
}

space_delta() { # before after
  local before=${1:-} after=${2:-}
  case $before in
    ""|*[!0-9]*) return 0 ;;
  esac
  case $after in
    ""|*[!0-9]*) return 0 ;;
  esac
  if [ "$after" -ge "$before" ]; then printf "%s\n" "$((after - before))"; fi
}

# -------------------------------------------------------------- write phase

sysbench_run() { # socket logfile
  local socket=$1 logfile=$2
  local -a args
  args=(sysbench "$(sysbench_lua)" --db-driver=mysql "--mysql-socket=$socket"
    --mysql-user=root "--mysql-db=$BENCH_DB" --mysql-ssl=off
    "--tables=$TABLES" "--table-size=$TABLE_SIZE" --rand-seed=1
    --report-interval=1 --percentile=95 "--threads=$WRITE_THREADS"
    "--time=$WRITE_SECONDS" run)
  mb_log "sysbench $WRITE_WORKLOAD on $socket -> $logfile"
  "${args[@]}" >"$logfile" 2>&1
}

parse_sysbench() { # logfile
  local logfile=$1
  if ! python3 "$MDB_BENCH_DIR/measure.py" sysbench --csv "$MDB_CSV" \
    --label "$MDB_LABEL" --run "$MDB_RUN" --fs btrfs --size "$SIZE_GIB" \
    --file "$logfile" --phase write --metric-prefix write_branch; then
    mb_warn "no transactions line in $logfile"
    return 1
  fi
}

probe_space() { # phase tree-spec...
  local phase=$1 item
  shift
  local -a trees=()
  for item in "$@"; do trees+=("--tree" "$item"); done
  if mb_is_dry; then
    printf "DRY: probe %s\n" "$phase"
    return 0
  fi
  if ! python3 "$MDB_BENCH_DIR/measure.py" probe --csv "$MDB_CSV" \
    --label "$MDB_LABEL" --run "$MDB_RUN" --fs btrfs --size "$SIZE_GIB" \
    --phase "$phase" --mount "$MOUNTPOINT" --image "$IMAGE" --btrfs-usage \
    ${trees[@]+"${trees[@]}"}; then
    mb_warn "space probe $phase failed"
  fi
}

# ------------------------------------------------------------------- runs

phase_run() { # run_number
  local run=$1 run_dir snap rundir start snapshot_ms sync_ms
  local snap_excl start_excl rows_excl write_excl rows_delta startup_delta
  local sb_rc probe_pid
  MDB_RUN=$run
  run_dir=$ARTIFACT_DIR/run-$run
  snap=$SNAPS_DIR/$LABEL-run-$run
  rundir=$RUNROOT/r$run
  mkdir -p "$run_dir"
  if [ -e "$snap" ]; then
    if [ "$MDB_KEEP" -eq 1 ]; then
      mb_die "snapshot $snap already exists; remove it with btrfs subvolume delete or use another --label"
    fi
    mb_warn "removing stale snapshot $snap"
    mb_run btrfs subvolume delete "$snap" || return 1
  fi
  mb_log "run $run: writable snapshot $snap"
  start=$(mb_now_ms)
  if ! mb_run btrfs subvolume snapshot "$MAIN_DIR" "$snap"; then
    mb_warn "btrfs subvolume snapshot failed"
    return 1
  fi
  snapshot_ms=$(mb_elapsed_ms "$start")
  mb_metric snapshot snapshot_cmd_ms "$snapshot_ms" ms
  start=$(mb_now_ms)
  if ! mb_run btrfs filesystem sync "$MOUNTPOINT"; then
    mb_warn "btrfs filesystem sync failed"
    return 1
  fi
  sync_ms=$(mb_elapsed_ms "$start")
  mb_metric snapshot snapshot_sync_ms "$sync_ms" ms
  probe_space after-snapshot "main=$MAIN_DIR" "branch=$snap"
  snap_excl=$(du_excl "$snap")
  mb_log "run $run: starting the second mariadbd on $snap"
  if ! start_instance "r$run" "$snap" "$rundir"; then
    copy_instance_logs "$rundir" "$run_dir"
    return 1
  fi
  mb_metric branch branch_start_ms "$LAST_START_MS" ms
  if ! raw_sql "$LAST_SOCKET" "SELECT 1" >/dev/null; then
    mb_warn "the branch did not answer SELECT 1 over $LAST_SOCKET"
    copy_instance_logs "$rundir" "$run_dir"
    stop_instance "$rundir"
    return 1
  fi
  mb_metric branch branch_ready_ms "$(mb_elapsed_ms "$LAST_START_AT")" ms
  probe_space after-start "branch=$snap"
  start_excl=$(du_excl "$snap")
  startup_delta=$(space_delta "$snap_excl" "$start_excl")
  mb_metric space space_startup_bytes "$startup_delta" bytes
  mb_log "run $run: writing $SPACE_ROWS fixed rows into $BENCH_DB.fixed_rows"
  start=$(mb_now_ms)
  if ! raw_sql_db "$LAST_SOCKET" "$BENCH_DB" "INSERT INTO fixed_rows (id, payload) SELECT seq, REPEAT('x', 180) FROM seq_1_to_$SPACE_ROWS"; then
    mb_warn "the fixed-row insert failed"
    copy_instance_logs "$rundir" "$run_dir"
    stop_instance "$rundir"
    return 1
  fi
  mb_metric write rows_insert_ms "$(mb_elapsed_ms "$start")" ms
  mb_metric write rows_inserted "$SPACE_ROWS" count
  mb_run btrfs filesystem sync "$MOUNTPOINT" || mb_warn "sync after the fixed rows failed"
  probe_space after-rows "branch=$snap"
  rows_excl=$(du_excl "$snap")
  rows_delta=$(space_delta "$start_excl" "$rows_excl")
  mb_metric space space_rows_bytes "$rows_delta" bytes
  if [ -n "$rows_delta" ] && [ "$rows_delta" -gt 0 ]; then
    mb_metric derived space_rows_bytes_per_row "$(awk -v bytes="$rows_delta" -v rows="$SPACE_ROWS" 'BEGIN { printf "%.6f", bytes / rows }')" "bytes/row"
  fi
  mb_log "run $run: baseline SELECT 1 probe on $CONTAINER"
  if ! probe_main "$run_dir/main-probe-baseline.csv" "$PROBE_SECONDS" ""; then
    mb_warn "the baseline probe on $CONTAINER failed"
  fi
  rm -f -- "$run_dir/main-probe.stop"
  probe_main "$run_dir/main-probe-load.csv" "$((WRITE_SECONDS + 60))" "$run_dir/main-probe.stop" &
  probe_pid=$!
  mb_log "run $run: sysbench $WRITE_WORKLOAD for ${WRITE_SECONDS}s on the branch"
  start=$(mb_now_ms)
  sb_rc=0
  sysbench_run "$LAST_SOCKET" "$run_dir/sysbench-branch.txt" || sb_rc=$?
  mb_metric write write_wall_ms "$(mb_elapsed_ms "$start")" ms
  : >"$run_dir/main-probe.stop"
  wait "$probe_pid" || mb_warn "the live main probe exited with an error"
  probe_stats "$run_dir/main-probe-baseline.csv" "$run_dir/main-probe-load.csv"
  if [ "$sb_rc" -ne 0 ]; then
    mb_warn "sysbench failed on the branch; see $run_dir/sysbench-branch.txt"
    copy_instance_logs "$rundir" "$run_dir"
    stop_instance "$rundir"
    return 1
  fi
  if ! parse_sysbench "$run_dir/sysbench-branch.txt"; then
    mb_warn "sysbench finished but produced no transactions line"
  fi
  mb_run btrfs filesystem sync "$MOUNTPOINT" || mb_warn "sync after sysbench failed"
  probe_space after-write "branch=$snap"
  write_excl=$(du_excl "$snap")
  mb_metric space space_sysbench_bytes "$(space_delta "$rows_excl" "$write_excl")" bytes
  mb_metric space space_after_write_exclusive_bytes "$write_excl" bytes
  if [ -n "$DATADIR_BYTES" ] && [ "$DATADIR_BYTES" -gt 0 ]; then
    mb_metric derived snapshot_ms_per_data_gib "$(awk -v ms="$snapshot_ms" -v bytes="$DATADIR_BYTES" 'BEGIN { printf "%.6f", ms / (bytes / 1073741824) }')" "ms/GiB"
  fi
  start=$(mb_now_ms)
  stop_instance "$rundir"
  mb_metric branch branch_stop_ms "$(mb_elapsed_ms "$start")" ms
  copy_instance_logs "$rundir" "$run_dir"
  if [ "$MDB_KEEP" -eq 0 ]; then
    start=$(mb_now_ms)
    if mb_run btrfs subvolume delete "$snap"; then
      mb_metric space snapshot_delete_ms "$(mb_elapsed_ms "$start")" ms
    else
      mb_warn "could not delete $snap; it keeps space in the image"
    fi
  fi
  return 0
}

# --------------------------------------------------------------- summary

write_summary() {
  python3 - "$MDB_CSV" "$ARTIFACT_DIR/summary.md" "$LABEL" "$SIZE_GIB" "$RUNS" "$CONTAINER" <<'PY'
import csv
import statistics
import sys

csv_path, out_path, label, size_gib, runs, container = sys.argv[1:7]
rows = []
try:
    with open(csv_path, newline='', encoding='utf-8') as handle:
        for row in csv.DictReader(handle):
            try:
                value = float(row['value'])
            except (KeyError, TypeError, ValueError):
                continue
            rows.append((row['phase'], row['metric'], row['unit'], value))
except OSError as error:
    print('summary: cannot read %s: %s' % (csv_path, error), file=sys.stderr)
    raise SystemExit(1)

groups = {}
for phase, metric, unit, value in rows:
    groups.setdefault((phase, metric, unit), []).append(value)


def fmt(value, unit):
    if unit == 'bytes':
        return '%d (%.1f MiB)' % (int(value), value / 1048576.0)
    if unit in ('ms', 'x', 'pct', 'tps', 'qps'):
        return '%.3f' % value
    if abs(value - int(value)) < 1e-9:
        return '%d' % int(value)
    return '%.3f' % value


def stat(values):
    return len(values), statistics.median(values), min(values), max(values)


keys = [
    ('prepare', 'stand_downtime_ms', 'Простой реплики на копию датадира'),
    ('prepare', 'copy_ms', 'Копия датадира (docker cp)'),
    ('prepare', 'datadir_bytes', 'Размер датадира'),
    ('snapshot', 'snapshot_cmd_ms', 'CoW-снапшот (btrfs subvolume snapshot)'),
    ('snapshot', 'snapshot_sync_ms', 'Сброс на диск после снапшота'),
    ('branch', 'branch_start_ms', 'Старт второй базы до коннекта'),
    ('branch', 'branch_ready_ms', 'Старт второй базы до SELECT 1'),
    ('space', 'space_rows_bytes', 'Прирост места после N строк'),
    ('space', 'space_sysbench_bytes', 'Прирост места после sysbench'),
    ('write', 'write_branch_tps', 'TPS на ветке'),
    ('degradation', 'main_probe_p50_ratio', 'Просадка p50 живого инстанса'),
    ('derived', 'snapshot_ms_per_data_gib', 'Снапшот на GiB данных'),
]
by_key = {}
for (phase, metric, unit), values in groups.items():
    by_key[(phase, metric)] = (unit, values)

lines = []
lines.append('# Сырой Btrfs-бранчинг: %s' % label)
lines.append('')
lines.append('Стенд: копия `%s`, образ %s GiB, прогонов %s. Метод: writable' % (container, size_gib, runs))
lines.append('`btrfs subvolume snapshot` из `main`, второй `mariadbd` на снапшоте,')
lines.append('`--space-rows` строк в InnoDB-таблицу, затем sysbench. Место —')
lines.append('`btrfs filesystem du -s --raw` до и после записи.')
lines.append('')
lines.append('Это **не branchctl**: один writable-снапшот без read-only + reflink-клона')
lines.append('и без `branch create`, поэтому числа не сравниваются с `branch_cmd_ms`')
lines.append('из `run_branch_bench.sh`. Смысл — стоимость CoW-снапшота и старта второй')
lines.append('базы на этом хосте.')
lines.append('')
lines.append('Медиана, min и max по прогонам; для `prepare` одна строка, поэтому n=1.')
lines.append('')
lines.append('## Ключевые числа')
lines.append('')
lines.append('| Что | метрика | медиана | min | max | n |')
lines.append('|---|---|---|---|---|---|')
for phase, metric, title in keys:
    item = by_key.get((phase, metric))
    if item is None:
        continue
    unit, values = item
    n, median, low, high = stat(values)
    lines.append('| %s | `%s.%s` | %s | %s | %s | %d |' % (title, phase, metric, fmt(median, unit), fmt(low, unit), fmt(high, unit), n))
lines.append('')
if not rows:
    lines.append('В `metrics.csv` нет числовых строк: прогон не дошёл до измерений.')
    lines.append('')

phase_order = ['prepare', 'snapshot', 'branch', 'space', 'write', 'degradation', 'derived']


def phase_rank(item):
    phase = item[0]
    if phase in phase_order:
        return (phase_order.index(phase), phase)
    return (len(phase_order), phase)


lines.append('## Все метрики')
lines.append('')
lines.append('| фаза | метрика | ед. | n | медиана | min | max |')
lines.append('|---|---|---|---|---|---|---|')
for (phase, metric, unit), values in sorted(groups.items(), key=lambda item: (phase_rank(item[0]), item[0][1], item[0][2])):
    n, median, low, high = stat(values)
    lines.append('| %s | `%s` | %s | %d | %s | %s | %s |' % (phase, metric, unit, n, fmt(median, unit), fmt(low, unit), fmt(high, unit)))
lines.append('')
lines.append('Скрипт останавливает реплику на время `docker cp`; это видно в')
lines.append('`prepare.stand_downtime_ms`, а не в метриках снапшота. `main_probe_*`')
lines.append('снят через `docker exec ... SELECT 1` на живом контейнере: это грубая')
lines.append('оценка просадки по round-trip, а не TPS основного инстанса.')

with open(out_path, 'w', encoding='utf-8') as handle:
    handle.write('\n'.join(lines) + '\n')
PY
}

# --------------------------------------------------------------- cleanup

copy_diagnostics() {
  local dest=$ARTIFACT_DIR/diagnostics dir
  [ -n "${ARTIFACT_DIR:-}" ] || return 0
  mkdir -p "$dest"
  if [ -n "${RUNROOT:-}" ] && [ -d "$RUNROOT" ]; then
    for dir in "$RUNROOT"/*/; do
      [ -d "$dir" ] || continue
      copy_instance_logs "$dir" "$dest/$(basename "$dir")"
    done
  fi
  if [ -n "${STATE_FILE:-}" ] && [ -f "$STATE_FILE" ]; then
    cp -a -- "$STATE_FILE" "$dest/raw.env" 2>/dev/null || true
  fi
}

cleanup_storage() {
  local attached
  if mounted; then
    mb_log "unmount $MOUNTPOINT"
    if ! mb_run umount -- "$MOUNTPOINT"; then
      mb_warn "cannot unmount $MOUNTPOINT; leaving $IMAGE for inspection"
      return 0
    fi
  fi
  if [ -n "${LOOP:-}" ] && [ -e "$LOOP" ]; then
    if ! mb_run losetup -d -- "$LOOP"; then
      mb_warn "cannot detach $LOOP; leaving $IMAGE"
      return 0
    fi
  fi
  attached=$(loop_for_image)
  if [ -n "$attached" ]; then
    mb_warn "image is still attached as $attached; leaving it"
    return 0
  fi
  mb_safe_rm_rf "$IMAGE" || mb_warn "could not remove $IMAGE"
  if [ -d "$RUNROOT" ]; then mb_safe_rm_rf "$RUNROOT" || mb_warn "could not remove $RUNROOT"; fi
  rm -f -- "$STATE_FILE" 2>/dev/null || true
}

cleanup() {
  local rc=$? pidfile
  if [ "${MDB_CLEANUP_DONE:-0}" -eq 1 ]; then return 0; fi
  MDB_CLEANUP_DONE=1
  trap - EXIT INT TERM
  set +e
  if [ "$MDB_DRY_RUN" -eq 0 ]; then
    if [ -n "${RUNROOT:-}" ] && [ -d "$RUNROOT" ]; then
      for pidfile in "$RUNROOT"/*/mysqld.pid; do
        [ -e "$pidfile" ] || continue
        stop_instance "$(dirname "$pidfile")"
      done
    fi
    if [ -n "${ACTIVE_RUNDIR:-}" ] && [ -n "${ACTIVE_PID:-}" ]; then stop_instance "$ACTIVE_RUNDIR"; fi
    if [ "${CONTAINER_STOPPED:-0}" -eq 1 ]; then
      start_container || mb_warn "container $CONTAINER is still stopped; start it manually"
    fi
    if [ "$MDB_KEEP" -eq 0 ] && [ -f "$MDB_ROOT/$MDB_ROOT_MARKER" ]; then
      if [ "$rc" -ne 0 ]; then copy_diagnostics; fi
      cleanup_storage
    elif [ "$MDB_KEEP" -eq 1 ]; then
      mb_log "--keep: image, snapshots and logs retained under $MDB_ROOT"
    fi
  fi
  if [ "$rc" -ne 0 ]; then
    printf "[%s] raw run failed with exit code %s; artifacts: %s\n" "$(date +%H:%M:%S)" "$rc" "${ARTIFACT_DIR:-none}" >&2
  fi
  exit "$rc"
}

# ------------------------------------------------------------------- main

main() {
  local rc run
  MDB_LABEL=$LABEL
  MDB_FS=btrfs
  MDB_SIZE_GIB=$SIZE_GIB
  MDB_RUN=0
  if mb_is_dry; then print_plan; return 0; fi
  if [ "$CHECK_ONLY" -eq 1 ]; then preflight; return $?; fi
  require_root
  require_linux
  if ! preflight; then mb_die "preflight failed; fix the FAIL lines above"; fi
  prepare_artifact_dir
  ensure_root
  mkdir -p "$MDB_ROOT/locks"
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then mb_die "another raw run holds $LOCK_FILE"; fi
  trap cleanup EXIT INT TERM
  mb_meta_set label "$LABEL"
  mb_meta_set method raw-btrfs
  mb_meta_set container "$CONTAINER"
  mb_meta_set image "$IMAGE"
  mb_meta_set mountpoint "$MOUNTPOINT"
  mb_meta_set size_gib "$SIZE_GIB"
  mb_meta_set runs "$RUNS"
  mb_meta_set server "$MDB_SERVER"
  mb_meta_set server_version "$(server_version "$MDB_SERVER")"
  mb_meta_set client "$MDB_CLIENT"
  mb_meta_set client_version "$(client_version "$MDB_CLIENT")"
  mb_meta_set container_server_version "$(container_server_version)"
  mb_meta_set mariadb_user "$MDB_USER"
  mb_meta_set sysbench_version "$(sysbench --version 2>/dev/null | head -n 1)"
  mb_meta_set bench_db "$BENCH_DB"
  mb_meta_set tables "$TABLES"
  mb_meta_set table_size "$TABLE_SIZE"
  mb_meta_set space_rows "$SPACE_ROWS"
  mb_meta_set write_workload "$WRITE_WORKLOAD"
  mb_meta_set write_seconds "$WRITE_SECONDS"
  mb_meta_set write_threads "$WRITE_THREADS"
  mb_meta_set probe_seconds "$PROBE_SECONDS"
  if [ -n "$DATADIR_SRC" ]; then
    mb_meta_set copy_method "local cp -a from --datadir-src (container untouched)"
    mb_meta_set datadir_src "$DATADIR_SRC"
  else
    mb_meta_set copy_method "docker stop + docker cp + docker start"
  fi
  mb_meta_set started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mb_meta_set kernel "$(uname -r)"
  mb_meta_set cpu_count "$(nproc 2>/dev/null || echo unknown)"
  mb_csv_init "$ARTIFACT_DIR/metrics.csv"
  rc=0
  if ! prepare_storage; then rc=1; fi
  if [ "$rc" -eq 0 ] && ! prepare_main; then rc=1; fi
  if [ "$rc" -eq 0 ] && ! prepare_fixture; then rc=1; fi
  if [ "$rc" -eq 0 ]; then check_headroom || rc=1; fi
  run=1
  while [ "$rc" -eq 0 ] && [ "$run" -le "$RUNS" ]; do
    if ! phase_run "$run"; then rc=1; break; fi
    run=$((run + 1))
  done
  MDB_RUN=0
  mb_meta_set finished_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ "$rc" -eq 0 ]; then mb_meta_set status ok; else mb_meta_set status failed; fi
  if ! write_summary; then mb_warn "could not write summary.md"; fi
  if ! mb_meta_flush; then mb_warn "could not write meta.json"; fi
  printf "\nartifacts: %s\n" "$ARTIFACT_DIR" >&2
  if [ "$rc" -eq 0 ]; then
    mb_log "done: $RUNS run(s) on the Btrfs image"
  else
    mb_log "done with failures; see $ARTIFACT_DIR/run.log"
  fi
  return "$rc"
}

main "$@"
