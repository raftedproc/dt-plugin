#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
. "$A/secrets.env"
cat > "$A/workload.lua" <<'EOL'
dofile('/usr/share/sysbench/oltp_read_write.lua')
local original = create_table
function create_table(drv, con, n)
  con:query('SET SESSION sql_log_bin=0')
  original(drv, con, n)
end
function sysbench.hooks.before_restart_event(errdesc)
  local code = errdesc.sql_errno
  if code ~= 1213 and code ~= 1020 and code ~= 1205 then
    error('Unexpected retry code ' .. tostring(code))
  end
  con:query('ROLLBACK')
  io.stderr:write(string.format('CDC_RETRY sql_errno=%d thread=%d\n', code, sysbench.tid))
end
EOL
printf 'SRC_HOST=%s\nSB_PW=%s\nSB_TABLES=8\nSB_TABLE_SIZE=10000000\n' "$SRC_PRIV" "$SB_PW" > "$A/client_env.sh"
chmod 600 "$A/client_env.sh"
"${SCP[@]}" "$A/workload.lua" "$A/client_env.sh" "ubuntu@$CLI:/srv/cdc/"
ssh_cli "chmod 600 /srv/cdc/client_env.sh; cd /srv/cdc && nohup bash -c '. ./client_env.sh; sysbench workload.lua --db-driver=mysql --mysql-host=\$SRC_HOST --mysql-user=bench --mysql-password=\$SB_PW --mysql-db=cdc_bench --mysql-storage-engine=innodb --auto-inc=off --tables=\$SB_TABLES --table-size=\$SB_TABLE_SIZE --threads=8 --rand-seed=42299 prepare' > prepare.out 2>&1 < /dev/null & echo started"
clog "prepare started on client"
