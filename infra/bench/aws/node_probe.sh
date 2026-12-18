#!/usr/bin/env bash
procs() { grep -lx "$1" /proc/[0-9]*/comm 2>/dev/null | wc -l | tr -d " "; }
svc() {
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl is-active "$1" 2>/dev/null || true
  elif [ "$(procs "$2")" -gt 0 ]; then
    echo active
  else
    echo inactive
  fi
}
echo "host=$(hostname)"
echo "arch=$(uname -m)"
echo "mariadb=$(svc mariadb mariadbd)"
echo "proxysql=$(svc proxysql proxysql)"
echo "root_free_pct=$(df -P / | awk 'NR==2{gsub("%","",$5); print 100-$5}')"
if [ -d /var/lib/mysql ]; then echo "data_free_pct=$(df -P /var/lib/mysql | awk 'NR==2{gsub("%","",$5); print 100-$5}')"; fi
echo "nproc=$(nproc)"
echo "mem_total_kb=$(awk '/^MemTotal/{print $2}' /proc/meminfo)"
echo "kernel=$(uname -r)"
echo "load1=$(cut -d' ' -f1 /proc/loadavg)"
echo "sysbench=$(procs sysbench)"
echo "apt_lock=$(if fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then echo held; else echo free; fi)"
if command -v chronyc >/dev/null 2>&1; then
  echo "chrony_offset_ms=$(chronyc tracking 2>/dev/null | awk '/System time/{printf "%.3f", $4*1000}')"
fi
imds=instance-data.ec2.internal
token=$(curl -s -m 2 -X PUT http://$imds/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null || true)
if [ -n "$token" ]; then
  echo "instance_type=$(curl -s -m 2 -H "X-aws-ec2-metadata-token: $token" http://$imds/latest/meta-data/instance-type)"
fi
if command -v mariadb >/dev/null 2>&1 && [ "$(svc mariadb mariadbd)" = active ]; then
  sudo -n mariadb -NBe "show global variables like 'duckdb_cdc_%'" 2>/dev/null | awk -F'\t' '{print "var_" tolower($1) "=" $2}'
  sudo -n mariadb -NBe "show global status like 'Duckdb_cdc_%'" 2>/dev/null | awk -F'\t' '{print "status_" tolower($1) "=" $2}'
  sudo -n mariadb -NBe "show global variables where Variable_name like 'duckdb%' and Variable_name not like 'duckdb_cdc_%'" 2>/dev/null | awk -F'\t' '{print "var_" tolower($1) "=" $2}'
  sudo -n mariadb -NBe "show global variables where Variable_name in ('version','innodb_buffer_pool_size','max_connections','sync_binlog','innodb_flush_log_at_trx_commit','innodb_flush_method','innodb_io_capacity','innodb_log_file_size','innodb_doublewrite','binlog_format','binlog_row_image','binlog_checksum','log_bin','thread_handling')" 2>/dev/null | awk -F'\t' '{print "var_" tolower($1) "=" $2}'
fi
