ARG BASE_IMAGE=mariadb:11.4
FROM ${BASE_IMAGE}

COPY mariadb-plugin-duckdb-*.deb /tmp/packages/
COPY mariadb-plugin-duckdb-cdc-*.tar.gz /tmp/packages/

RUN set -eux; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      /tmp/packages/mariadb-plugin-duckdb-*.deb; \
    mkdir -p /tmp/cdc-extract; \
    tar -xzf /tmp/packages/mariadb-plugin-duckdb-cdc-*.tar.gz --strip-components=1 -C /tmp/cdc-extract; \
    install -m 0644 /tmp/cdc-extract/usr/local/mysql/lib/plugin/duckdb_cdc.so /usr/lib/mysql/plugin/duckdb_cdc.so; \
    install -d /usr/share/doc/mariadb-plugin-duckdb-cdc; \
    install -m 0644 /tmp/cdc-extract/usr/local/mysql/docs/mariadb-plugin-duckdb-cdc/duckdb-cdc-pair.txt \
      /usr/share/doc/mariadb-plugin-duckdb-cdc/duckdb-cdc-pair.txt; \
    install -m 0644 /tmp/cdc-extract/usr/local/mysql/etc/my.cnf.d/duckdb-cdc.cnf.example \
      /etc/mysql/mariadb.conf.d/duckdb-cdc.cnf.example; \
    printf '[mariadb]\nplugin-load-add=DUCKDB_CDC=duckdb_cdc.so\nduckdb-cdc-enabled=OFF\n' \
      > /etc/mysql/mariadb.conf.d/duckdb-cdc.cnf; \
    rm -rf /tmp/packages /tmp/cdc-extract /var/lib/apt/lists/*
