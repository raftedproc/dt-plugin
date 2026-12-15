#!/usr/bin/env bash
# usage: collect_node.sh start|stop OUT SECS ROLE INTERVAL
#        collect_node.sh start /srv/cdc-bench/collect/run1 300 replica 1
set -u
MODE=${1:?mode}
OUT=${2:?output directory}
SECS=${3:-300}
ROLE=${4:-client}
PIDFILE="$OUT/collect.pids"

is_running() {
  [ -f "$PIDFILE" ] || return 1
  local pid
  while read -r pid; do
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && return 0
  done < "$PIDFILE"
  return 1
}

start_bg() {
  nohup "$@" >>"$OUT/collect.out" 2>&1 &
  echo $! >> "$PIDFILE"
}

case "$MODE" in
  start)
    if is_running; then
      echo "already running"
      exit 0
    fi
    mkdir -p "$OUT"
    : > "$OUT/collect.out"
    : > "$PIDFILE"
    command -v mpstat >/dev/null && start_bg mpstat 1 "$SECS"
    command -v iostat >/dev/null && start_bg iostat -x -d -t 1 "$SECS"
    command -v vmstat >/dev/null && start_bg vmstat -t "$SECS"
    command -v sar >/dev/null && start_bg sar -n DEV 1 "$SECS"
    PXPID=$(pgrep -x proxysql | head -1)
    if [ -n "$PXPID" ]; then
      start_bg pidstat -t -p "$PXPID" 2 "$((SECS / 2))"
    fi
    if [ "$ROLE" != "client" ]; then
      PID=$(pgrep -x mariadbd | head -1)
      if [ -n "$PID" ]; then
        start_bg pidstat -t -p "$PID" 2 "$((SECS / 2))"
        (
          end=$(( $(date +%s) + SECS ))
          while [ "$(date +%s)" -lt "$end" ]; do
            echo "T $(date +%s)"
            mariadb -N -B -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" 2>&1
            echo "RSS $(awk '/VmRSS/{print $2}' /proc/$PID/status 2>/dev/null)"
            echo "WAL $(stat -c %s /var/lib/mysql/__duckdb.db.wal 2>/dev/null || echo 0) DB $(stat -c %s /var/lib/mysql/__duckdb.db 2>/dev/null || echo 0)"
            sleep 1
          done
        ) >> "$OUT/cdc_status.txt" 2>&1 &
        echo $! >> "$PIDFILE"
      fi
    fi
    echo "started"
    ;;
  stop)
    if [ ! -f "$PIDFILE" ]; then
      echo "not running"
      exit 0
    fi
    while read -r pid; do
      [ -n "$pid" ] && kill "$pid" 2>/dev/null
    done < "$PIDFILE"
    rm -f "$PIDFILE"
    echo "stopped"
    ;;
  *)
    echo "usage: $0 start|stop OUT SECS ROLE" >&2
    exit 2
    ;;
esac
