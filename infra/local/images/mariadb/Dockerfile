# MariaDB 13.2.1 for the homelab stand.
#
# The official mariadb:13.2.1 image is an RC built on Ubuntu 26.04
# (1:13.2.1+maria~ubu2604), while the engine and the previous measurements
# are tied to the Ubuntu 24.04 (noble) archive packages. Building here from
# ubuntu:24.04 + archive.mariadb.org/mariadb-13.2.1 reproduces the AWS hosts.
FROM ubuntu:24.04 AS base

ARG MARIADB_VERSION=13.2.1
ARG MARIADB_PACKAGE_VERSION=1:13.2.1+maria~ubu2404
ENV DEBIAN_FRONTEND=noninteractive

# Do not let package postinst scripts try to start services during the build.
RUN printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && chmod +x /usr/sbin/policy-rc.d

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg lsb-release openssl procps sysstat \
      python3 python3-apt python3-pymysql tini \
 && install -d -m 0755 /etc/apt/keyrings \
 && curl -fsSL https://mariadb.org/mariadb_release_signing_key.pgp \
      | gpg --dearmor -o /etc/apt/keyrings/mariadb.gpg \
 && echo "deb [signed-by=/etc/apt/keyrings/mariadb.gpg] https://archive.mariadb.org/mariadb-${MARIADB_VERSION}/repo/ubuntu noble main" \
      > /etc/apt/sources.list.d/mariadb.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      mariadb-server="${MARIADB_PACKAGE_VERSION}" \
      mariadb-client="${MARIADB_PACKAGE_VERSION}" \
      mariadb-test="${MARIADB_PACKAGE_VERSION}" \
      libatomic1 \
 && rm -rf /var/lib/apt/lists/*

# The package postinst initialises /var/lib/mysql on Ubuntu; only run the
# installer when it did not (and verify the result either way).
RUN mkdir -p /run/mysqld /var/lib/mysql \
 && chown -R mysql:mysql /run/mysqld /var/lib/mysql \
 && if [ ! -d /var/lib/mysql/mysql ]; then \
      mariadb-install-db --user=mysql --datadir=/var/lib/mysql --skip-test-db; \
    fi \
 && test -d /var/lib/mysql/mysql \
 && rm -f /usr/sbin/policy-rc.d

# Readiness probe (see healthcheck.sh): an authenticated read, not a ping.
COPY images/mariadb/healthcheck.sh /usr/local/bin/healthcheck.sh
COPY images/mariadb/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["mariadbd", "--user=mysql", "--bind-address=0.0.0.0"]

# Analytics node: the DuckDB storage engine on top of the same MariaDB.
#
# Two variants:
#   analytics        the published release package (engine only)
#   analytics-pair   a locally built pair (ha_duckdb.so + duckdb_cdc.so) copied
#                    from build context, so the engine and CDC come from the
#                    same source tree and share one plugin API version
FROM base AS analytics

ARG MARIADB_VERSION=13.2.1
ARG DUCKDB_PLUGIN_PACKAGE_VERSION=1:13.2.1-2.0.1+maria~ubu2404

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      mariadb-plugin-duckdb="${DUCKDB_PLUGIN_PACKAGE_VERSION}" \
 && rm -rf /var/lib/apt/lists/*

# Locally built pair. The artifacts directory is mounted at build time; the
# build fails loudly when a file is missing instead of producing a half stand.
FROM base AS analytics-pair

# Engine plugin and CDC plugin are built from one tree, so they always agree on
# DUCKDB_PLUGIN_API_VERSION. Installing them together is the only supported way
# to test the CDC path.
COPY images/mariadb/duckdb-pair/ha_duckdb.so /usr/lib/mysql/plugin/ha_duckdb.so
COPY images/mariadb/duckdb-pair/duckdb_cdc.so /usr/lib/mysql/plugin/duckdb_cdc.so
COPY images/mariadb/duckdb-pair/duckdb.cnf /etc/mysql/mariadb.conf.d/50-duckdb.cnf
COPY images/mariadb/duckdb-pair/z90-duckdb-cdc.cnf /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf
RUN chmod 0644 /usr/lib/mysql/plugin/ha_duckdb.so /usr/lib/mysql/plugin/duckdb_cdc.so \
 && chown mysql:mysql /usr/lib/mysql/plugin/ha_duckdb.so /usr/lib/mysql/plugin/duckdb_cdc.so
