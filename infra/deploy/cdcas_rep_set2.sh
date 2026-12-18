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
"${SSH[@]}" ubuntu@$REP "${SSH[@]}" ubuntu@$REP 'sudo systemctl restart mariadb; for i in $(seq 1 60); do sudo mariadb -N -e "select 1" >/dev/null 2>&1 && break; sleep 2; done; sudo mariadb -N -e "SET GLOBAL duckdb_cdc_enabled=ON"'
SRCIP=$(python3 -c "import json;print(json.load(open('$AS/hosts_$STAND.json'))['src']['public_ip'])")
sleep 5
for i in $(seq 1 900); do
  head=$("${SSH[@]}" -n ubuntu@$SRCIP "sudo mariadb -N -e 'SHOW MASTER STATUS'" | awk '{print $1":"$2}')
  cur=$("${SSH[@]}" -n ubuntu@$REP "sudo mariadb -N -e \"SHOW GLOBAL STATUS WHERE Variable_name IN ('Duckdb_cdc_applied_file','Duckdb_cdc_applied_position','Duckdb_cdc_state')\"" | awk '{print $2}' | tr '\n' ' ')
  f=$(echo $cur | awk '{print $1}'); p=$(echo $cur | awk '{print $2}'); st=$(echo $cur | awk '{print $3}')
  [ "$f:$p" = "$head" ] && [ "$st" = RUNNING ] && break
  sleep 3
done
echo "head=$head applied=$f:$p state=$st"
"${SSH[@]}" -n ubuntu@$REP 'sudo mariadb -N -e "select @@duckdb_max_threads"'
