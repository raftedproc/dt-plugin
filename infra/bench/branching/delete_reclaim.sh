#!/usr/bin/env bash
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/lib/e4.sh"

FS=
SRC=
IMG_GIB=
RUNS=3
LEVELS="0 1 8"
OUT=
VG=vge4

while [ $# -gt 0 ]; do
  case $1 in
    --fs) FS=$2; shift ;;
    --src) SRC=$2; shift ;;
    --img-gib) IMG_GIB=$2; shift ;;
    --runs) RUNS=$2; shift ;;
    --levels) LEVELS=$2; shift ;;
    --out) OUT=$2; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$FS" ] && [ -n "$SRC" ] && [ -n "$IMG_GIB" ] && [ -n "$OUT" ] || { echo "need --fs --src --img-gib --out" >&2; exit 2; }

NAME=del-$FS
RUN=$E4_ROOT/$NAME.run
mkdir -p "$OUT"
CSV=$OUT/delete.csv
echo "fs,run,tables,diverged_bytes,call_ms,sync_done_ms,free_ms,left_at_free_bytes,left_bytes,alter_ms" > "$CSV"
BYTES=$(du -sb "$SRC" | cut -f1)
{
  echo "fs=$FS"; echo "src=$SRC"; echo "bytes=$BYTES"; echo "img_gib=$IMG_GIB"
  echo "kernel=$(uname -r)"; echo "load=$(cut -d' ' -f1-3 /proc/loadavg)"; echo "start=$(date -u +%FT%TZ)"
} > "$OUT/meta.txt"

THIN_LOOP=
cleanup() {
  set +e
  [ -S "$RUN/server.sock" ] && e4_stop "$RUN"
  if [ "$FS" = thin ]; then
    for m in "$E4_ROOT/$NAME.main" "$E4_ROOT/$NAME.br"; do mountpoint -q "$m" && umount "$m"; rmdir "$m" 2>/dev/null; done
    [ -n "$THIN_LOOP" ] && vgremove -q -f "$VG" >/dev/null 2>&1
    [ -n "$THIN_LOOP" ] && losetup -d "$THIN_LOOP"
    rm -f "$E4_ROOT/$NAME.img"
  else
    e4_img_down "$NAME"
  fi
  rm -rf "$RUN"
}
trap cleanup EXIT

used_now() {
  if [ "$FS" = thin ]; then
    local pct size
    pct=$(lvs --noheadings --nosuffix -o data_percent "$VG/pool" | tr -d ' ')
    size=$(lvs --noheadings --nosuffix --units b -o lv_size "$VG/pool" | tr -d ' ')
    awk -v p="$pct" -v s="$size" 'BEGIN { printf "%d\n", p * s / 100 }'
  else
    e4_used_bytes "$MNT"
  fi
}

fs_sync() {
  case $FS in
    btrfs) btrfs filesystem sync "$MNT" >/dev/null ;;
    xfs) sync -f "$MNT" ;;
    thin) sync -f "$BR" ;;
  esac
}

mkdir -p "$E4_ROOT"
if [ "$FS" = thin ]; then
  fallocate -l "${IMG_GIB}G" "$E4_ROOT/$NAME.img"
  THIN_LOOP=$(losetup --find --show "$E4_ROOT/$NAME.img")
  pvcreate -q "$THIN_LOOP" >/dev/null
  vgcreate -q "$VG" "$THIN_LOOP" >/dev/null
  lvcreate -q -l 90%VG -T "$VG/pool" >/dev/null
  lvcreate -q -V "$(( IMG_GIB / 2 ))G" -T "$VG/pool" -n main >/dev/null
  mkfs.ext4 -q -F "/dev/$VG/main" >/dev/null
  MNT=$E4_ROOT/$NAME.main
  mkdir -p "$MNT"
  mount -o noatime "/dev/$VG/main" "$MNT"
  MAIN=$MNT/data
else
  MNT=$(e4_img_up "$NAME" "$IMG_GIB" "$FS")
  MAIN=$MNT/main
  [ "$FS" = btrfs ] && btrfs subvolume create "$MAIN" >/dev/null || mkdir -p "$MAIN"
fi
mkdir -p "$MAIN"
cp -a --reflink=never "$SRC/." "$MAIN/"
chown -R "$E4_USER:$E4_USER" "$MAIN"
sync -f "$MAIN"
[ "$FS" = thin ] && { umount "$MNT"; }

make_branch() {
  case $FS in
    btrfs) btrfs subvolume snapshot "$MAIN" "$MNT/br" >/dev/null; BR=$MNT/br ;;
    xfs) cp -a --reflink=always "$MAIN" "$MNT/br"; BR=$MNT/br ;;
    thin)
      lvcreate -q -s -n br "$VG/main" >/dev/null
      lvchange -kn "$VG/br" >/dev/null
      lvchange -ay "$VG/br" >/dev/null
      udevadm settle
      mkdir -p "$E4_ROOT/$NAME.br"
      mount -o noatime "/dev/$VG/br" "$E4_ROOT/$NAME.br"
      BR=$E4_ROOT/$NAME.br/data ;;
  esac
}

drop_branch() {
  case $FS in
    btrfs) btrfs subvolume delete "$MNT/br" >/dev/null ;;
    xfs) rm -rf "$MNT/br" ;;
    thin) lvremove -q -f "$VG/br" >/dev/null ;;
  esac
}

wait_sync() {
  case $FS in
    btrfs) btrfs subvolume sync "$MNT" >/dev/null ;;
    xfs) sync -f "$MNT" ;;
    thin) : ;;
  esac
}

for r in $(seq 1 "$RUNS"); do
  for n in $LEVELS; do
    [ "$FS" = thin ] || fs_sync
    base=$(used_now)
    make_branch
    alter_ms=0
    if [ "$n" -gt 0 ]; then
      e4_cnf "$BR" "$RUN" 256M
      e4_start "$RUN"
      e4_wait_ready "$RUN" 300
      t0=$(e4_now_ms)
      for t in $(seq 1 "$n"); do e4_sql "$RUN" -e "ALTER TABLE branch_big.sbtest$t FORCE"; done
      alter_ms=$(( $(e4_now_ms) - t0 ))
      e4_stop "$RUN"
    fi
    fs_sync
    [ "$FS" = thin ] && { umount "$E4_ROOT/$NAME.br"; }
    div=$(( $(used_now) - base ))
    target=$(( base + div / 50 + 16777216 ))
    t0=$(e4_now_ms)
    drop_branch
    t1=$(e4_now_ms)
    while [ "$(used_now)" -gt "$target" ] && [ $(( $(e4_now_ms) - t0 )) -lt 120000 ]; do sleep 0.05; done
    t3=$(e4_now_ms)
    left_early=$(( $(used_now) - base ))
    wait_sync
    t2=$(e4_now_ms)
    left=$(( $(used_now) - base ))
    echo "$FS,$r,$n,$div,$((t1 - t0)),$((t2 - t0)),$((t3 - t0)),$left_early,$left,$alter_ms" >> "$CSV"
    e4_log "$FS run $r tables $n: diverged $((div / 1048576)) MiB, call $((t1 - t0)) ms, free $((t3 - t0)) ms (left $((left_early / 1048576)) MiB), cleaner done $((t2 - t0)) ms (left $((left / 1048576)) MiB)"
  done
done
echo "end=$(date -u +%FT%TZ)" >> "$OUT/meta.txt"
