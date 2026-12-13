#!/bin/bash
# on replica: recycle CDC (OFF/ON) when mariadbd RSS passes LIMIT_KB. log to /home/ubuntu/bench/recycle.log
LIMIT_KB=${1:-20000000}
while true; do
  P=$(pgrep -x mariadbd | head -1)
  if [ -n "$P" ]; then
    R=$(awk '/VmRSS/{print $2}' /proc/$P/status)
    if [ "${R:-0}" -gt "$LIMIT_KB" ] && [ "$(sudo mariadb -N -e "select @@duckdb_cdc_enabled")" = 1 ]; then
      echo "$(date +%s) recycle rss_kb=$R" >> /home/ubuntu/bench/recycle.log
      sudo mariadb -e "SET GLOBAL duckdb_cdc_enabled=OFF"
      for i in $(seq 1 60); do s=$(sudo mariadb -N -e "show global status like 'Duckdb_cdc_state'" | cut -f2); [ "$s" = STOPPED ] && break; sleep 1; done
      sudo mariadb -e "SET GLOBAL duckdb_cdc_enabled=ON"
      echo "$(date +%s) recycled state_was=$s" >> /home/ubuntu/bench/recycle.log
      sleep 20
    fi
  fi
  sleep 2
done
