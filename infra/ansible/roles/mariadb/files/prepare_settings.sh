#!/usr/bin/env bash
set -u

MARIADB_BIN=${MARIADB_BIN:-mariadb}
SOCKET=${SOCKET:-/run/mysqld/mysqld.sock}
STATE_FILE=${STATE_FILE:-/run/cdc-prepare-saved.env}
DATADIR=${DATADIR:-/var/lib/mysql}
POLL_SECONDS=${POLL_SECONDS:-5}
VARS="innodb_doublewrite innodb_log_file_size innodb_io_capacity innodb_max_dirty_pages_pct innodb_max_dirty_pages_pct_lwm"

sql() {
  "$MARIADB_BIN" --user=root --socket="$SOCKET" -N -B -e "$1"
}

read_live() {
  local sel="" v
  for v in $VARS; do sel="$sel${sel:+, }@@$v"; done
  sql "SELECT $sel"
}

saved() {
  sed -n "s/^$1=//p" "$STATE_FILE"
}

need_state() {
  [ -f "$STATE_FILE" ] || { echo "no saved settings in $STATE_FILE: nothing was lowered" >&2; exit 2; }
}

prepare_running() {
  local n
  n=$(sql "SELECT COUNT(*) FROM information_schema.processlist WHERE user <> 'root' AND command = 'Query' AND info REGEXP '^(insert into|create index|alter table) +[^ ]*sbtest'") || return 1
  [ "${n:-0}" -gt 0 ]
}

save_live() {
  local row v i=1 tmp
  row=$(read_live) || { echo "cannot read the live settings" >&2; exit 1; }
  tmp="$STATE_FILE.new"
  : > "$tmp"
  for v in $VARS; do
    printf '%s=%s\n' "$v" "$(printf '%s' "$row" | cut -f"$i")" >> "$tmp"
    i=$((i + 1))
  done
  mv "$tmp" "$STATE_FILE"
}

cmd_lower() {
  local want=${1:?lower needs the wanted redo size in bytes} avail third target live
  [ -f "$STATE_FILE" ] || save_live
  avail=$(df --output=avail -B1 "$DATADIR" | tail -n 1 | tr -d ' ')
  third=$((avail / 3))
  target=$want
  [ "$third" -lt "$target" ] && target=$third
  live=$(sql "SELECT @@innodb_log_file_size")
  sql "SET GLOBAL innodb_doublewrite = OFF" || exit 1
  if [ "$target" -gt "$live" ]; then
    sql "SET GLOBAL innodb_log_file_size = $target" || exit 1
  fi
  echo "lowered: doublewrite OFF, redo $(sql 'SELECT @@innodb_log_file_size') bytes"
}

cmd_durable() {
  need_state
  sql "SET GLOBAL innodb_doublewrite = $(saved innodb_doublewrite)" || exit 1
  echo "doublewrite is $(sql 'SELECT @@innodb_doublewrite') again"
}

cmd_flush() {
  need_state
  sql "SET GLOBAL innodb_io_capacity = @@innodb_io_capacity_max; SET GLOBAL innodb_max_dirty_pages_pct_lwm = 0.001; SET GLOBAL innodb_max_dirty_pages_pct = 0.001" || exit 1
  echo "flushing: $(sql "SHOW GLOBAL STATUS LIKE 'Innodb_buffer_pool_pages_dirty'" | cut -f2) dirty pages"
}

cmd_wait_dirty() {
  local max=${1:?wait-dirty needs the page limit} timeout=${2:?wait-dirty needs the timeout in seconds} waited=0 dirty
  [ -f "$STATE_FILE" ] || { echo "nothing was lowered, no flush to wait for"; return 0; }
  while :; do
    dirty=$(sql "SHOW GLOBAL STATUS LIKE 'Innodb_buffer_pool_pages_dirty'" | cut -f2)
    [ "${dirty:-0}" -le "$max" ] && { echo "dirty pages: $dirty"; return 0; }
    [ "$waited" -ge "$timeout" ] && { echo "still $dirty dirty pages after ${timeout}s, wanted at most $max" >&2; exit 1; }
    sleep "$POLL_SECONDS"
    waited=$((waited + POLL_SECONDS))
  done
}

same_number() {
  awk -v a="$1" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d < 0.0000005) }'
}

cmd_restore() {
  local force=0 v want got bad=""
  [ "${1:-}" = "--force" ] && force=1
  [ -f "$STATE_FILE" ] || { echo "no saved settings: the source has its configured values"; return 0; }
  if [ "$force" -eq 0 ] && prepare_running; then
    echo "a sysbench prepare is still writing on the source; its settings stay lowered until it ends" >&2
    exit 3
  fi
  for v in $VARS; do
    sql "SET GLOBAL $v = $(saved $v)" || bad="$bad $v(set failed)"
  done
  for v in $VARS; do
    want=$(saved $v)
    got=$(sql "SELECT @@$v")
    case $v in
      innodb_doublewrite) [ "$got" = "$want" ] || bad="$bad $v(is $got, want $want)" ;;
      *) same_number "$got" "$want" || bad="$bad $v(is $got, want $want)" ;;
    esac
  done
  if [ -n "$bad" ]; then
    echo "the source still differs from its saved settings:$bad" >&2
    exit 1
  fi
  rm -f "$STATE_FILE"
  echo "restored: $VARS"
}

case ${1:-} in
  lower) shift; cmd_lower "$@" ;;
  durable) cmd_durable ;;
  flush) cmd_flush ;;
  wait-dirty) shift; cmd_wait_dirty "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  *) echo "usage: $0 lower BYTES | durable | flush | wait-dirty PAGES SECONDS | restore [--force]" >&2; exit 64 ;;
esac
