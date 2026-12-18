# shellcheck shell=bash

E4_ROOT=${E4_ROOT:-/mnt/branch-ssd/e4}
E4_CLIENT=${E4_CLIENT:-/usr/bin/mariadb}
E4_SERVER=${E4_SERVER:-/usr/sbin/mariadbd}
E4_USER=${E4_USER:-mysql}

e4_now_ms() {
  local t=$EPOCHREALTIME
  echo $(( 10#${t/./} / 1000 ))
}

e4_log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

e4_free_bytes() { stat -f -c '%a %S' "$1" | awk '{printf "%d\n", $1*$2}'; }

e4_used_bytes() { df -B1 --output=used "$1" | tail -1 | tr -d ' '; }

e4_cold() {
  python3 -I - "$@" <<'PY'
import os, sys
for root in sys.argv[1:]:
    for d, _, files in os.walk(root):
        for f in files:
            p = os.path.join(d, f)
            try:
                fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW)
            except OSError:
                continue
            try:
                os.fdatasync(fd)
                os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
            finally:
                os.close(fd)
PY
}

e4_img_up() {
  local name=$1 gib=$2 fs=$3 img mnt loop
  img=$E4_ROOT/$name.img
  mnt=$E4_ROOT/$name.mnt
  mkdir -p "$E4_ROOT" "$mnt"
  [ ! -e "$img" ] || { e4_log "image $img exists"; return 1; }
  fallocate -l "${gib}G" "$img"
  loop=$(losetup --find --show "$img")
  case $fs in
    btrfs) mkfs.btrfs -q -f "$loop" >/dev/null ;;
    xfs) mkfs.xfs -q -f "$loop" >/dev/null ;;
    ext4) mkfs.ext4 -q -F "$loop" >/dev/null ;;
    *) e4_log "unknown fs $fs"; return 1 ;;
  esac
  mount -o noatime "$loop" "$mnt"
  echo "$mnt"
}

e4_img_down() {
  local name=$1 img mnt loop
  img=$E4_ROOT/$name.img
  mnt=$E4_ROOT/$name.mnt
  if mountpoint -q "$mnt"; then
    for p in $(fuser -m "$mnt" 2>/dev/null); do timeout 120 tail --pid="$p" -f /dev/null; done
    umount "$mnt"
  fi
  for loop in $(losetup -j "$img" -O NAME -n 2>/dev/null); do losetup -d "$loop"; done
  rm -f "$img"
  rmdir "$mnt" 2>/dev/null || true
}

e4_cnf() {
  local datadir=$1 run=$2 pool=${3:-64M}
  mkdir -p "$run"
  chown "$E4_USER:$E4_USER" "$run"
  cat > "$run/server.cnf" <<EOF
[mariadbd]
datadir=$datadir
socket=$run/server.sock
pid-file=$run/server.pid
log-error=$run/server.err
skip-networking
skip-log-bin
skip-name-resolve
innodb-buffer-pool-size=$pool
innodb-log-file-size=96M
innodb-flush-log-at-trx-commit=1
EOF
  if [ -n "${E4_BASEDIR:-}" ]; then
    printf 'basedir=%s\nlc-messages-dir=%s/share\n' "$E4_BASEDIR" "$E4_BASEDIR" >> "$run/server.cnf"
  fi
  chmod 0644 "$run/server.cnf"
}

e4_start() {
  local run=$1
  "$E4_SERVER" --defaults-file="$run/server.cnf" --user="$E4_USER" >>"$run/console.log" 2>&1 &
  echo $! > "$run/launcher.pid"
}

e4_sql() {
  local run=$1
  shift
  "$E4_CLIENT" --no-defaults --protocol=SOCKET --socket="$run/server.sock" --user=root -N -B "$@"
}

e4_wait_ready() {
  local run=$1 limit=${2:-120} t0
  t0=$(e4_now_ms)
  while ! e4_sql "$run" -e 'SELECT 1' >/dev/null 2>&1; do
    if [ $(( $(e4_now_ms) - t0 )) -gt $(( limit * 1000 )) ]; then
      e4_log "not ready after ${limit}s: $run"
      return 1
    fi
    sleep 0.02
  done
}

e4_stop() {
  local run=$1 pid
  pid=$(cat "$run/server.pid" 2>/dev/null || true)
  e4_sql "$run" -e 'SHUTDOWN' >/dev/null 2>&1 || true
  if [ -n "$pid" ]; then
    timeout 120 tail --pid="$pid" -f /dev/null || true
  fi
}

e4_rss_kib() { awk '/^VmRSS/ {print $2}' "/proc/$1/status" 2>/dev/null || echo 0; }
