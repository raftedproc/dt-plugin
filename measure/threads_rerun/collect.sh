#!/bin/bash
# collect.sh DIR SECS  (runs on each machine; epoch-stamped mpstat/iostat/pidstat/rss, 1 s, pidstat 2 s)
D=$1; S=$2; mkdir -p $D; cd $D
stamp() { while IFS= read -r l; do echo "$(date +%s) $l"; done; }
LC_ALL=C timeout $S stdbuf -oL mpstat 1 2>&1 | stamp > mpstat.txt &
LC_ALL=C timeout $S stdbuf -oL iostat -x 1 2>&1 | stamp > iostat.txt &
LC_ALL=C timeout $S stdbuf -oL vmstat -w 1 2>&1 | stamp > vmstat.txt &
LC_ALL=C timeout $S stdbuf -oL sar -n DEV 1 2>&1 | stamp > sar_net.txt &
P=$(pgrep -x mariadbd | head -1)
[ -n "$P" ] && { LC_ALL=C timeout $S stdbuf -oL pidstat -t -p $P 2 2>&1 | stamp > pidstat.txt & }
( end=$(( $(date +%s) + S )); while [ $(date +%s) -lt $end ]; do P=$(pgrep -x mariadbd|head -1); [ -n "$P" ] && echo "$(date +%s) $(awk '/VmRSS/{print $2}' /proc/$P/status 2>/dev/null)" >> rss.txt; sleep 5; done ) &
wait
