#!/usr/bin/env bash
# Copy optional CDC artifacts mounted from the host, then start MariaDB.
set -euo pipefail

if [ ! -d /var/lib/mysql/mysql ]; then
  echo 'initialising the MariaDB data directory'
  mariadb-install-db --user=mysql --datadir=/var/lib/mysql --skip-test-db >/dev/null
fi

if [ -d /opt/cdc-artifacts ]; then
  for artifact in /opt/cdc-artifacts/*.so; do
    [ -e "$artifact" ] || continue
    cp -f "$artifact" /usr/lib/mysql/plugin/
    chmod 0644 "/usr/lib/mysql/plugin/$(basename "$artifact")"
  done
fi

if [ -d /opt/local-tls ]; then
  install -d -m 0755 /etc/mysql/tls
  cp -f /opt/local-tls/* /etc/mysql/tls/ 2>/dev/null || true
  chown root:mysql /etc/mysql/tls/* 2>/dev/null || true
  chmod 0644 /etc/mysql/tls/ca.pem /etc/mysql/tls/server-cert.pem 2>/dev/null || true
  chmod 0640 /etc/mysql/tls/server-key.pem 2>/dev/null || true
fi

chown -R mysql:mysql /run/mysqld /var/lib/mysql 2>/dev/null || true
exec "$@"
