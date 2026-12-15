set -eu
R=/mnt/branch-ssd/exp; mkdir -p $R/mnt
truncate -s 12G $R/e.img; mkfs.btrfs -q -f $R/e.img
L=$(losetup -f --show $R/e.img); mount -o noatime $L $R/mnt
btrfs subvolume create $R/mnt/main >/dev/null
now() { echo ${EPOCHREALTIME/./}; }
for mode in nosync sync nosync sync nosync sync; do
  rm -rf $R/mnt/main/d; cp -a /mnt/branch-ssd/fix/datadir $R/mnt/main/d
  [ $mode = sync ] && btrfs filesystem sync $R/mnt >/dev/null
  dirty=$(awk '/^Dirty:/{print $2}' /proc/meminfo)
  t0=$(now); btrfs subvolume snapshot $R/mnt/main $R/mnt/s-$RANDOM >/dev/null; t1=$(now)
  echo "$mode dirty_kb_before=$dirty snapshot_ms=$(( (t1-t0)/1000 ))"
  btrfs filesystem sync $R/mnt >/dev/null
done
for s in $R/mnt/s-*; do btrfs subvolume delete $s >/dev/null; done
btrfs subvolume delete $R/mnt/main >/dev/null
umount $R/mnt; losetup -d $L; rm -rf $R
