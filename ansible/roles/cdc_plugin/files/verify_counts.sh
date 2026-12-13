#!/usr/bin/env bash
# Compare source and replica row counts for the snapshot tables.
# usage: verify_counts.sh SRC_CNF REP_CNF DB TABLE [TABLE ...]
set -euo pipefail
SRC_CNF=$1; REP_CNF=$2; DB=$3; shift 3
failed=0
for t in "$@"; do
  src=$(mariadb --defaults-extra-file="$SRC_CNF" -N -B -e "SELECT COUNT(*) FROM \`$DB\`.\`$t\`")
  rep=$(mariadb --defaults-extra-file="$REP_CNF" -N -B -e "SELECT COUNT(*) FROM \`$DB\`.\`$t\`")
  if [ "$src" = "$rep" ]; then
    echo "$t rows=$src"
  else
    echo "$t MISMATCH src=$src rep=$rep" >&2
    failed=1
  fi
done
exit "$failed"
