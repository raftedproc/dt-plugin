#!/usr/bin/env bash
set -euo pipefail
WORK=${1:?usage: build_mariadb_13_2.sh WORKDIR [PREFIX_DEST]}
DEST=${2:-}
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
if [ ! -d "$WORK/src" ]; then
  git clone --depth 1 --branch 13.2 --recurse-submodules --shallow-submodules https://github.com/MariaDB/server.git "$WORK/src"
fi
cat > "$WORK/inner.sh" <<'INNER'
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq build-essential cmake ninja-build bison libncurses-dev libssl-dev libpcre2-dev libaio-dev liburing-dev zlib1g-dev libxml2-dev libgnutls28-dev pkg-config libsystemd-dev libcurl4-openssl-dev libbz2-dev liblz4-dev libsnappy-dev libzstd-dev liblzma-dev git
git config --global --add safe.directory "*"
mkdir -p /work/bld && cd /work/bld
cmake -G Ninja ../src -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/work/prefix -DPLUGIN_COLUMNSTORE=NO -DPLUGIN_DUCKDB=NO -DPLUGIN_ROCKSDB=NO -DPLUGIN_MROONGA=NO -DPLUGIN_SPIDER=NO -DPLUGIN_CONNECT=NO -DPLUGIN_TOKUDB=NO -DPLUGIN_S3=NO -DWITH_WSREP=OFF -DWITH_UNIT_TESTS=OFF -DWITH_MARIABACKUP=ON
nice -n 10 ninja
ninja install
chmod -R a+rX /work/prefix
INNER
docker run --rm -v "$WORK":/work ubuntu:24.04 bash /work/inner.sh
git -C "$WORK/src" rev-parse HEAD
if [ -n "$DEST" ]; then
  cp -a "$WORK/prefix" "$DEST"
fi
