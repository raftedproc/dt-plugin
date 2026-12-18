#!/usr/bin/env bash
# Repeat one analytical query and record each latency.
# usage: query_stream.sh OUT SECS CNF SQL ID
set -u
OUT=$1; SECS=$2; CNF=$3; SQL=$4; ID=$5
mkdir -p "$OUT"
: > "$OUT/q.$ID"
: > "$OUT/qerr.$ID"
end=$(( $(date +%s) + SECS ))
while [ "$(date +%s)" -lt "$end" ]; do
  t0=$(date +%s%N)
  if mariadb --defaults-extra-file="$CNF" -N -B -e "$SQL" >/dev/null 2>>"$OUT/qerr.$ID"; then
    status=ok
  else
    status=error
  fi
  t1=$(date +%s%N)
  echo "Q $status $(( (t1 - t0) / 1000000 )) $(date +%s)" >> "$OUT/q.$ID"
done
