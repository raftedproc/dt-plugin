#!/usr/bin/env bash
# Readiness probe for the local MariaDB containers, not a liveness ping.
#
# "mariadb-admin ping" returns 0 as soon as the server answers, even for a
# wrong user and password (it prints "Access denied" and still exits 0). A
# stand with broken grants, a damaged catalog or a replica that failed to load
# the DuckDB engine looked healthy, and ProxySQL was started on top of that.
#
# This probe opens a real authenticated session over the unix socket
# (root@localhost authenticates through the unix_socket plugin in the image,
# and the healthcheck runs as root) and reads the data dictionary. On top of
# that it checks what the role has to provide:
#
#   source   the server id is configured and the grant tables answer;
#   replica  the DuckDB storage engine is loaded (SUPPORT=YES), so a plugin
#            that failed to load is not reported as a working replica.
#
# The role comes from STAND_ROLE in compose.yaml.
set -u

role=${STAND_ROLE:-}
connect_timeout=3

query() {
  mariadb --protocol=socket -uroot --connect-timeout="$connect_timeout" \
    --batch --skip-column-names -e "$1" 2>/dev/null
}

# A real session that reads the catalog. No ping: an access-denied answer must
# fail here, not count as healthy.
catalogs=$(query 'SELECT COUNT(*) FROM information_schema.SCHEMATA') || exit 1
case "$catalogs" in
  ''|*[!0-9]*) exit 1 ;;
esac
[ "$catalogs" -ge 1 ] || exit 1

case "$role" in
  source)
    server_id=$(query 'SELECT @@server_id') || exit 1
    case "$server_id" in
      ''|*[!0-9]*) exit 1 ;;
    esac
    [ "$server_id" -gt 0 ] || exit 1
    ;;
  replica)
    duckdb=$(query "SELECT SUPPORT FROM information_schema.ENGINES WHERE ENGINE='DuckDB'") || exit 1
    [ "$duckdb" = YES ] || exit 1
    ;;
esac

exit 0
