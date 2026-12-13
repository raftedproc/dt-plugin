#!/usr/bin/env bash
# Show container state, versions, DuckDB engine status, ProxySQL and CDC state.
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DOCKER=(docker)
if [ -n "${DOCKER_CONTEXT:-}" ]; then DOCKER=(docker --context "$DOCKER_CONTEXT"); fi
cd "$DIR"
[ -f .env ] || { echo 'run local/up.sh first' >&2; exit 1; }
set -a; . ./.env; set +a
COMPOSE=("${DOCKER[@]}" compose -f compose.yaml)
"${COMPOSE[@]}" ps
echo
echo '== source'
"${COMPOSE[@]}" exec -T source mariadb -N -e \
  "SELECT @@version, @@log_bin, @@binlog_format, @@binlog_row_image, @@binlog_checksum, @@have_ssl;" 2>/dev/null || true
echo
echo '== replica'
"${COMPOSE[@]}" exec -T replica mariadb -N -e \
  "SELECT @@version, @@have_ssl; SELECT ENGINE, SUPPORT FROM information_schema.ENGINES WHERE ENGINE='DuckDB';" 2>/dev/null || true
"${COMPOSE[@]}" exec -T replica mariadb -N -e \
  "SELECT PLUGIN_NAME, PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME LIKE 'DUCKDB%';" 2>/dev/null || true
"${COMPOSE[@]}" exec -T replica mariadb -N -e \
  "SHOW GLOBAL STATUS WHERE Variable_name IN ('Duckdb_cdc_state','Duckdb_cdc_pending_records','Duckdb_cdc_applied');" 2>/dev/null || true
echo
echo '== proxysql'
"${COMPOSE[@]}" exec -T proxysql proxysql --version 2>/dev/null | head -1 || true
"${COMPOSE[@]}" exec -T proxysql mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin -p"${PROXYSQL_ADMIN_PASSWORD}" -N -e \
  "SELECT hostgroup_id, hostname, port, status FROM runtime_mysql_servers;" 2>/dev/null || true
echo '== report rule'
"${COMPOSE[@]}" exec -T proxysql mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin -p"${PROXYSQL_ADMIN_PASSWORD}" -N -e \
  "SELECT rule_id, match_pattern, destination_hostgroup FROM runtime_mysql_query_rules;" 2>/dev/null || true
