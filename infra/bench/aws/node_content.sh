#!/usr/bin/env bash
set -euo pipefail
db=${BENCH_DATABASE:-cdc_bench}
jobs=${CONTENT_JOBS:-2}
tables=$(sudo -n mariadb -NBe "select table_name from information_schema.tables where table_schema='$db' and table_name like 'sbtest%' order by table_name")
[ -n "$tables" ] || { echo "no sbtest tables in $db" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
one() {
  local t=$1
  sudo -n mariadb --quick -NB -e "select * from \`$db\`.\`$t\` order by id" | sha256sum | cut -d' ' -f1 > "$work/$t"
}
pids=()
names=()
failed=0
reap() {
  local i
  for i in "${!pids[@]}"; do
    wait "${pids[$i]}" || { echo "hashing ${names[$i]} failed" >&2; failed=1; }
  done
  pids=()
  names=()
}
for t in $tables; do
  one "$t" &
  pids+=("$!")
  names+=("$t")
  if [ "${#pids[@]}" -ge "$jobs" ]; then reap; fi
done
reap
[ "$failed" -eq 0 ] || exit 1
for t in $tables; do
  echo "sha_$t=$(cat "$work/$t")"
done
