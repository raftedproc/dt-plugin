#!/usr/bin/env bash
# Load the source fixture into the replica DuckDB tables.
# usage: snapshot_load.sh SRC_CNF REP_CNF DB PARALLEL TABLE [TABLE ...]
# SNAPSHOT_METHOD=dump (default) streams mariadb-dump INSERT statements;
# SNAPSHOT_METHOD=load_data streams the rows as tab-separated text into
# LOAD DATA LOCAL INFILE, which needs NOT NULL columns on the source.
set -euo pipefail
SRC_CNF=$1; REP_CNF=$2; DB=$3; PAR=$4; shift 4
case $PAR in '' | *[!0-9]* | 0) echo "PARALLEL must be a positive number, got '$PAR'" >&2; exit 2 ;; esac
METHOD=${SNAPSHOT_METHOD:-dump}
case $METHOD in dump | load_data) ;; *) echo "SNAPSHOT_METHOD must be dump or load_data, got '$METHOD'" >&2; exit 2 ;; esac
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
    if [ "$METHOD" = load_data ]; then
      out=$(mariadb --defaults-extra-file="$SRC_CNF" --default-character-set=utf8mb4 -N -B --quick \
        -e "START TRANSACTION WITH CONSISTENT SNAPSHOT; SELECT * FROM \`$DB\`.\`$t\`" \
        | mariadb --defaults-extra-file="$REP_CNF" --default-character-set=utf8mb4 --local-infile=1 -N -B \
          -e "LOAD DATA LOCAL INFILE '/dev/stdin' INTO TABLE \`$DB\`.\`$t\`; SHOW WARNINGS LIMIT 5; SELECT @@warning_count")
      warnings=$(printf '%s\n' "$out" | tail -n 1)
      case $warnings in '' | *[!0-9]*) echo "$t: no warning count after LOAD DATA: $out" >&2; exit 1 ;; esac
      if [ "$warnings" -gt 0 ]; then
        echo "$t: LOAD DATA reported $warnings warnings, the rows are not what the source holds:" >&2
        printf '%s\n' "$out" >&2
        exit 1
      fi
    else
      mariadb-dump --defaults-extra-file="$SRC_CNF" \
        --single-transaction --quick --no-create-info --skip-add-locks \
        --skip-disable-keys --skip-triggers "$DB" "$t" \
        | mariadb --defaults-extra-file="$REP_CNF" "$DB"
    fi
  ) >"$LOG_DIR/$t.log" 2>&1 &
  pids+=("$!")
  tables+=("$t")
done
while [ "${#pids[@]}" -gt 0 ]; do reap_oldest; done
exit "$status"
