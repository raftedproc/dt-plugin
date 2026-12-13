#!/usr/bin/env bash
# Load the source fixture into the replica DuckDB tables.
# usage: snapshot_load.sh SRC_CNF REP_CNF DB PARALLEL TABLE [TABLE ...]
set -euo pipefail
SRC_CNF=$1; REP_CNF=$2; DB=$3; PAR=$4; shift 4
mkdir -p "$(dirname "$SRC_CNF")/logs"
status=0
for t in "$@"; do
  (
    mariadb-dump --defaults-extra-file="$SRC_CNF" \
      --single-transaction --quick --no-create-info --skip-add-locks \
      --skip-disable-keys --skip-triggers "$DB" "$t" \
      | mariadb --defaults-extra-file="$REP_CNF" "$DB"
  ) >"$(dirname "$SRC_CNF")/logs/$t.log" 2>&1 &
  while [ "$(jobs -rp | wc -l)" -ge "$PAR" ]; do wait -n || status=1; done
done
while [ "$(jobs -rp | wc -l)" -gt 0 ]; do wait -n || status=1; done
exit "$status"
