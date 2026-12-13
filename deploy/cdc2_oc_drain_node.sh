#!/bin/bash
set -uo pipefail
NAME=$1
SO=$2
TARGET=$3
TIMEOUT=${4:-2400}
FLAGS=${5:-}
PRESQL_B64=${6:-}
OUT=/srv/cdc/drain_out/$NAME
SNAP=/srv/cdc/drain_snap
sudo rm -rf "$OUT"; mkdir -p "$OUT"
q() { sudo mariadb -N -e "$1" 2>>"$OUT/sql.err"; }
val() { q "SHOW GLOBAL STATUS LIKE '$1'" | awk '{print $2}'; }
sudo systemctl stop mariadb
sudo umount /var/lib/mysql/duckdb_cdc 2>/dev/null
sudo rm -rf /var/lib/mysql
sudo cp -a "$SNAP/mysql" /var/lib/mysql
if [[ "$FLAGS" == *tmpfs* ]]; then
  sudo mv /var/lib/mysql/duckdb_cdc /var/lib/mysql/duckdb_cdc.disk
  sudo mkdir /var/lib/mysql/duckdb_cdc
  sudo mount -t tmpfs -o size=24g,mode=0700 tmpfs /var/lib/mysql/duckdb_cdc
  sudo cp -a /var/lib/mysql/duckdb_cdc.disk/. /var/lib/mysql/duckdb_cdc/
  sudo chown mysql:mysql /var/lib/mysql/duckdb_cdc; sudo chmod 0700 /var/lib/mysql/duckdb_cdc
  sudo rm -rf /var/lib/mysql/duckdb_cdc.disk
  df -h /var/lib/mysql/duckdb_cdc | tail -1 > "$OUT/tmpfs.txt"
fi
sync
echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
sudo sh -c 'cat /var/lib/mysql/__duckdb.db /var/lib/mysql/__duckdb.db.wal /var/lib/mysql/duckdb_cdc/* > /dev/null 2>&1'
sudo install -m 0644 "$SO" /usr/lib/mysql/plugin/ha_duckdb.so
if [[ "$FLAGS" == *pair* ]]; then
  sudo install -m 0644 /srv/cdc/drain_run_cdc.so /usr/lib/mysql/plugin/duckdb_cdc.so
  sudo sed -i 's/^plugin-load-add=DUCKDB_CDC=.*/plugin-load-add=DUCKDB_CDC=duckdb_cdc.so/' /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf
else
  sudo rm -f /usr/lib/mysql/plugin/duckdb_cdc.so
  sudo sed -i 's/^plugin-load-add=DUCKDB_CDC=.*/plugin-load-add=DUCKDB_CDC=ha_duckdb.so/' /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf
fi
sha256sum /usr/lib/mysql/plugin/ha_duckdb.so /usr/lib/mysql/plugin/duckdb_cdc.so 2>/dev/null | cut -c1-16 > "$OUT/so_sha.txt"
sudo grep -h '^plugin-load-add=DUCKDB_CDC' /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf >> "$OUT/so_sha.txt"
sudo sh -c 'grep -h -v -i password /etc/mysql/mariadb.conf.d/9*.cnf /etc/mysql/mariadb.conf.d/z*.cnf' > "$OUT/cnf.txt" 2>&1
sudo systemctl show mariadb -p Environment > "$OUT/unit_env.txt" 2>&1
sudo systemctl start mariadb || { echo "start failed" > "$OUT/FAILED"; exit 1; }
for i in $(seq 1 120); do q "SELECT 1" >/dev/null && break; sleep 1; done
MPID=$(pgrep -x mariadbd | head -1)
(
while :; do
    echo "T=$(date +%s.%N)"
    sudo mariadb -N -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" 2>/dev/null
    echo "rss_kb	$(ps -o rss= -p "$MPID" | tr -d ' ')"
    echo "db_bytes	$(stat -c %s /var/lib/mysql/__duckdb.db 2>/dev/null)"
    sleep 0.5
done
) > "$OUT/status.txt" 2>&1 &
SP=$!
pidstat -t -u -p "$MPID" 5 > "$OUT/pidstat.txt" 2>&1 &
PP=$!
iostat -x -d -t 5 > "$OUT/iostat.txt" 2>&1 &
IP=$!
mpstat 5 > "$OUT/mpstat.txt" 2>&1 &
MP=$!
if [ -n "$PRESQL_B64" ]; then
  echo "$PRESQL_B64" | base64 -d > "$OUT/presql.sql"
  sudo mariadb -N < "$OUT/presql.sql" > "$OUT/presql.out" 2>&1
fi
if [[ "$FLAGS" == *konline@* ]]; then
  PF=$(echo "$FLAGS" | sed -n 's/.*konline@\([^,]*\).*/\1/p')
  sudo mkdir -p "$(dirname "$PF")"; sudo chmod 777 "$(dirname "$PF")"; sudo rm -f "$PF" "$PF.reached"; sudo touch "$PF"; sudo chmod 666 "$PF"
fi
date +%s.%N > "$OUT/t_enable.txt"
q "SET GLOBAL duckdb_cdc_enabled=ON"
if [[ "$FLAGS" == *perf* ]]; then
  (
    sleep 15
    sudo top -H -b -n1 -p "$MPID" | sed -n '8,20p' > "$OUT/prof_threads.txt"
    TID=$(awk 'NR==1{print $1}' "$OUT/prof_threads.txt")
    echo "$TID" > "$OUT/prof_tid.txt"
    sudo timeout 6 strace -c -f -p "$TID" -o "$OUT/strace_main.txt" >/dev/null 2>&1
    sudo perf record -F 999 -g -t "$TID" -o /srv/cdc/drain_perf_main.data -- sleep 8 > /dev/null 2>&1
    sudo perf report -i /srv/cdc/drain_perf_main.data --no-children --sort dso,symbol --stdio 2>/dev/null | grep -v '^$' | head -120 > "$OUT/perf_main_self.txt"
    sudo perf report -i /srv/cdc/drain_perf_main.data --children --sort symbol --stdio -g none 2>/dev/null | grep -v '^$' | head -120 > "$OUT/perf_main_children.txt"
    sudo perf record -F 499 -p "$MPID" -o /srv/cdc/drain_perf_all.data -- sleep 8 > /dev/null 2>&1
    sudo perf report -i /srv/cdc/drain_perf_all.data --no-children --sort comm,tid --stdio 2>/dev/null | grep -v '^$' | head -40 > "$OUT/perf_all_threads.txt"
    sudo perf report -i /srv/cdc/drain_perf_all.data --no-children --sort dso,symbol --stdio 2>/dev/null | grep -v '^$' | head -100 > "$OUT/perf_all_self.txt"
    sudo chown -R ubuntu "$OUT"
  ) &
fi
if [[ "$FLAGS" == *konline@* ]]; then
  PAUSEF=$(echo "$FLAGS" | sed -n 's/.*konline@\([^,]*\).*/\1/p')
  (
    end=$(( $(date +%s) + ${KONLINE_WAIT:-900} )); hit=
    while [ "$(date +%s)" -lt "$end" ]; do
      if [ -e "$PAUSEF.reached" ]; then
        hit=$(sudo mariadb -N -e "SHOW GLOBAL STATUS WHERE Variable_name IN ('Duckdb_cdc_compaction_phase','Duckdb_cdc_compactions','Duckdb_cdc_compaction_rounds','Duckdb_cdc_applied')" 2>/dev/null | awk '{printf "%s=%s ", $1, $2}')
        sudo kill -9 "$(pgrep -x mariadbd | head -1)"
        break
      fi
      sleep 0.02
    done
    echo "konline at=$(date +%s.%N) pausefile=$PAUSEF ${hit:-pause marker not seen, no kill}" >> "$OUT/kill9.txt"
    sudo rm -f "$PAUSEF" "$PAUSEF.reached"
    sleep 2
    sudo systemctl reset-failed mariadb 2>/dev/null
    sudo systemctl start mariadb
    for i in $(seq 1 180); do sudo mariadb -N -e "SELECT 1" >/dev/null 2>&1 && break; sleep 1; done
    rec=$(sudo mariadb -N -e 'SELECT `sequence` FROM `_duckdb_cdc`.`checkpoints`' 2>&1 | head -1)
    copies=$(sudo mariadb -N -e "SELECT run_in_duckdb('SELECT count(*) FROM duckdb_tables() WHERE table_name LIKE ''%__cdc_compact''')" 2>&1 | head -1)
    sudo mariadb -N -e "SET GLOBAL duckdb_cdc_enabled=ON" 2>> "$OUT/kill9.txt"
    echo "konline up_at=$(date +%s.%N) recovered_sequence=$rec leftover_copies_after_restart=$copies" >> "$OUT/kill9.txt"
    echo done >> "$OUT/kill9.txt"
  ) &
  KP=$!
fi
if [[ "$FLAGS" == *kflush* ]]; then
  (
    for k in 1 2 3; do
      sleep 2
      end=$(( $(date +%s) + 90 )); hit=
      while [ "$(date +%s)" -lt "$end" ]; do
        s=$(sudo mariadb -N -e "SHOW GLOBAL STATUS WHERE Variable_name IN ('Duckdb_cdc_committer_phase','Duckdb_cdc_committer_batches','Duckdb_cdc_committer_target','Duckdb_cdc_applied')" 2>/dev/null | awk '{printf "%s=%s ", $1, $2}')
        case $s in *Duckdb_cdc_committer_phase=FLUSHING*) ;; *) sleep 0.05; continue ;; esac
        b=$(echo "$s" | sed -n 's/.*Duckdb_cdc_committer_batches=\([0-9]*\).*/\1/p')
        [ -n "$b" ] && [ "$b" -ge ${KMB_MIN:-2} ] || continue
        sudo kill -9 "$(pgrep -x mariadbd | head -1)"; hit="$s"; break
      done
      echo "k=$k at=$(date +%s.%N) ${hit:-no FLUSHING phase within 90 s, no kill}" >> "$OUT/kill9.txt"
      sleep 2
      sudo systemctl reset-failed mariadb 2>/dev/null
      sudo systemctl start mariadb
      for i in $(seq 1 180); do sudo mariadb -N -e "SELECT 1" >/dev/null 2>&1 && break; sleep 1; done
      rec=$(sudo mariadb -N -e 'SELECT `sequence` FROM `_duckdb_cdc`.`checkpoints`' 2>&1 | head -1)
      sudo mariadb -N -e "SET GLOBAL duckdb_cdc_enabled=ON" 2>> "$OUT/kill9.txt"
      echo "k=$k up_at=$(date +%s.%N) recovered_sequence=$rec" >> "$OUT/kill9.txt"
    done
    echo done >> "$OUT/kill9.txt"
  ) &
  KP=$!
fi
if [[ "$FLAGS" == *kill9* ]]; then
  (
    for delay in 7 11 16 9; do
      sleep $delay
      stage=$(sudo mariadb -N -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_apply_stage'" 2>/dev/null | awk '{print $2}')
      applied=$(sudo mariadb -N -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_applied'" 2>/dev/null | awk '{print $2}')
      sudo kill -9 "$(pgrep -x mariadbd | head -1)"
      echo "$(date +%s.%N) kill -9 at stage=$stage applied=$applied" >> "$OUT/kill9.txt"
      sleep 1
      sudo systemctl reset-failed mariadb 2>/dev/null
      sudo systemctl start mariadb
      for i in $(seq 1 120); do sudo mariadb -N -e "SELECT 1" >/dev/null 2>&1 && break; sleep 1; done
      sudo mariadb -N -e "SET GLOBAL duckdb_cdc_enabled=ON" 2>> "$OUT/kill9.txt"
      echo "$(date +%s.%N) restarted, CDC on" >> "$OUT/kill9.txt"
    done
    echo done >> "$OUT/kill9.txt"
  ) &
  KP=$!
fi
DEADLINE=$(( $(date +%s) + TIMEOUT ))
RC=1
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
    if [[ "$FLAGS" == *kill9* || "$FLAGS" == *kflush* || "$FLAGS" == *konline@* ]] && ! grep -q '^done' "$OUT/kill9.txt" 2>/dev/null; then sleep 1; continue; fi
    a=$(val Duckdb_cdc_applied)
    st=$(val Duckdb_cdc_state)
    if [ "$st" = ERROR ]; then q "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_error'" > "$OUT/cdc_error.txt"; RC=2; break; fi
    if [ -n "$a" ] && [ "$a" -ge "$TARGET" ]; then RC=0; break; fi
    if [[ "$FLAGS" == *kill9* || "$FLAGS" == *kflush* || "$FLAGS" == *konline@* ]]; then
      grep -q '^done' "$OUT/kill9.txt" 2>/dev/null || { sleep 1; continue; }
    else
      pgrep -x mariadbd >/dev/null || { echo "mariadbd died" > "$OUT/FAILED"; RC=3; break; }
    fi
    sleep 1
done
date +%s.%N > "$OUT/t_done.txt"
sleep 2
q "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" > "$OUT/status_end.txt"
kill $SP $PP $IP $MP 2>/dev/null
q "SET GLOBAL duckdb_cdc_enabled=OFF"
for i in $(seq 1 120); do [ "$(val Duckdb_cdc_state)" = STOPPED ] && break; sleep 1; done
sudo dmesg | grep -i 'out of memory\|oom-kill' | tail -3 > "$OUT/oom.txt" 2>&1
if [[ "$FLAGS" == *tmpfs* ]]; then sudo systemctl stop mariadb; sudo umount /var/lib/mysql/duckdb_cdc; fi
echo "rc=$RC" > "$OUT/rc.txt"
exit $RC
