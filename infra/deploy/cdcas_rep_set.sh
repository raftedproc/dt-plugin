#!/bin/bash
# cdcas_rep_set.sh <stand> [cnf line ...]   (no lines: remove experiment cnf). Restarts replica, enables CDC, waits for catch-up.
STAND=$1; shift
AS=/home/ubuntu/bench-artifacts/cdc-limits/apply_speed
REP=$(python3 -c "import json;print(json.load(open('$AS/hosts_$STAND.json'))['rep']['public_ip'])")
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
if [ $# -gt 0 ]; then
  { echo '[mariadbd]'; for l in "$@"; do echo "$l"; done; } > /tmp/z96-exp.$$.cnf
  scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR /tmp/z96-exp.$$.cnf ubuntu@$REP:/tmp/z96-exp.cnf
  "${SSH[@]}" ubuntu@$REP "sudo install -m 0644 /tmp/z96-exp.cnf /etc/mysql/mariadb.conf.d/z96-exp.cnf"
else
  "${SSH[@]}" ubuntu@$REP "sudo rm -f /etc/mysql/mariadb.conf.d/z96-exp.cnf"
fi
"${SSH[@]}" ubuntu@$REP 'sudo systemctl restart mariadb; for i in $(seq 1 60); do sudo mariadb -N -e "select 1" >/dev/null 2>&1 && break; sleep 2; done; sudo mariadb -N -e "SET GLOBAL duckdb_cdc_enabled=ON"; for i in $(seq 1 300); do s=$(sudo mariadb -N -e "SHOW GLOBAL STATUS WHERE Variable_name IN (\"Duckdb_cdc_pending_records\",\"Duckdb_cdc_state\")" | tr "\n\t" "  "); echo "$s" | grep -q "pending_records 0" && echo "$s" | grep -q "state RUNNING" && break; sleep 2; done; echo "$s"; sudo mariadb -N -e "select @@duckdb_max_threads"'
