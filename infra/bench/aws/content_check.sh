#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: content_check.sh SHAPE WORKSPACE

Compares the full contents of every sbtest table on the source and on the
replica: each node streams its rows ordered by id through sha256 and the two
digests of every table must be equal. Before hashing it waits until no
sysbench runs, the source binlog head stands still and the replica has
applied everything it received; the head is read again after hashing and a
moved head fails the check.

Environment:
  OUT          directory for content.source, content.replica and content.tsv
  TABLES       expected number of tables (default: 8)
  WAIT_S       longest wait for a quiet stand in seconds (default: 1800)
  POLL_S       seconds between checks of the stand (default: 10)
  QUIET_POLLS  consecutive quiet checks required (default: 3)
  CONTENT_JOBS tables hashed at once on each node (default: 2)
  STAND_CMD    stand.sh to use (default: the one next to this script)

  MISMATCH_FILE  file that gets one line per check that found a difference

Exit code: 0 equal, 1 the comparison ran and tables differ, 2 usage, 3 the
stand never got quiet or the source was written to during the check, 4 the
check itself failed and nothing was compared.
USAGE
}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STAND=${STAND_CMD:-$here/stand.sh}
[ $# -eq 2 ] || { usage >&2; exit 2; }
SHAPE=$1
WS=$2
OUT=${OUT:?OUT is required}
TABLES=${TABLES:-8}
WAIT_S=${WAIT_S:-1800}
POLL_S=${POLL_S:-10}
QUIET_POLLS=${QUIET_POLLS:-3}
CONTENT_JOBS=${CONTENT_JOBS:-2}
MISMATCH_FILE=${MISMATCH_FILE:-}
mkdir -p "$OUT"

compared=0
script=
finish() {
  local rc=$?
  [ -z "$script" ] || rm -f "${script:?}"
  if [ "$compared" -eq 0 ] && [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then rc=4; fi
  exit "$rc"
}
trap finish EXIT

stand() { "$STAND" "$SHAPE" "$WS" "$@"; }
value() { awk -F= -v k="$2" '$1 == k { print substr($0, length(k) + 2); exit }' "$1"; }
head_of_source() { stand ssh source "sudo -n mariadb -NBe 'show master status'" | awk -F'\t' 'NR == 1 { print $1 ":" $2 }'; }

quiet=0
began=$(date +%s)
last=
while :; do
  if ! { stand script client "$here/node_probe.sh" > "$OUT/probe.client" \
    && stand script source "$here/node_probe.sh" > "$OUT/probe.source" \
    && stand script replica "$here/node_probe.sh" > "$OUT/probe.replica" \
    && head=$(head_of_source) && [ -n "$head" ]; }; then
    quiet=0
    last=
    waited=$(( $(date +%s) - began ))
    [ "$waited" -lt "$WAIT_S" ] || { echo "the nodes could not be probed for $waited s" >&2; exit 4; }
    echo "a node did not answer the probe, asking again" >&2
    sleep "$POLL_S"
    continue
  fi
  state=$(value "$OUT/probe.replica" status_duckdb_cdc_state)
  case $state in
    RUNNING | CONNECTING | BACKPRESSURE | RECOVERING) ;;
    *) echo "CDC state on the replica is '$state'" >&2; exit 4 ;;
  esac
  received=$(value "$OUT/probe.replica" status_duckdb_cdc_received)
  applied=$(value "$OUT/probe.replica" status_duckdb_cdc_applied)
  backlog=$(value "$OUT/probe.replica" status_duckdb_cdc_backlog_records)
  buffered=$(value "$OUT/probe.replica" status_duckdb_cdc_buffered_records)
  connected=$(value "$OUT/probe.replica" status_duckdb_cdc_source_connected)
  client_load=$(value "$OUT/probe.client" sysbench)
  source_load=$(value "$OUT/probe.source" sysbench)
  case "$client_load$source_load" in
    '' | *[!0-9]*) echo "the probes did not report the sysbench count: client='$client_load' source='$source_load'" >&2; exit 4 ;;
  esac
  [ -n "$client_load" ] && [ -n "$source_load" ] || { echo "a probe did not report the sysbench count" >&2; exit 4; }
  load=$((client_load + source_load))
  now="$head $received $applied"
  if [ "$load" -eq 0 ] && [ "$state" = RUNNING ] && [ "$connected" = 1 ] && [ "$now" = "$last" ] && [ -n "$received" ] \
     && [ "$received" = "$applied" ] && [ "${backlog:-0}" = 0 ] && [ "${buffered:-0}" = 0 ]; then
    quiet=$((quiet + 1))
  else
    quiet=0
  fi
  last=$now
  [ "$quiet" -lt "$QUIET_POLLS" ] || break
  waited=$(( $(date +%s) - began ))
  [ "$waited" -lt "$WAIT_S" ] || { echo "the stand is not quiet after $waited s: state=$state sysbench=$load head=$head received=$received applied=$applied backlog=$backlog buffered=$buffered" >&2; exit 3; }
  sleep "$POLL_S"
done
echo "quiet at $head, received=$received applied=$applied"

script=$(mktemp)
{ echo "export CONTENT_JOBS=$CONTENT_JOBS"; cat "$here/node_content.sh"; } > "$script"
started=$(date +%s)
stand script source "$script" > "$OUT/content.source" &
source_pid=$!
stand script replica "$script" > "$OUT/content.replica" &
replica_pid=$!
rc=0
wait "$source_pid" || { echo "hashing on the source failed" >&2; rc=1; }
wait "$replica_pid" || { echo "hashing on the replica failed" >&2; rc=1; }
[ "$rc" -eq 0 ] || exit 4
after=$(head_of_source)
[ "$after" = "$head" ] || { echo "the source was written to during the check: $head -> $after" >&2; exit 3; }

count=$(grep -c '^sha_' "$OUT/content.source" || true)
[ "$count" -eq "$TABLES" ] || { echo "$count tables hashed on the source, expected $TABLES" >&2; exit 4; }
printf 'table\tsource_sha256\treplica_sha256\tequal\n' > "$OUT/content.tsv"
different=0
while IFS='=' read -r key sum; do
  other=$(value "$OUT/content.replica" "$key")
  if [ -n "$other" ] && [ "$sum" = "$other" ]; then same=yes; else same=no; different=$((different + 1)); fi
  printf '%s\t%s\t%s\t%s\n' "${key#sha_}" "$sum" "${other:-missing}" "$same" >> "$OUT/content.tsv"
done < "$OUT/content.source"
extra=$(grep -c '^sha_' "$OUT/content.replica" || true)
[ "$extra" -eq "$count" ] || { echo "$extra tables hashed on the replica, $count on the source" >&2; different=$((different + 1)); }
echo "content check: $count tables, $different different, $(( $(date +%s) - started )) s, binlog head $head"
cat "$OUT/content.tsv"
compared=1
[ "$different" -eq 0 ] && exit 0
echo "CONTENT MISMATCH: $different of $count tables differ between the source and the replica" >&2
[ -z "$MISMATCH_FILE" ] || echo "$(basename "$OUT") $different of $count tables differ" >> "$MISMATCH_FILE"
exit 1
