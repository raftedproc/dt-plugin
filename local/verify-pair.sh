#!/bin/bash
set -euo pipefail
PAIR="${PAIR:-/pair}"
DATADIR=/tmp/verify-data
SOCK=/tmp/verify.sock
LOG=/tmp/verify-error.log
PLUGIN_DIR=/usr/lib/mysql/plugin

if ! command -v mariadbd >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get install -y -q ca-certificates
  cat > /etc/apt/sources.list.d/mariadb.sources <<REPO
Types: deb
URIs: https://archive.mariadb.org/mariadb-13.2.1/repo/ubuntu
Suites: noble
Components: main
Trusted: yes
REPO
  apt-get update -q
  apt-get install -y -q mariadb-server libatomic1 libcurl4t64 libssl3t64
fi

mkdir -p /run/mysqld; chown mysql:mysql /run/mysqld
cp "$PAIR/ha_duckdb.so" "$PAIR/duckdb_cdc.so" "$PLUGIN_DIR/"
mkdir -p "$DATADIR"
chown mysql:mysql "$DATADIR"
mariadb-install-db --user=mysql --datadir="$DATADIR" --skip-test-db >/dev/null

mariadbd --user=mysql --datadir="$DATADIR" --socket="$SOCK" --skip-networking \
  --log-error="$LOG" --plugin-load-add=ha_duckdb.so --plugin-load-add=duckdb_cdc.so \
  --duckdb-cdc-enabled=OFF &
SERVER=$!
for i in $(seq 1 90); do
  mariadb --socket="$SOCK" -e 'select 1' >/dev/null 2>&1 && break
  kill -0 "$SERVER" 2>/dev/null || { cat "$LOG"; exit 1; }
  sleep 1
done

mariadb --socket="$SOCK" -e "select version(); show plugins" | grep -iE "^[0-9]|duckdb|cdc" || true
echo "--- engines"
mariadb --socket="$SOCK" -e "show engines" | grep -i duckdb || { cat "$LOG"; exit 1; }
echo "--- cdc variables"
mariadb --socket="$SOCK" -e "show global variables like 'duckdb_cdc_enabled'; show global status like 'duckdb_cdc%'" | head -20
echo "--- duckdb table roundtrip"
mariadb --socket="$SOCK" -e "create database t; create table t.a (id int primary key, v varchar(10)) engine=duckdb; insert into t.a values (1,'x'),(2,'y'); select count(*), max(v) from t.a"
echo "--- error log warnings"
grep -iE "incompatible|error|\[Warning\]" "$LOG" || echo "none"
kill "$SERVER"
wait "$SERVER" || true
