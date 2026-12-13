#!/usr/bin/env bash
# Verify that the analytical report query is routed to hostgroup 30.
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$DIR"
[ -f .env ] || { echo 'run local/up.sh first' >&2; exit 1; }
set -a; . ./.env; set +a
DOCKER=(docker)
if [ -n "${DOCKER_CONTEXT:-}" ]; then DOCKER=(docker --context "$DOCKER_CONTEXT"); fi
COMPOSE=("${DOCKER[@]}" compose -f compose.yaml)

"${COMPOSE[@]}" exec -T client \
  mariadb --skip-ssl -hproxysql -P6033 -uapp -p"$BENCH_PASSWORD" -Dcdc_bench \
  -N -B -e 'SELECT id,k FROM sbtest3 ORDER BY k LIMIT 1' >/dev/null
sleep 1
row=$("${COMPOSE[@]}" exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" proxysql \
  mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin -N -B -e \
  "SELECT hostgroup, digest_text, count_star FROM stats_mysql_query_digest WHERE digest_text LIKE 'SELECT id,k FROM sbtest3 ORDER BY k%' ORDER BY count_star DESC LIMIT 1")

if [ -z "$row" ]; then
  echo 'no digest row for the report query' >&2
  exit 1
fi
hostgroup=${row%%$'\t'*}
if [ "$hostgroup" != "30" ]; then
  echo "report query went to hostgroup $hostgroup, expected 30: $row" >&2
  exit 1
fi
printf 'hostgroup=%s\n%s\n' "$hostgroup" "$row"
