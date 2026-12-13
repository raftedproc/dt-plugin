# Sysbench client for the homelab stand (sysbench 1.0.20 from Ubuntu 24.04).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bc ca-certificates curl iproute2 jq mariadb-client procps python3 python3-pymysql \
      sysbench sysstat \
 && rm -rf /var/lib/apt/lists/*

CMD ["sleep", "infinity"]
