#!/usr/bin/env bash
set -u
datadir=/var/lib/mysql
staging=$datadir.cdc-drain-new
backup=$datadir.cdc-drain-backup
snapshot=/srv/cdc-bench/drain_snapshot
cnf=/etc/mysql/mariadb.conf.d/z95-drain.cnf
restart=0
[ -e "$cnf" ] && restart=1
pids=$(sudo -n pgrep -f '^[^ ]*python[0-9.]* [^ ]*drain_node[.]py( |$)' | tr '\n' ' ')
if [ -n "${pids// /}" ]; then
  restart=1
  echo "drain heal: SIGTERM to drain_node.py $pids"
  sudo -n kill -TERM $pids 2> /dev/null
  sudo -n timeout 900 bash -c 'for p; do tail --pid="$p" -f /dev/null; done' _ $pids
  sudo -n kill -KILL $pids 2> /dev/null
fi
watchers=$(sudo -n pgrep -f '^python3 ceiling_node[.]py (watch|finalize)( |$)' | tr '\n' ' ')
if [ -n "${watchers// /}" ]; then
  echo "drain heal: SIGTERM to ceiling_node.py $watchers"
  for d in /srv/cdc-bench/ceiling/*/; do [ -d "$d" ] && sudo -n touch "$d/stop"; done
  sudo -n kill -TERM $watchers 2> /dev/null
  sudo -n timeout 120 bash -c 'for p; do tail --pid="$p" -f /dev/null; done' _ $watchers
  sudo -n kill -KILL $watchers 2> /dev/null
  sudo -n pkill -x perf
fi
if [ ! -e "$datadir" ] && [ -d "$backup" ]; then
  echo "drain heal: $datadir is missing, moving $backup back"
  sudo -n mv "$backup" "$datadir"
  restart=1
fi
if [ "$restart" = 1 ]; then
  sudo -n pkill -x perf
  sudo -n rm -f "$cnf"
  sudo -n systemctl restart mariadb
fi
sudo -n rm -rf "$snapshot" "$staging"
if [ -d "$datadir" ] && sudo -n systemctl is-active --quiet mariadb; then
  sudo -n rm -rf "$backup"
elif [ -e "$backup" ]; then
  echo "drain heal: keeping $backup, $datadir is missing or mariadb is not active"
fi
true
