#!/bin/bash
set -euo pipefail
JOBS="${JOBS:-4}"
SERVER_VERSION="${SERVER_VERSION:-13.2.1}"
ENGINE_SRC="${ENGINE_SRC:-/src/engine}"
PLUGIN_SRC="${PLUGIN_SRC:-/src/plugin}"
OUT="${OUT:-/out}"

export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q build-essential git cmake patch pkg-config ca-certificates curl \
  libssl-dev libcurl4-openssl-dev zlib1g-dev file lsb-release

base="https://archive.mariadb.org/mariadb-${SERVER_VERSION}/repo/ubuntu"
cat > /etc/apt/sources.list.d/mariadb.sources <<REPO
X-Repolib-Name: MariaDB
Types: deb
URIs: ${base}
Suites: noble
Components: main
Trusted: yes
REPO
apt-get update -q
apt-get install -y -q libmariadb-dev

cd "$ENGINE_SRC"
./build.sh -t RelWithDebInfo -j "$JOBS" -c --build-dir /build/engine --sdk-prefix /build/sdk

cd "$PLUGIN_SRC"
./build.sh --sdk /build/sdk --mariadb-prefix /usr -t RelWithDebInfo --build-dir /build/cdc -j "$JOBS"

mkdir -p "$OUT"
cp /build/engine/ha_duckdb.so "$OUT/ha_duckdb.so"
cp /build/cdc/duckdb_cdc.so "$OUT/duckdb_cdc.so"
{
  echo "libmariadb-dev: $(dpkg-query -W -f='${Version}' libmariadb-dev)"
  echo "compiler: $(g++ --version | head -1)"
  echo "arch: $(uname -m)"
  echo "os: $(. /etc/os-release && echo "$PRETTY_NAME")"
  echo "cmake: $(cmake --version | head -1)"
} > "$OUT/toolchain.txt"
