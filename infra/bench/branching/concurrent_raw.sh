#!/usr/bin/env bash
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/lib/e4.sh"

FS=
SRC=
IMG_GIB=
RUNS=3
KS="1 2 4 8 16"
OUT=
VG=vgcc

while [ $# -gt 0 ]; do
  case $1 in
    --fs) FS=$2; shift ;;
    --src) SRC=$2; shift ;;
    --img-gib) IMG_GIB=$2; shift ;;
    --runs) RUNS=$2; shift ;;
    --ks) KS=$2; shift ;;
    --out) OUT=$2; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$FS" ] && [ -n "$SRC" ] && [ -n "$IMG_GIB" ] && [ -n "$OUT" ] || { echo "need --fs --src --img-gib --out" >&2; exit 2; }

NAME=cc-$FS
RUNS_DIR=$E4_ROOT/$NAME.run
mkdir -p "$OUT" "$RUNS_DIR"
CSV=$OUT/jobs.csv
echo "fs,run,k,job,snap_ms,ready_ms,end_ms,rss_kib,ok" > "$CSV"
{
  echo "fs=$FS"; echo "src=$SRC"; echo "bytes=$(du -sb "$SRC" | cut -f1)"; echo "img_gib=$IMG_GIB"
  echo "kernel=$(uname -r)"; echo "load=$(cut -d' ' -f1-3 /proc/loadavg)"; echo "start=$(date -u +%FT%TZ)"
} > "$OUT/meta.txt"

THIN_LOOP=
cleanup() {
  set +e
  for r in "$RUNS_DIR"/*/; do [ -S "$r/server.sock" ] && e4_stop "$r"; done
  if [ "$FS" = thin ]; then
    for m in "$E4_ROOT/$NAME".m*; do mountpoint -q "$m" && umount "$m"; rmdir "$m" 2>/dev/null; done
    [ -n "$THIN_LOOP" ] && vgremove -q -f "$VG" >/dev/null 2>&1
    [ -n "$THIN_LOOP" ] && losetup -d "$THIN_LOOP"
    rm -f "$E4_ROOT/$NAME.img"
  else
    e4_img_down "$NAME"
  fi
  rm -rf "$RUNS_DIR"
}
trap cleanup EXIT

mkdir -p "$E4_ROOT"
if [ "$FS" = thin ]; then
  fallocate -l "${IMG_GIB}G" "$E4_ROOT/$NAME.img"
  THIN_LOOP=$(losetup --find --show "$E4_ROOT/$NAME.img")
  pvcreate -q "$THIN_LOOP" >/dev/null
  vgcreate -q "$VG" "$THIN_LOOP" >/dev/null
  lvcreate -q -l 90%VG -T "$VG/pool" >/dev/null
  lvcreate -q -V "$(( IMG_GIB / 2 ))G" -T "$VG/pool" -n main >/dev/null
  mkfs.ext4 -q -F "/dev/$VG/main" >/dev/null
  mkdir -p "$E4_ROOT/$NAME.mmain"
  mount -o noatime "/dev/$VG/main" "$E4_ROOT/$NAME.mmain"
  MAIN=$E4_ROOT/$NAME.mmain/data
else
  MNT=$(e4_img_up "$NAME" "$IMG_GIB" "$FS")
  MAIN=$MNT/main
  [ "$FS" = btrfs ] && btrfs subvolume create "$MAIN" >/dev/null || mkdir -p "$MAIN"
fi
mkdir -p "$MAIN"
cp -a --reflink=never "$SRC/." "$MAIN/"
chown -R "$E4_USER:$E4_USER" "$MAIN"
sync -f "$MAIN"
case $FS in
  btrfs) btrfs subvolume snapshot -r "$MAIN" "$MNT/base" >/dev/null; BASE=$MNT/base; btrfs filesystem sync "$MNT" >/dev/null ;;
  xfs) BASE=$MAIN ;;
  thin) umount "$E4_ROOT/$NAME.mmain" ;;
esac

job() {
  local run=$1 k=$2 i=$3 t0 t1 t2 dir rdir ok=1
  rdir=$RUNS_DIR/$i
  t0=$(e4_now_ms)
  case $FS in
    btrfs) btrfs subvolume snapshot "$BASE" "$MNT/br$i" >/dev/null || ok=0; dir=$MNT/br$i ;;
    xfs) cp -a --reflink=always "$BASE" "$MNT/br$i" || ok=0; dir=$MNT/br$i ;;
    thin)
      { lvcreate -q -s -n "br$i" "$VG/main" >/dev/null && lvchange -kn "$VG/br$i" >/dev/null && lvchange -ay "$VG/br$i" >/dev/null; } || ok=0
      udevadm settle
      mkdir -p "$E4_ROOT/$NAME.m$i"
      mount -o noatime "/dev/$VG/br$i" "$E4_ROOT/$NAME.m$i" || ok=0
      dir=$E4_ROOT/$NAME.m$i/data ;;
  esac
  t1=$(e4_now_ms)
  e4_cnf "$dir" "$rdir" 64M
  e4_start "$rdir"
  e4_wait_ready "$rdir" 300 || ok=0
  t2=$(e4_now_ms)
  echo "$t0 $((t1 - t0)) $((t2 - t1)) $t2 $ok" > "$RUNS_DIR/job$i.res"
}

destroy() {
  local i=$1
  case $FS in
    btrfs) btrfs subvolume delete "$MNT/br$i" >/dev/null ;;
    xfs) rm -rf "$MNT/br$i" ;;
    thin) umount "$E4_ROOT/$NAME.m$i"; rmdir "$E4_ROOT/$NAME.m$i"; lvremove -q -f "$VG/br$i" >/dev/null ;;
  esac
}

for r in $(seq 1 "$RUNS"); do
  for k in $KS; do
    rm -f "$RUNS_DIR"/job*.res
    T0=$(e4_now_ms)
    pids=()
    for i in $(seq 1 "$k"); do job "$r" "$k" "$i" & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p" || true; done
    total_rss=0
    for i in $(seq 1 "$k"); do
      read -r s0 snap ready t2 ok < "$RUNS_DIR/job$i.res"
      rss=$(e4_rss_kib "$(cat "$RUNS_DIR/$i/server.pid" 2>/dev/null || echo 0)")
      total_rss=$((total_rss + rss))
      echo "$FS,$r,$k,$i,$snap,$ready,$((t2 - T0)),$rss,$ok" >> "$CSV"
    done
    span=$(awk -F, -v r="$r" -v k="$k" '$2 == r && $3 == k && $7 > m {m = $7} END {print m}' "$CSV")
    e4_log "$FS run $r k=$k: makespan $span ms, rss total $((total_rss / 1024)) MiB"
    for i in $(seq 1 "$k"); do e4_stop "$RUNS_DIR/$i" & done
    wait
    for i in $(seq 1 "$k"); do destroy "$i"; rm -rf "${RUNS_DIR:?}/$i"; done
    case $FS in
      btrfs) btrfs subvolume sync "$MNT" >/dev/null ;;
      xfs) sync -f "$MNT" ;;
    esac
  done
done
echo "end=$(date -u +%FT%TZ)" >> "$OUT/meta.txt"
