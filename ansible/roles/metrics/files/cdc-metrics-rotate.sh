#!/usr/bin/env bash
set -eu
mode=${1:?mode}
dir=${2:?directory}
export TZ=UTC
while :; do
  day=$(date +%Y%m%d)
  left=$((86400 - $(date +%s) % 86400))
  case "$mode" in
    sar)
      /usr/lib/sysstat/sadc -S XDISK 1 "$left" "$dir/sa$day"
      ;;
    pidstat)
      S_TIME_FORMAT=ISO pidstat -h -u -r -C "${PROCESS_REGEX:?}" 1 "$left" >> "$dir/pidstat$day.txt"
      ;;
    *)
      echo "unknown mode $mode" >&2
      exit 2
      ;;
  esac
done
