#!/bin/bash
B=/home/ubuntu/bench-artifacts/cdc-limits/threads_rerun2
D=/home/ubuntu/aurora-gg-orthus-tidb-perftest/perf_comparsion_scrpts/deploy
S=/tmp/claude-1000/-home-ubuntu-aurora-gg-orthus-tidb-perftest/7cef6b71-4484-4185-89e7-c83c7f9a8db3/scratchpad
. $B/env.sh
O="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
log(){ echo "$(date -u +%FT%TZ) $*" >> $B/setup.log; }
export A=$B HOSTS=$B/hosts_as5.json
log gotpc
scp -q -r $O $S/gotpc-src ubuntu@$CLI_PUB:/tmp/gotpc-src
ssh $O ubuntu@$CLI_PUB 'set -e; cd /tmp && curl -fsSLO https://go.dev/dl/go1.25.4.linux-arm64.tar.gz && sudo tar -C /usr/local -xzf go1.25.4.linux-arm64.tar.gz && cd /tmp/gotpc-src && export PATH=$PATH:/usr/local/go/bin GOFLAGS=-buildvcs=false GOEXPERIMENT=jsonv2 && go build -o /tmp/go-tpc ./cmd/go-tpc && mkdir -p ~/gotpc && cp /tmp/go-tpc ~/gotpc/ && printf "[client]\nskip-ssl\n" > ~/.my.cnf' > $B/gotpc.log 2>&1 || { log "gotpc failed"; exit 1; }
log deploy1
STAGES="source replica client" bash $D/cdcart_deploy.sh > $B/deploy1.out 2>&1
ssh $O ubuntu@$CLI_PUB '. ~/bench/env
mysql -h127.0.0.1 -P6032 -uadmin -padmin -e "
UPDATE global_variables SET variable_value=\"monitor\" WHERE variable_name=\"mysql-monitor_username\";
UPDATE global_variables SET variable_value=\"$MON_PW\" WHERE variable_name=\"mysql-monitor_password\";
UPDATE global_variables SET variable_value=\"false\" WHERE variable_name=\"mysql-have_ssl\";
UPDATE global_variables SET variable_value=\"0.0.0.0:6033;0.0.0.0:6034\" WHERE variable_name=\"mysql-interfaces\";
SAVE MYSQL VARIABLES TO DISK;
DELETE FROM mysql_servers;
INSERT INTO mysql_servers (hostgroup_id, hostname, port, max_connections, comment) VALUES (10,\"$SRC_ADDR\",3306,4000,\"mariadb\"), (30,\"$REP_ADDR\",3306,4000,\"duckdb-replica\");
SAVE MYSQL SERVERS TO DISK;
DELETE FROM mysql_users;
INSERT INTO mysql_users (username, password, default_hostgroup, transaction_persistent) VALUES (\"app\",\"$APP_PW\",10,1);
SAVE MYSQL USERS TO DISK;" 2>&1 | grep -v Deprecated
sudo systemctl restart proxysql; sleep 6
mysql -h127.0.0.1 -P6032 -uadmin -padmin -N -e "LOAD MYSQL SERVERS TO RUNTIME; LOAD MYSQL USERS TO RUNTIME" 2>&1 | grep -v Deprecated
mysql -h127.0.0.1 -P6033 -uapp -p$APP_PW -N -e "select @@hostname" 2>&1 | grep -v Deprecated; mysql -h127.0.0.1 -P6034 -uapp -p$APP_PW -N -e "select 1" 2>&1 | grep -v Deprecated' > $B/proxysql.log 2>&1
log deploy2
STAGES="prepare snapshot enable" bash $D/cdcart_deploy.sh > $B/deploy2.out 2>&1
grep -q "Duckdb_cdc_state	RUNNING" $B/deploy2.out || { log "CDC not running"; exit 1; }
log chload
bash $B/scripts/ch_load.sh > $B/ch_load.out 2>&1
grep -q DONE $B/ch_load.log || { log "ch_load failed"; exit 1; }
log extradisk
for h in $SRC_PUB $REP_PUB; do scp -q $O $B/scripts/collect.sh ubuntu@$h:/tmp/collect.sh; ssh $O ubuntu@$h 'mkdir -p ~/bench && cp /tmp/collect.sh ~/bench/'; done
scp -q $O $B/scripts/thread_sampler2.py $B/../threads_rerun/scripts/io_sampler.sh ubuntu@$REP_PUB:/tmp/
ssh $O ubuntu@$REP_PUB 'lsblk -d -o NAME,SIZE,TYPE; DEV=$(lsblk -dn -o NAME,SIZE | awk "\$2==\"100G\"{print \$1}" | head -1); echo dev=$DEV; sudo mkfs.ext4 -q /dev/$DEV && sudo mkdir -p /mnt/tmpdisk && sudo mount /dev/$DEV /mnt/tmpdisk && sudo install -d -m 0750 -o mysql -g mysql /mnt/tmpdisk/duckdb_tmp && df -h /mnt/tmpdisk | tail -1; echo $DEV > /tmp/tmpdev' > $B/extradisk.log 2>&1
log done; touch $B/setup.done
