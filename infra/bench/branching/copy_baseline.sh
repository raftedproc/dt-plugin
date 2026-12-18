#!/usr/bin/env bash
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/lib/e4.sh"

SRC=
LABEL=
IMG_GIB=
RUNS=3
SAME=1
MB_PREFIX=
OUT=

while [ $# -gt 0 ]; do
  case $1 in
    --src) SRC=$2; shift ;;
    --label) LABEL=$2; shift ;;
    --img-gib) IMG_GIB=$2; shift ;;
    --runs) RUNS=$2; shift ;;
    --same-device) SAME=$2; shift ;;
    --mb-prefix) MB_PREFIX=$2; shift ;;
    --out) OUT=$2; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$SRC" ] && [ -n "$LABEL" ] && [ -n "$IMG_GIB" ] && [ -n "$OUT" ] || { echo "need --src --label --img-gib --out" >&2; exit 2; }
[ -d "$SRC/mysql" ] || { echo "$SRC is not a datadir" >&2; exit 2; }

NAME=copy-$LABEL
mkdir -p "$OUT"
CSV=$OUT/copy.csv
echo "label,run,method,bytes,cmd_ms,sync_ms,total_ms,used_delta,ready_ms" > "$CSV"
RUNS_DIR=$E4_ROOT/$NAME.run
SRC_RUN=$E4_ROOT/$NAME.srcrun

cleanup() {
  set +e
  for r in "$RUNS_DIR" "$SRC_RUN"; do
    [ -S "$r/server.sock" ] && e4_stop "$r"
  done
  for d in "$RUNS_DIR"/*/; do
    [ -S "$d/server.sock" ] && e4_stop "$d"
  done
  e4_img_down "$NAME"
  rm -rf "$RUNS_DIR" "$SRC_RUN"
}
trap cleanup EXIT

BYTES=$(du -sb "$SRC" | cut -f1)
FILES=$(find "$SRC" -type f | wc -l)
e4_log "src $SRC bytes=$BYTES files=$FILES"
{
  echo "label=$LABEL"
  echo "src=$SRC"
  echo "bytes=$BYTES"
  echo "files=$FILES"
  echo "img_gib=$IMG_GIB"
  echo "kernel=$(uname -r)"
  echo "load=$(cut -d' ' -f1-3 /proc/loadavg)"
  echo "cp=$(cp --version | head -1)"
  echo "start=$(date -u +%FT%TZ)"
} > "$OUT/meta.txt"
sync -f "$SRC"

MNT=$(e4_img_up "$NAME" "$IMG_GIB" btrfs)
mkdir -p "$RUNS_DIR"

start_ready() {
  local datadir=$1 run=$2 t0
  chown -R "$E4_USER:$E4_USER" "$datadir"
  e4_cnf "$datadir" "$run" 64M
  t0=$(e4_now_ms)
  e4_start "$run"
  e4_wait_ready "$run" 300
  echo $(( $(e4_now_ms) - t0 ))
  e4_stop "$run"
}

delete_subvol() {
  local path=$1 method=$2 run=$3 t0 t1 t2 bytes
  bytes=$(du -sb "$path" | cut -f1)
  t0=$(e4_now_ms)
  btrfs subvolume delete "$path" >/dev/null
  t1=$(e4_now_ms)
  btrfs subvolume sync "$MNT" >/dev/null
  t2=$(e4_now_ms)
  echo "$LABEL,$run,$method,$bytes,$((t1 - t0)),$((t2 - t1)),$((t2 - t0)),," >> "$CSV"
}

copy_run() {
  local from=$1 to=$2 method=$3 run=$4 u0 u1 t0 t1 t2 ready
  e4_cold "$from"
  btrfs filesystem sync "$MNT" >/dev/null
  u0=$(e4_used_bytes "$MNT")
  btrfs subvolume create "$to" >/dev/null
  t0=$(e4_now_ms)
  cp -a --reflink=never "$from/." "$to/"
  t1=$(e4_now_ms)
  btrfs filesystem sync "$MNT" >/dev/null
  t2=$(e4_now_ms)
  u1=$(e4_used_bytes "$MNT")
  ready=$(start_ready "$to" "$RUNS_DIR/$method-$run")
  echo "$LABEL,$run,$method,$BYTES,$((t1 - t0)),$((t2 - t1)),$((t2 - t0)),$((u1 - u0)),$ready" >> "$CSV"
  e4_log "$method run $run: cp $((t1 - t0)) ms, sync $((t2 - t1)) ms, used +$(( (u1 - u0) / 1048576 )) MiB, ready $ready ms"
}

snapshots() {
  local r t0 t1
  btrfs filesystem sync "$MNT" >/dev/null
  for r in $(seq 1 "$RUNS"); do
    t0=$(e4_now_ms)
    btrfs subvolume snapshot -r "$MNT/c1" "$MNT/s$r" >/dev/null
    t1=$(e4_now_ms)
    echo "$LABEL,$r,snapshot,$BYTES,$((t1 - t0)),,$((t1 - t0)),," >> "$CSV"
    e4_log "snapshot run $r: $((t1 - t0)) ms"
    btrfs subvolume delete "$MNT/s$r" >/dev/null
    btrfs subvolume sync "$MNT" >/dev/null
  done
}

if [ "$SAME" = 1 ]; then
  for r in $(seq 1 "$RUNS"); do
    copy_run "$SRC" "$MNT/c$r" cp_cross "$r"
    [ "$r" -eq 1 ] || delete_subvol "$MNT/c$r" delete_copy "$r"
  done
  snapshots
else
  for r in $(seq 1 "$RUNS"); do
    copy_run "$SRC" "$MNT/c$r" cp_cross "$r"
    [ "$r" -ne 1 ] || snapshots
    delete_subvol "$MNT/c$r" delete_copy "$r"
  done
fi

if [ "$SAME" = 1 ]; then
  for r in $(seq 1 "$RUNS"); do
    copy_run "$MNT/c1" "$MNT/d$r" cp_same "$r"
    delete_subvol "$MNT/d$r" delete_copy_same "$r"
  done
fi

if [ -n "$MB_PREFIX" ]; then
  [ ! -d "$MNT/c1" ] || delete_subvol "$MNT/c1" delete_copy 1
  E4_SERVER=$MB_PREFIX/bin/mariadbd
  E4_BASEDIR=$MB_PREFIX
  E4_CLIENT=$MB_PREFIX/bin/mariadb
  export E4_SERVER E4_BASEDIR E4_CLIENT
  e4_cnf "$SRC" "$SRC_RUN" 512M
  e4_start "$SRC_RUN"
  e4_wait_ready "$SRC_RUN" 600
  e4_log "source up under $(e4_sql "$SRC_RUN" -e 'SELECT VERSION()')"
  for r in $(seq 1 "$RUNS"); do
    e4_cold "$SRC"
    btrfs filesystem sync "$MNT" >/dev/null
    u0=$(e4_used_bytes "$MNT")
    btrfs subvolume create "$MNT/mb$r" >/dev/null
    t0=$(e4_now_ms)
    "$MB_PREFIX/bin/mariadb-backup" --backup --target-dir="$MNT/mb$r/b" --socket="$SRC_RUN/server.sock" --user=root > "$OUT/mb-backup-$r.log" 2>&1
    t1=$(e4_now_ms)
    btrfs filesystem sync "$MNT" >/dev/null
    t2=$(e4_now_ms)
    u1=$(e4_used_bytes "$MNT")
    echo "$LABEL,$r,mariabackup_backup,$BYTES,$((t1 - t0)),$((t2 - t1)),$((t2 - t0)),$((u1 - u0))," >> "$CSV"
    t0=$(e4_now_ms)
    "$MB_PREFIX/bin/mariadb-backup" --prepare --target-dir="$MNT/mb$r/b" > "$OUT/mb-prepare-$r.log" 2>&1
    t1=$(e4_now_ms)
    btrfs filesystem sync "$MNT" >/dev/null
    t2=$(e4_now_ms)
    ready=$(start_ready "$MNT/mb$r/b" "$RUNS_DIR/mb-$r")
    echo "$LABEL,$r,mariabackup_prepare,$BYTES,$((t1 - t0)),$((t2 - t1)),$((t2 - t0)),,$ready" >> "$CSV"
    e4_log "mariabackup run $r done, ready $ready ms"
    delete_subvol "$MNT/mb$r" delete_backup "$r"
  done
  e4_stop "$SRC_RUN"
fi

echo "end=$(date -u +%FT%TZ)" >> "$OUT/meta.txt"
e4_log "done: $CSV"
