#!/bin/sh
# Readiness probe for the local ProxySQL container.
#
# The admin interface answers before ProxySQL can serve anything, so "SELECT 1"
# on its own is not readiness. This probe reads the admin tables and reports
# the container healthy only when the admin session works and every backend it
# knows is ONLINE. Credentials come from a mounted file (runtime/proxysql/
# health.cnf): they must not appear in the healthcheck command line.
set -u

cnf=/etc/proxysql-health.cnf

query() {
  mariadb --defaults-extra-file="$cnf" --connect-timeout=3 \
    --batch --skip-column-names -e "$1" 2>/dev/null
}

one=$(query 'SELECT 1') || exit 1
[ "$one" = 1 ] || exit 1

total=$(query 'SELECT COUNT(*) FROM runtime_mysql_servers') || exit 1
online=$(query "SELECT COUNT(*) FROM runtime_mysql_servers WHERE status='ONLINE'") || exit 1
case "$total$online" in
  ''|*[!0-9]*) exit 1 ;;
esac
# source (10) and replica (30): fewer means the stand cannot serve the bench.
[ "$total" -ge 2 ] || exit 1
[ "$online" = "$total" ] || exit 1

exit 0
