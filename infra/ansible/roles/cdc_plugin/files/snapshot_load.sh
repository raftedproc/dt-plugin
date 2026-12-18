#!/usr/bin/env bash
# Load the source fixture into the replica DuckDB tables.
# usage: snapshot_load.sh SRC_CNF REP_CNF DB PARALLEL TABLE [TABLE ...]
set -euo pipefail
SRC_CNF=$1; REP_CNF=$2; DB=$3; PAR=$4; shift 4
case $PAR in '' | *[!0-9]* | 0) echo "PARALLEL must be a positive number, got '$PAR'" >&2; exit 2 ;; esac
LOG_DIR=$(dirname "$SRC_CNF")/logs
mkdir -p "$LOG_DIR"
status=0
pids=()
tables=()
reap_oldest() {
  if ! wait "${pids[0]}"; then
    echo "load of ${tables[0]} failed, see $LOG_DIR/${tables[0]}.log" >&2
    status=1
  fi
  pids=("${pids[@]:1}")
  tables=("${tables[@]:1}")
}
for t in "$@"; do
  if [ "${#pids[@]}" -ge "$PAR" ]; then reap_oldest; fi
  (
    mariadb-dump --defaults-extra-file="$SRC_CNF" \
      --single-transaction --quick --no-create-info --skip-add-locks \
      --skip-disable-keys --skip-triggers "$DB" "$t" \
      | mariadb --defaults-extra-file="$REP_CNF" "$DB"
  ) >"$LOG_DIR/$t.log" 2>&1 &
  pids+=("$!")
  tables+=("$t")
done
while [ "${#pids[@]}" -gt 0 ]; do reap_oldest; done
exit "$status"
