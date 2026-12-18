#!/usr/bin/env bash
# run_lvm_thin_branch.sh - LVM thin snapshot arm (block-level CoW, ext4 on top).
#
# A third, block-level way to get an instant branch next to the Btrfs subvolume
# snapshot (run_raw_branch.sh) and the XFS reflink copy (run_xfs_branch.sh):
# the datadir sits on an ext4-formatted LVM thin LV; lvcreate -s makes the
# snapshot, the snapshot is mounted and a second mariadbd is started on it.
#
# Usage: sudo bash bench/branching/run_lvm_thin_branch.sh --size-gib 10 --runs 3 --label thin-10g
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source-path=SCRIPTDIR
. "$SCRIPT_DIR/lib/common.sh"

PROG=$(basename "$0")
SIZE_GIB=10
RUNS=3
LABEL=
ROOT=/var/tmp/branch-thin
DATADIR_SRC=
KEEP=0
CONTAINER=${MDB_RAW_CONTAINER:-cdc-bench-replica}
VG=vgbr
LOOP=
VG_ACTIVE=0
CONTAINER_STOPPED=0
SERVER_PID=
ARTIFACT_DIR=

usage() {
  cat <<USAGE
Usage: $PROG [options]

LVM thin snapshot arm: the datadir lives on an ext4-formatted LVM thin LV in a
loop image on the SSD. A thin snapshot (lvcreate -s) is the branch.

  --size-gib N      main LV size in GiB (default 10)
  --runs N          repetitions (default 3)
  --label NAME      artifact directory name (default thin-<size>g-<utc>)
  --root DIR        work root (default /var/tmp/branch-thin)
  --datadir-src DIR copy the datadir from DIR instead of docker stop/cp
  --container NAME  docker container with the source datadir (default cdc-bench-replica)
  --keep            keep the LV/VG/image for inspection
USAGE
}

while [ $# -gt 0 ]; do
  case $1 in
    --size-gib) shift; SIZE_GIB=${1:-}; [ -n "$SIZE_GIB" ] || { echo "--size-gib needs a value" >&2; exit 2; } ;;
    --size-gib=*) SIZE_GIB=${1#*=} ;;
    --runs) shift; RUNS=${1:-}; [ -n "$RUNS" ] || { echo "--runs needs a value" >&2; exit 2; } ;;
    --runs=*) RUNS=${1#*=} ;;
    --label) shift; LABEL=${1:-}; [ -n "$LABEL" ] || { echo "--label needs a value" >&2; exit 2; } ;;
    --label=*) LABEL=${1#*=} ;;
    --root) shift; ROOT=${1:-}; [ -n "$ROOT" ] || { echo "--root needs a value" >&2; exit 2; } ;;
    --root=*) ROOT=${1#*=} ;;
    --datadir-src) shift; DATADIR_SRC=${1:-}; [ -n "$DATADIR_SRC" ] || { echo "--datadir-src needs a value" >&2; exit 2; } ;;
    --datadir-src=*) DATADIR_SRC=${1#*=} ;;
    --container) shift; CONTAINER=${1:-}; [ -n "$CONTAINER" ] || { echo "--container needs a value" >&2; exit 2; } ;;
    --keep) KEEP=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

case $SIZE_GIB in ''|*[!0-9]*) echo "--size-gib must be a number" >&2; exit 2 ;; esac
case $RUNS in ''|*[!0-9]*) echo "--runs must be a number" >&2; exit 2 ;; esac
[ -n "$LABEL" ] || LABEL="thin-${SIZE_GIB}g-$(date -u +%H%M%S)"

POOL_GIB=$((SIZE_GIB + 10))
OUTER_GIB=$((POOL_GIB + 4))
IMG="$ROOT/images/thin-${SIZE_GIB}g.img"
MAIN_MNT="$ROOT/mnt/main"
MAIN_RUN="$ROOT/run/main"
SNAP_RUN="$ROOT/run/snap"
ARTIFACT_DIR="$MDB_ARTIFACTS_ROOT/$LABEL"
export MDB_RUN_LOG="$ARTIFACT_DIR/run.log"
MDB_CSV="$ARTIFACT_DIR/metrics.csv"
MDB_LABEL="$LABEL"
MDB_FS="lvmthin"
MDB_SIZE_GIB="$SIZE_GIB"
MDB_RUN=0

pool_used() {
  local pct size
  pct=$(lvs --noheadings --nosuffix -o data_percent "$VG/pool" 2>/dev/null | tr -d ' ')
  size=$(lvs --noheadings --nosuffix --units b -o lv_size "$VG/pool" 2>/dev/null | tr -d ' ')
  awk -v p="${pct:-0}" -v s="${size:-0}" 'BEGIN { printf "%d", p * s / 100 }'
}

wait_ready() { # socket timeout_s
  local sock=$1 max=${2:-120} i=0
  while [ "$i" -lt $((max * 4)) ]; do
    if "$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$sock" --user=root -e "SELECT 1" >/dev/null 2>&1; then return 0; fi
    if [ -n "$SERVER_PID" ] && ! kill -0 "$SERVER_PID" 2>/dev/null; then return 1; fi
    sleep 0.25
    i=$((i + 1))
  done
  return 1
}

start_server() { # rundir datadir
  local rundir=$1 datadir=$2 cnf
  mkdir -p "$rundir"
  chown "$MDB_USER:$MDB_USER" "$rundir"
  chmod 0750 "$rundir"
  cnf="$rundir/server.cnf"
  {
    printf '[mariadbd]\n'
    printf 'datadir=%s\n' "$datadir"
    printf 'socket=%s\n' "$rundir/mysqld.sock"
    printf 'pid-file=%s\n' "$rundir/mysqld.pid"
    printf 'log-error=%s\n' "$rundir/mysqld.err"
    printf 'skip-networking\n'
    printf 'skip-log-bin\n'
    printf 'skip-name-resolve\n'
    printf 'plugin-maturity=gamma\n'
    printf 'character-set-server=utf8mb4\n'
    printf 'collation-server=utf8mb4_general_ci\n'
    printf 'innodb-buffer-pool-size=128M\n'
  } > "$cnf"
  chmod 0644 "$cnf"
  : > "$rundir/server-console.log"
  chown "$MDB_USER:$MDB_USER" "$rundir/server-console.log"
  "$MDB_SERVER" --defaults-file="$cnf" --user="$MDB_USER" >>"$rundir/server-console.log" 2>&1 &
  SERVER_PID=$!
  wait_ready "$rundir/mysqld.sock" 120
}

stop_server() { # rundir
  local rundir=$1
  local sock="$rundir/mysqld.sock"
  local i=0
  "$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$sock" --user=root -e SHUTDOWN >/dev/null 2>&1 || true
  while [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 0.25; i=$((i + 1)); done
  if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then kill "$SERVER_PID" 2>/dev/null || true; fi
  SERVER_PID=
}

cleanup() {
  set +e
  if [ -n "$SERVER_PID" ]; then stop_server "$SNAP_RUN" 2>/dev/null; stop_server "$MAIN_RUN" 2>/dev/null; fi
  umount "$ROOT/mnt/snap" 2>/dev/null
  umount "$MAIN_MNT" 2>/dev/null
  if [ "$VG_ACTIVE" -eq 1 ] && [ "$KEEP" -eq 0 ]; then vgremove -f "$VG" >/dev/null 2>&1; fi
  if [ -n "$LOOP" ] && [ "$KEEP" -eq 0 ]; then pvremove -f "$LOOP" >/dev/null 2>&1; losetup -d "$LOOP" 2>/dev/null; fi
  if [ "$KEEP" -eq 0 ]; then rm -f "$IMG"; fi
  if [ "$CONTAINER_STOPPED" -eq 1 ]; then docker start "$CONTAINER" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT

mkdir -p "$ARTIFACT_DIR" "$ROOT/images" "$ROOT/mnt" "$ROOT/run"
printf 'timestamp,label,run,phase,metric,value,unit,fs,size_gib,note\n' > "$MDB_CSV"

# ---- storage: loop image -> PV -> VG -> thin pool -> main LV (ext4)
t0=$(mb_now_ms)
fallocate -l "${OUTER_GIB}G" "$IMG"
mb_metric prepare image_create_ms "$(mb_elapsed_ms "$t0")" ms
LOOP=$(losetup --find --show "$IMG")
pvcreate -q "$LOOP"
vgcreate -q "$VG" "$LOOP"
VG_ACTIVE=1
lvcreate -q -L "${POOL_GIB}G" -T "$VG/pool"
t0=$(mb_now_ms)
lvcreate -q -V "${SIZE_GIB}G" -T "$VG/pool" -n main
udevadm settle --timeout=10 2>/dev/null || sleep 1
mkfs.ext4 -q -m 0 -L thin-main "/dev/$VG/main"
mb_metric prepare lv_mkfs_ms "$(mb_elapsed_ms "$t0")" ms
mkdir -p "$MAIN_MNT"
mount -o noatime "/dev/$VG/main" "$MAIN_MNT"
mb_log "main LV mounted at $MAIN_MNT"

# ---- datadir
if [ -n "$DATADIR_SRC" ]; then
  mb_log "copying datadir $DATADIR_SRC"
  t0=$(mb_now_ms)
  mkdir -p "$MAIN_MNT/datadir"
  cp -a "$DATADIR_SRC/." "$MAIN_MNT/datadir/"
  mb_metric prepare copy_ms "$(mb_elapsed_ms "$t0")" ms
else
  mb_log "stopping $CONTAINER for a consistent datadir copy"
  docker stop --time 120 "$CONTAINER" >/dev/null
  CONTAINER_STOPPED=1
  t0=$(mb_now_ms)
  docker cp "$CONTAINER:/var/lib/mysql/." "$MAIN_MNT/datadir/"
  mb_metric prepare copy_ms "$(mb_elapsed_ms "$t0")" ms
  docker start "$CONTAINER" >/dev/null
  CONTAINER_STOPPED=0
fi
chown -R "$MDB_USER:$MDB_USER" "$MAIN_MNT/datadir"
mb_metric prepare datadir_bytes "$(du -sb "$MAIN_MNT/datadir" | cut -f1)" bytes
mb_metric prepare datadir_files "$(find "$MAIN_MNT/datadir" -type f | wc -l | tr -d ' ')" count

# ---- boot main, create a small fixed-rows table, stop it
t0=$(mb_now_ms)
start_server "$MAIN_RUN" "$MAIN_MNT/datadir"
mb_metric prepare main_ready_ms "$(mb_elapsed_ms "$t0")" ms
main_sock="$MAIN_RUN/mysqld.sock"
"$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$main_sock" --user=root -e \
  'CREATE DATABASE IF NOT EXISTS thin_branch; CREATE TABLE IF NOT EXISTS thin_branch.fixed_rows (id INT NOT NULL PRIMARY KEY, k INT NOT NULL, pad VARBINARY(64) NOT NULL DEFAULT "") ENGINE=InnoDB'
stop_server "$MAIN_RUN"
umount "$MAIN_MNT"   # snapshot the LV with the ext4 file system cleanly unmounted

# ---- runs
for run in $(seq 1 "$RUNS"); do
  MDB_RUN=$run
  snap_lv="$VG/snap$run"
  snap_mnt="$ROOT/mnt/snap"
  mkdir -p "$snap_mnt"
  used_before=$(pool_used)
  t0=$(mb_now_ms)
  lvcreate -q -s -n "snap$run" "$VG/main"
  t1=$(mb_now_ms)
  # A thin snapshot is created with the activation-skip flag; clear it and
  # activate the LV, otherwise /dev/<vg>/<snap> never appears and mount fails.
  lvchange -kn "$VG/snap$run" >/dev/null
  lvchange -ay "$VG/snap$run" >/dev/null
  udevadm settle --timeout=10 2>/dev/null || sleep 1
  snap_ms=$(mb_elapsed_ms "$t0")
  mb_metric snapshot snapshot_cmd_ms "$snap_ms" ms
  mb_metric snapshot snapshot_lvcreate_ms "$((t1 - t0))" ms
  mb_metric snapshot snapshot_activate_ms "$(( $(mb_now_ms) - t1 ))" ms
  mount -o noatime "/dev/$snap_lv" "$snap_mnt"
  used_after=$(pool_used)
  mb_metric snapshot snapshot_space_bytes "$((used_after - used_before))" bytes
  t0=$(mb_now_ms)
  if ! start_server "$SNAP_RUN" "$snap_mnt/datadir"; then mb_log "snapshot mariadbd did not start (run $run)"; exit 1; fi
  mb_metric branch branch_ready_ms "$(mb_elapsed_ms "$t0")" ms
  sock="$SNAP_RUN/mysqld.sock"
  t0=$(mb_now_ms)
  "$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$sock" --user=root --database=thin_branch -e \
    "INSERT INTO fixed_rows (id,k,pad) SELECT seq, seq % 97, REPEAT('a', 32) FROM seq_1_to_20000"
  mb_metric write rows_insert_ms "$(mb_elapsed_ms "$t0")" ms
  used_written=$(pool_used)
  mb_metric snapshot snapshot_space_after_write_bytes "$((used_written - used_after))" bytes
  stop_server "$SNAP_RUN"
  umount "$snap_mnt"
  lvremove -q -f "/dev/$snap_lv"
  mb_log "run $run: snapshot ${snap_ms} ms, ..."
done

echo "ARTIFACTS $ARTIFACT_DIR"
