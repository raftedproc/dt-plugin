#!/bin/bash
# cdcas_src_tmpfs.sh <stand> on|off : move the source datadir to RAM (/dev/shm) and back. Source durability is irrelevant for a load generator; replica settings are untouched.
STAND=$1; MODE=$2
AS=/home/ubuntu/bench-artifacts/cdc-limits/apply_speed
SRC=$(python3 -c "import json;print(json.load(open('$AS/hosts_$STAND.json'))['src']['public_ip'])")
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
if [ "$MODE" = on ]; then
"${SSH[@]}" ubuntu@$SRC 'set -e
F=$(sudo mariadb -N -e "FLUSH BINARY LOGS; SHOW MASTER STATUS" | awk "{print \$1}"); sudo mariadb -N -e "PURGE BINARY LOGS TO \"$F\""
printf "[mariadbd]\nbinlog-space-limit=60G\n" | sudo tee /etc/mysql/mariadb.conf.d/99zz-tmpfs.cnf >/dev/null
sudo systemctl stop mariadb
sudo mkdir -p /dev/shm/mysql
sudo rsync -a /var/lib/mysql/ /dev/shm/mysql/
sudo mount --bind /dev/shm/mysql /var/lib/mysql
sudo systemctl start mariadb
sudo mariadb -N -e "select @@datadir; show master status"; df -h /dev/shm | tail -1; du -sh /dev/shm/mysql | tail -1'
else
"${SSH[@]}" ubuntu@$SRC 'set -e
sudo systemctl stop mariadb
sudo umount /var/lib/mysql
sudo rm -f /etc/mysql/mariadb.conf.d/99zz-tmpfs.cnf
sudo rsync -a /dev/shm/mysql/ /var/lib/mysql/
sudo rm -rf /dev/shm/mysql
sudo systemctl start mariadb
sudo mariadb -N -e "select @@datadir; show master status"'
fi
