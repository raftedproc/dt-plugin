#!/usr/bin/env bash
set -u
report_cnf=$1
app_cnf=$2
dir=$3
streams=$4
pause_ms=$5
entries=()
for file in "$dir"/report/*.sql; do
  [ -e "$file" ] && entries+=("$report_cnf|$file")
done
for file in "$dir"/app/*.sql; do
  [ -e "$file" ] && entries+=("$app_cnf|$file")
done
if [ "${#entries[@]}" -eq 0 ]; then
  echo "no query files under $dir/report or $dir/app" >&2
  exit 1
fi
run_stream() {
  local id=$1 n=$1 entry cnf file start status pause
  while :; do
    entry=${entries[$(( n % ${#entries[@]} ))]}
    cnf=${entry%%|*}
    file=${entry#*|}
    start=$(date +%s%N)
    if mariadb --defaults-extra-file="$cnf" -N -B < "$file" > /dev/null; then status=ok; else status=error; fi
    echo "stream=$id query=${file##*/} login=${cnf##*/} status=$status client_ms=$(( ($(date +%s%N) - start) / 1000000 ))"
    n=$(( n + 1 ))
    pause=$(( RANDOM % (pause_ms + 1) ))
    sleep "$(( pause / 1000 )).$(printf '%03d' $(( pause % 1000 )))"
  done
}
for (( i = 0; i < streams; i++ )); do
  run_stream "$i" &
done
wait -n
exit 1
