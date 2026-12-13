#!/usr/bin/env bash
# Build and start the homelab stand, render configuration and secrets.
set -euo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$DIR/.." && pwd)
NO_BUILD=0

while [ $# -gt 0 ]; do
  case "$1" in
    --no-build) NO_BUILD=1 ;;
    --context) shift; export DOCKER_CONTEXT=${1:?--context needs a name} ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

command -v openssl >/dev/null || { echo 'openssl is required' >&2; exit 1; }
command -v docker >/dev/null || { echo 'docker is required' >&2; exit 1; }

DOCKER=(docker)
if [ -n "${DOCKER_CONTEXT:-}" ]; then DOCKER=(docker --context "$DOCKER_CONTEXT"); fi
cd "$DIR"
COMPOSE=("${DOCKER[@]}" compose -f compose.yaml)

# One up.sh at a time. flock is Linux-only; macOS falls back to a lock dir.
LOCKFILE="$DIR/.up.lock"
exec 9>"$LOCKFILE"
if command -v flock >/dev/null 2>&1; then
  flock -n 9 || { echo "another local/up.sh is running" >&2; exit 1; }
else
  LOCKDIR="$DIR/.up.lock.d"
  if ! mkdir "$LOCKDIR" 2>/dev/null; then
    echo "another local/up.sh is running" >&2
    exit 1
  fi
  trap 'rmdir "$LOCKDIR" 2>/dev/null || true' EXIT
fi

if [ ! -f .env ]; then
  umask 077
  {
    echo 'MARIADB_VERSION=13.2.1'
    echo 'MARIADB_PACKAGE_VERSION=1:13.2.1+maria~ubu2404'
    echo 'DUCKDB_PLUGIN_PACKAGE_VERSION=1:13.2.1-2.0.1+maria~ubu2404'
    echo "BENCH_PASSWORD=$(openssl rand -hex 16)"
    echo "CDC_PASSWORD=$(openssl rand -hex 16)"
    echo "MONITOR_PASSWORD=$(openssl rand -hex 16)"
    echo "PROXYSQL_ADMIN_PASSWORD=$(openssl rand -hex 16)"
  } > .env
  chmod 600 .env
  echo "generated $DIR/.env"
fi
set -a; . ./.env; set +a

mkdir -p runtime/config runtime/tls runtime/init runtime/proxysql runtime/client-work
chmod 700 runtime runtime/tls

# First-boot configuration (the Ansible roles write the full files later).
cp config/99-local-source.cnf runtime/config/99-local-source.cnf
cp config/99-local-replica.cnf runtime/config/99-local-replica.cnf

if [ ! -f runtime/tls/server-cert.pem ]; then
  echo 'generating the local TLS CA and server certificate'
  (
    cd runtime/tls
    umask 077
    openssl genrsa -out ca-key.pem 4096 >/dev/null 2>&1
    openssl req -x509 -new -nodes -key ca-key.pem -sha256 -days 3650 \
      -subj '/CN=cdc-bench-local-ca' -out ca.pem >/dev/null 2>&1
    openssl genrsa -out server-key.pem 2048 >/dev/null 2>&1
    openssl req -new -key server-key.pem -subj '/CN=source' -out server.csr >/dev/null 2>&1
    printf 'subjectAltName=DNS:source,DNS:replica,DNS:cdc-src,DNS:localhost,IP:127.0.0.1\n' > san.ext
    openssl x509 -req -in server.csr -CA ca.pem -CAkey ca-key.pem -CAcreateserial \
      -out server-cert.pem -days 3650 -sha256 -extfile san.ext >/dev/null 2>&1
    chmod 600 ca-key.pem server-key.pem
    chmod 644 ca.pem server-cert.pem
  )
fi

render() {
  sed -e "s|__BENCH_PASSWORD__|${BENCH_PASSWORD}|g" \
      -e "s|__CDC_PASSWORD__|${CDC_PASSWORD}|g" \
      -e "s|__MONITOR_PASSWORD__|${MONITOR_PASSWORD}|g" \
      -e "s|__PROXYSQL_ADMIN_PASSWORD__|${PROXYSQL_ADMIN_PASSWORD}|g" \
      "$1" > "$2"
  chmod 600 "$2"
}
render config/source-init.sql.tmpl runtime/init/source.sql
render config/replica-init.sql.tmpl runtime/init/replica.sql
render config/proxysql.cnf.tmpl runtime/proxysql/proxysql.cnf
render config/proxysql-apply.sql.tmpl runtime/proxysql/apply.sql

if [ "$NO_BUILD" -eq 0 ]; then
  echo 'building the MariaDB 13.2.1 / DuckDB images (this can take a few minutes)'
  "${COMPOSE[@]}" build
fi
"${COMPOSE[@]}" up -d

wait_for() {
  local service=$1 i
  for i in $(seq 1 120); do
    if "${COMPOSE[@]}" exec -T "$service" mariadb-admin ping --silent >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo "$service did not become ready" >&2
  "${COMPOSE[@]}" logs --tail 50 "$service" >&2 || true
  return 1
}
wait_for source
wait_for replica
# Recreated backends get new Docker DNS addresses; ProxySQL caches them.
"${COMPOSE[@]}" restart proxysql >/dev/null

echo 'applying the idempotent init SQL'
"${COMPOSE[@]}" exec -T source mariadb < runtime/init/source.sql
"${COMPOSE[@]}" exec -T replica mariadb < runtime/init/replica.sql

wait_for_proxysql() {
  local i
  for i in $(seq 1 60); do
    if "${COMPOSE[@]}" exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" proxysql \
         mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin -N -B -e 'SELECT 1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo 'proxysql did not become ready' >&2
  "${COMPOSE[@]}" logs --tail 50 proxysql >&2 || true
  return 1
}
wait_for_proxysql

echo 'applying the ProxySQL runtime configuration'
"${COMPOSE[@]}" exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" proxysql \
  mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin < runtime/proxysql/apply.sql

echo 'verifying the report-rule route'
"${COMPOSE[@]}" exec -T client \
  mariadb --skip-ssl -hproxysql -P6033 -uapp -p"$BENCH_PASSWORD" -Dcdc_bench \
  -N -B -e 'SELECT id,k FROM sbtest3 ORDER BY k LIMIT 1' >/dev/null
sleep 1
route=$("${COMPOSE[@]}" exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" proxysql \
  mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin -N -B -e \
  "SELECT hostgroup FROM stats_mysql_query_digest WHERE digest_text LIKE 'SELECT id,k FROM sbtest3 ORDER BY k%' ORDER BY count_star DESC LIMIT 1")
if [ "$route" != "30" ]; then
  echo "ProxySQL report query went to hostgroup '$route', expected 30" >&2
  exit 1
fi
echo 'ProxySQL report query -> hostgroup 30'

umask 077
{
  echo "bench_password: \"${BENCH_PASSWORD}\""
  echo "cdc_password: \"${CDC_PASSWORD}\""
  echo "monitor_password: \"${MONITOR_PASSWORD}\""
  echo "proxy_admin_password: \"${PROXYSQL_ADMIN_PASSWORD}\""
} > secrets.yml
chmod 600 secrets.yml

echo
echo 'local stand is up:'
echo '  OLTP MariaDB 13.2.1     127.0.0.1:13306  (container cdc-bench-source)'
echo '  DuckDB MariaDB 13.2.1   127.0.0.1:13307  (container cdc-bench-replica)'
echo '  ProxySQL 3.0.13         127.0.0.1:16033  admin 16032 (admin/admin from local/.env)'
echo
echo 'next: provider the containers with the same roles as AWS:'
echo "  cd $ROOT && ansible-playbook -i ansible/inventories/local/hosts.yml ansible/playbooks/local.yml"
echo
echo 'note: without local/artifacts/duckdb_cdc.so the stand is engine-only (no CDC).'
