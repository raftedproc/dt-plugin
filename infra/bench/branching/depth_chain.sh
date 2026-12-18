#!/usr/bin/env bash
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/lib/e4.sh"

FS=
SRC=
IMG_GIB=
DEPTH=32
CHECKS="1 2 8 32"
OUT=
TAG=1
VG=vgdc

while [ $# -gt 0 ]; do
  case $1 in
    --fs) FS=$2; shift ;;
    --src) SRC=$2; shift ;;
    --img-gib) IMG_GIB=$2; shift ;;
    --depth) DEPTH=$2; shift ;;
    --checks) CHECKS=$2; shift ;;
    --tag) TAG=$2; shift ;;
    --out) OUT=$2; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$FS" ] && [ -n "$SRC" ] && [ -n "$IMG_GIB" ] && [ -n "$OUT" ] || { echo "need --fs --src --img-gib --out" >&2; exit 2; }

NAME=dc-$FS
RUN=$E4_ROOT/$NAME.run
mkdir -p "$OUT"
CSV=$OUT/chain-$TAG.csv
echo "fs,tag,depth,snap_ms,ready_ms,write_ms,scan_ms,point_avg_ms,point_p95_ms,used_bytes,rss_kib,markers_ok,sums_ok,check_ok" > "$CSV"
{
  echo "fs=$FS"; echo "src=$SRC"; echo "bytes=$(du -sb "$SRC" | cut -f1)"; echo "img_gib=$IMG_GIB"
  echo "kernel=$(uname -r)"; echo "load=$(cut -d' ' -f1-3 /proc/loadavg)"; echo "start=$(date -u +%FT%TZ)"
} > "$OUT/meta-$TAG.txt"

THIN_LOOP=
cleanup() {
  set +e
  [ -S "$RUN/server.sock" ] && e4_stop "$RUN"
  if [ "$FS" = thin ]; then
    for m in "$E4_ROOT/$NAME".m*; do mountpoint -q "$m" && umount "$m"; rmdir "$m" 2>/dev/null; done
    [ -n "$THIN_LOOP" ] && vgremove -q -f "$VG" >/dev/null 2>&1
    [ -n "$THIN_LOOP" ] && losetup -d "$THIN_LOOP"
    rm -f "$E4_ROOT/$NAME.img"
  else
    e4_img_down "$NAME"
  fi
  rm -rf "$RUN"
}
trap cleanup EXIT

mkdir -p "$E4_ROOT"
if [ "$FS" = thin ]; then
  fallocate -l "${IMG_GIB}G" "$E4_ROOT/$NAME.img"
  THIN_LOOP=$(losetup --find --show "$E4_ROOT/$NAME.img")
  pvcreate -q "$THIN_LOOP" >/dev/null
  vgcreate -q "$VG" "$THIN_LOOP" >/dev/null
  lvcreate -q -l 90%VG -T "$VG/pool" >/dev/null
  lvcreate -q -V "$(( IMG_GIB / 2 ))G" -T "$VG/pool" -n b0 >/dev/null
  mkfs.ext4 -q -F "/dev/$VG/b0" >/dev/null
  mkdir -p "$E4_ROOT/$NAME.m0"
  mount -o noatime "/dev/$VG/b0" "$E4_ROOT/$NAME.m0"
  dir_of() { echo "$E4_ROOT/$NAME.m$1/data"; }
  MNT=$E4_ROOT/$NAME.m0
else
  MNT=$(e4_img_up "$NAME" "$IMG_GIB" "$FS")
  dir_of() { echo "$MNT/b$1"; }
  [ "$FS" = btrfs ] && btrfs subvolume create "$(dir_of 0)" >/dev/null
fi
B0=$(dir_of 0)
mkdir -p "$B0"
cp -a --reflink=never "$SRC/." "$B0/"
chown -R "$E4_USER:$E4_USER" "$B0"

e4_cnf "$B0" "$RUN" 64M
e4_start "$RUN"
e4_wait_ready "$RUN" 300
e4_sql "$RUN" -e "CREATE DATABASE chain; CREATE TABLE chain.t (lvl INT PRIMARY KEY, at DATETIME(6)) ENGINE=InnoDB; INSERT INTO chain.t VALUES (0, NOW(6))"
declare -a BASE_SUM
for t in 1 2 3 4 5 6 7 8; do BASE_SUM[$t]=$(e4_sql "$RUN" -e "SELECT SUM(k) FROM branch_big.sbtest$t"); done
ROWS=$(e4_sql "$RUN" -e "SELECT COUNT(*) FROM branch_big.sbtest1")
e4_stop "$RUN"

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

make_child() {
  local d=$1 p=$(( $1 - 1 ))
  case $FS in
    btrfs) btrfs subvolume snapshot "$(dir_of "$p")" "$(dir_of "$d")" >/dev/null ;;
    xfs) cp -a --reflink=always "$(dir_of "$p")" "$(dir_of "$d")" ;;
    thin)
      lvcreate -q -s -n "b$d" "$VG/b$p" >/dev/null
      lvchange -kn "$VG/b$d" >/dev/null
      lvchange -ay "$VG/b$d" >/dev/null
      udevadm settle
      mkdir -p "$E4_ROOT/$NAME.m$d"
      mount -o noatime "/dev/$VG/b$d" "$E4_ROOT/$NAME.m$d" ;;
  esac
}

sync_parent() {
  local p=$1
  case $FS in
    btrfs) btrfs filesystem sync "$MNT" >/dev/null ;;
    xfs) sync -f "$MNT" ;;
    thin) sync -f "$E4_ROOT/$NAME.m$p"; umount "$E4_ROOT/$NAME.m$p" ;;
  esac
}

for d in $(seq 1 "$DEPTH"); do
  p=$((d - 1))
  sync_parent "$p"
  t0=$(e4_now_ms)
  make_child "$d"
  t1=$(e4_now_ms)
  snap_ms=$((t1 - t0))
  BD=$(dir_of "$d")
  e4_cnf "$BD" "$RUN" 64M
  t0=$(e4_now_ms)
  e4_start "$RUN"
  e4_wait_ready "$RUN" 300
  ready_ms=$(( $(e4_now_ms) - t0 ))
  tt=$(( (d - 1) % 8 + 1 ))
  t0=$(e4_now_ms)
  e4_sql "$RUN" -e "INSERT INTO chain.t VALUES ($d, NOW(6)); UPDATE branch_big.sbtest$tt SET k = k + 1 WHERE id <= 10000"
  write_ms=$(( $(e4_now_ms) - t0 ))
  t0=$(e4_now_ms)
  e4_sql "$RUN" -e "SELECT COUNT(*), SUM(LENGTH(c)) FROM branch_big.sbtest1" >/dev/null
  scan_ms=$(( $(e4_now_ms) - t0 ))
  pt=$(sysbench /usr/share/sysbench/oltp_point_select.lua --db-driver=mysql --mysql-socket="$RUN/server.sock" --mysql-user=root --mysql-db=branch_big --tables=8 --table-size="$ROWS" --threads=1 --time=3 --percentile=95 run 2>/dev/null)
  point_avg=$(awk '/avg:/ {print $2; exit}' <<< "$pt")
  point_p95=$(awk '/95th percentile:/ {print $3; exit}' <<< "$pt")
  markers=$(e4_sql "$RUN" -e "SELECT COUNT(*) = $((d + 1)) AND MIN(lvl) = 0 AND MAX(lvl) = $d FROM chain.t")
  sums_ok=
  check_ok=
  if [[ " $CHECKS " == *" $d "* ]]; then
    sums_ok=1
    for t in 1 2 3 4 5 6 7 8; do
      hits=$(( (d - t) >= 0 ? (d - t) / 8 + 1 : 0 ))
      want=$(( BASE_SUM[t] + hits * 10000 ))
      got=$(e4_sql "$RUN" -e "SELECT SUM(k) FROM branch_big.sbtest$t")
      [ "$got" = "$want" ] || { sums_ok=0; e4_log "depth $d sbtest$t sum $got want $want"; }
    done
    bad=$(e4_sql "$RUN" -e "CHECK TABLE chain.t, branch_big.sbtest1, branch_big.sbtest2, branch_big.sbtest3, branch_big.sbtest4, branch_big.sbtest5, branch_big.sbtest6, branch_big.sbtest7, branch_big.sbtest8" | awk -F'\t' '$3 == "status" && $4 != "OK"' | wc -l)
    check_ok=$([ "$bad" -eq 0 ] && echo 1 || echo 0)
  fi
  rss=$(e4_rss_kib "$(cat "$RUN/server.pid")")
  e4_stop "$RUN"
  echo "$FS,$TAG,$d,$snap_ms,$ready_ms,$write_ms,$scan_ms,$point_avg,$point_p95,$(used_now),$rss,$markers,$sums_ok,$check_ok" >> "$CSV"
  e4_log "$FS depth $d: snap $snap_ms ms, ready $ready_ms ms, scan $scan_ms ms, point $point_avg ms, markers $markers sums $sums_ok check $check_ok"
done

[ "$FS" = thin ] && { mountpoint -q "$E4_ROOT/$NAME.m0" || mount -o noatime "/dev/$VG/b0" "$E4_ROOT/$NAME.m0"; }
e4_cnf "$B0" "$RUN" 64M
e4_start "$RUN"
e4_wait_ready "$RUN" 300
iso=$(e4_sql "$RUN" -e "SELECT COUNT(*) FROM chain.t")
iso_sum=$(e4_sql "$RUN" -e "SELECT SUM(k) FROM branch_big.sbtest1")
e4_stop "$RUN"
echo "root_isolated=$([ "$iso" = 1 ] && [ "$iso_sum" = "${BASE_SUM[1]}" ] && echo 1 || echo 0)" >> "$OUT/meta-$TAG.txt"
echo "end=$(date -u +%FT%TZ)" >> "$OUT/meta-$TAG.txt"
