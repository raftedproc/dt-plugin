#!/usr/bin/env bash
# Build and start the homelab stand, render configuration and secrets.
#
# The replica has two modes, stored in REPLICA_TARGET (local/.env):
#   analytics       the release DuckDB engine package: engine only, no CDC
#   analytics-pair  a locally built ha_duckdb.so + duckdb_cdc.so from one tree
# --pair and --analytics switch the mode; see "Режим пары" in local/README.md.
set -euo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$DIR/.." && pwd)
NO_BUILD=0
MODE_REQUEST=''
RESET_STATS=0
DOCKER_CONTEXT=$(printenv DOCKER_CONTEXT 2>/dev/null || true)

usage() {
  cat <<'EOF'
Usage: local/up.sh [--pair | --analytics] [--no-build] [--reset-stats]
                   [--context NAME]

  --pair        Build and start the replica from the locally built engine and
                CDC pair in local/images/mariadb/duckdb-pair, so both modules
                come from one source tree and share one plugin API version.
                Requires ha_duckdb.so, duckdb_cdc.so, duckdb.cnf and
                z90-duckdb-cdc.cnf in that directory.
  --analytics   Use the release DuckDB engine package (engine only, no CDC).
  --no-build    Do not rebuild images; only (re)start and reconfigure.
  --reset-stats Also clear the ProxySQL query digest before the routing check.
                Without it a plain run keeps the statistics that a benchmark
                has already collected.
  --context NAME
                Use a Docker context, for example the homelab daemon.
  -h, --help    Show this help.

The selected mode is written to local/.env as REPLICA_TARGET, which docker
compose also reads, so later runs keep the mode until it is switched.

A plain run is idempotent for ProxySQL: the container is restarted only when a
backend container was recreated, and the runtime configuration is reapplied
only when local/.env or local/config/proxysql* changed.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --pair) MODE_REQUEST=pair ;;
    --analytics|--engine-only) MODE_REQUEST=analytics ;;
    --no-build) NO_BUILD=1 ;;
    --reset-stats) RESET_STATS=1 ;;
    --context)
      shift
      if [ -z "$1" ]; then echo '--context needs a name' >&2; exit 2; fi
      DOCKER_CONTEXT=$1
      export DOCKER_CONTEXT
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

command -v openssl >/dev/null || { echo 'openssl is required' >&2; exit 1; }
command -v docker >/dev/null || { echo 'docker is required' >&2; exit 1; }

# Plain functions instead of docker/compose arrays: no array expansion, so the
# script stays bash 3.2 compatible and quote-safe.
dk() {
  if [ -n "$DOCKER_CONTEXT" ]; then
    docker --context "$DOCKER_CONTEXT" "$@"
  else
    docker "$@"
  fi
}

cd "$DIR"
compose() {
  dk compose -f compose.yaml "$@"
}

PAIR_DIR="$DIR/images/mariadb/duckdb-pair"
PLUGIN_DIR=/usr/lib/mysql/plugin

stream_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    openssl dgst -sha256 | awk '{print $NF}'
  fi
}

file_sha256() {
  stream_sha256 < "$1"
}

set_env_value() {
  local key=$1 value=$2 tmp
  tmp=$(mktemp "$DIR/.env.XXXXXX") || return 1
  if grep -q "^$key=" .env; then
    sed "s|^$key=.*|$key=$value|" .env > "$tmp"
  else
    cat .env > "$tmp"
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  chmod 600 "$tmp"
  mv "$tmp" .env
}

require_pair_files() {
  local missing=0 f
  for f in ha_duckdb.so duckdb_cdc.so duckdb.cnf z90-duckdb-cdc.cnf; do
    if [ -f "$PAIR_DIR/$f" ]; then
      continue
    fi
    echo "missing pair artifact: $PAIR_DIR/$f" >&2
    missing=1
  done
  if [ "$missing" -eq 0 ]; then
    return 0
  fi
  cat >&2 <<'EOF'

--pair installs two modules built from one source tree plus their configs.
Build them and copy all four files into local/images/mariadb/duckdb-pair:

  cd <duckdb-engine checkout>              # branch cdc-apply-speed
  git submodule update --init
  ./build.sh -t RelWithDebInfo -c          # build/ha_duckdb.so, build-cdc/duckdb_cdc.so

  cp build/ha_duckdb.so         <repo>/local/images/mariadb/duckdb-pair/ha_duckdb.so
  cp build-cdc/duckdb_cdc.so    <repo>/local/images/mariadb/duckdb-pair/duckdb_cdc.so
  cp duckdb.cnf                 <repo>/local/images/mariadb/duckdb-pair/duckdb.cnf
  cp cdc/duckdb-cdc.cnf.example <repo>/local/images/mariadb/duckdb-pair/z90-duckdb-cdc.cnf

z90-duckdb-cdc.cnf must keep at least the named module load (the rest is
rendered by ansible/roles/cdc_plugin on local.yml):

  [mariadbd]
  plugin-maturity=gamma
  plugin-load-add=DUCKDB_CDC=duckdb_cdc.so
  duckdb-cdc-enabled=OFF

Both modules must be built against MariaDB 13.2.1 and report the same
";duckdb-api=N" version tag. Details: local/README.md, section "Режим пары".

The release engine mode does not need the pair: drop --pair from the command
line (or run ./local/up.sh --analytics if local/.env already stores
REPLICA_TARGET=analytics-pair). local/.env is not changed on this failure.
EOF
  exit 1
}

warn_artifact_overrides() {
  local artifact base
  for artifact in "$DIR"/artifacts/*.so; do
    [ -e "$artifact" ] || continue
    base=$(basename "$artifact")
    case "$base" in
      ha_duckdb.so|duckdb_cdc.so)
        if [ -f "$PAIR_DIR/$base" ] &&
           [ "$(file_sha256 "$artifact")" = "$(file_sha256 "$PAIR_DIR/$base")" ]; then
          continue
        fi
        echo "warning: $artifact replaces $base in the container at start," >&2
        echo '         so the replica will not run the pair that was just built' >&2
        ;;
      *)
        echo "warning: $artifact is copied into the plugin directory at container start" >&2
        ;;
    esac
  done
}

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

# Defaults before local/.env: the file overrides them and may also carry
# REPLICA_TARGET, which docker compose reads on its own.
MARIADB_VERSION=13.2.1
MARIADB_PACKAGE_VERSION=1:13.2.1+maria~ubu2404
REPLICA_TARGET=''
set -a; . ./.env; set +a

# The replica mode lives in REPLICA_TARGET: --pair/--analytics switch it, and
# without a flag the stored value wins, so a plain restart keeps the mode.
if [ -z "$REPLICA_TARGET" ]; then
  REPLICA_TARGET=analytics
fi
case "$REPLICA_TARGET" in
  analytics|analytics-pair) ;;
  *) echo "unsupported REPLICA_TARGET='$REPLICA_TARGET': use analytics or analytics-pair" >&2; exit 2 ;;
esac

STORED_TARGET=$REPLICA_TARGET
if [ -n "$MODE_REQUEST" ]; then
  if [ "$MODE_REQUEST" = pair ]; then
    REPLICA_TARGET=analytics-pair
  else
    REPLICA_TARGET=analytics
  fi
fi

PAIR=0
if [ "$REPLICA_TARGET" = analytics-pair ]; then
  PAIR=1
fi

# Validate the pair artifacts before REPLICA_TARGET is written to local/.env:
# a failed --pair must not leave the stand stuck in the pair mode for every
# later plain up.sh.
if [ "$PAIR" -eq 1 ]; then
  require_pair_files
fi

if [ -n "$MODE_REQUEST" ]; then
  if [ "$REPLICA_TARGET" != "$STORED_TARGET" ]; then
    set_env_value REPLICA_TARGET "$REPLICA_TARGET"
    echo "stand mode -> $REPLICA_TARGET (saved in local/.env)"
  else
    echo "stand mode: $REPLICA_TARGET"
  fi
else
  echo "stand mode: $REPLICA_TARGET (REPLICA_TARGET from local/.env)"
fi
export REPLICA_TARGET

REPLICA_IMAGE="cdc-bench/mariadb:$MARIADB_VERSION-duckdb"
PAIR_IMAGE="cdc-bench/mariadb:$MARIADB_VERSION-pair"

if [ "$PAIR" -eq 1 ]; then
  warn_artifact_overrides
fi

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
  sed -e "s|__BENCH_PASSWORD__|$BENCH_PASSWORD|g" \
      -e "s|__CDC_PASSWORD__|$CDC_PASSWORD|g" \
      -e "s|__MONITOR_PASSWORD__|$MONITOR_PASSWORD|g" \
      -e "s|__PROXYSQL_ADMIN_PASSWORD__|$PROXYSQL_ADMIN_PASSWORD|g" \
      "$1" > "$2"
  chmod 600 "$2"
}
render config/source-init.sql.tmpl runtime/init/source.sql
render config/replica-init.sql.tmpl runtime/init/replica.sql
render config/proxysql.cnf.tmpl runtime/proxysql/proxysql.cnf
render config/proxysql-apply.sql.tmpl runtime/proxysql/apply.sql

if [ "$NO_BUILD" -eq 0 ]; then
  if [ "$PAIR" -eq 1 ]; then
    echo 'building the MariaDB 13.2.1 base image and the client image'
    compose build source client
    echo "building the locally built engine + CDC pair ($PAIR_IMAGE)"
    dk build \
      -f images/mariadb/Dockerfile \
      --target analytics-pair \
      --build-arg "MARIADB_VERSION=$MARIADB_VERSION" \
      --build-arg "MARIADB_PACKAGE_VERSION=$MARIADB_PACKAGE_VERSION" \
      --label "cdc.bench.replica-mode=pair" \
      -t "$PAIR_IMAGE" \
      .
    # Compose starts the replica from its own tag; point that tag at the pair
    # build so a later plain "docker compose up" cannot fall back to analytics.
    dk tag "$PAIR_IMAGE" "$REPLICA_IMAGE"
  else
    echo 'building the MariaDB 13.2.1 / DuckDB images (this can take a few minutes)'
    compose build
  fi
fi
start_services() {
  if [ "$NO_BUILD" -eq 1 ]; then
    compose up -d --no-build "$@"
  else
    compose up -d "$@"
  fi
}
container_id() {
  compose ps -q "$1" 2>/dev/null | head -1 || true
}
# Container ids tell later whether a backend was recreated (ProxySQL caches
# the Docker DNS address of its backends) or whether ProxySQL itself is new.
PROXY_ID_BEFORE=$(container_id proxysql)
SOURCE_ID_BEFORE=$(container_id source)
REPLICA_ID_BEFORE=$(container_id replica)
start_services
if [ "$PAIR" -eq 1 ]; then
  # The plugin files live inside the image layer; recreate the replica so a
  # pair that was just built is really loaded, even if the tag did not move.
  start_services --force-recreate --no-deps replica
fi

wait_for() {
  local service=$1 i
  for i in $(seq 1 120); do
    if compose exec -T "$service" mariadb-admin ping --silent >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo "$service did not become ready" >&2
  compose logs --tail 50 "$service" >&2 || true
  return 1
}
wait_for source
wait_for replica

# ProxySQL caches the Docker DNS address of its backends, so a restart is only
# needed when a backend container was recreated. A restart drops every client
# connection, so it must not happen on every up.sh: that broke measurements.
SOURCE_ID=$(container_id source)
REPLICA_ID=$(container_id replica)
PROXY_ID=$(container_id proxysql)
if [ -z "$PROXY_ID" ]; then
  echo 'the proxysql container is not running' >&2
  compose logs --tail 50 proxysql >&2 || true
  exit 1
fi
if [ -n "$PROXY_ID_BEFORE" ] && [ "$PROXY_ID" = "$PROXY_ID_BEFORE" ] &&
   { [ "$SOURCE_ID" != "$SOURCE_ID_BEFORE" ] || [ "$REPLICA_ID" != "$REPLICA_ID_BEFORE" ]; }; then
  echo 'restarting proxysql: a backend container was recreated'
  compose restart proxysql >/dev/null
  PROXY_ID=$(container_id proxysql)
fi

echo 'applying the idempotent init SQL'
compose exec -T source mariadb < runtime/init/source.sql
compose exec -T replica mariadb < runtime/init/replica.sql

wait_for_proxysql() {
  local i
  for i in $(seq 1 60); do
    if compose exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" proxysql \
         mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin -N -B -e 'SELECT 1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo 'proxysql did not become ready' >&2
  compose logs --tail 50 proxysql >&2 || true
  return 1
}
wait_for_proxysql

# The admin SQL deletes and reinserts servers, users and rules and used to run
# on every start, which also cleared the digest counters of a running
# benchmark. Reapply it only when the rendered configuration changed or the
# ProxySQL container is new (the state file records both).
PROXY_STATE_FILE="$DIR/runtime/proxysql/.applied"
proxy_fingerprint() {
  { cat runtime/proxysql/proxysql.cnf; printf '\n'; cat runtime/proxysql/apply.sql; } | stream_sha256
}
PROXY_SHA=$(proxy_fingerprint)
PROXY_APPLIED_SHA=''
PROXY_APPLIED_ID=''
if [ -f "$PROXY_STATE_FILE" ]; then
  read -r PROXY_APPLIED_SHA PROXY_APPLIED_ID < "$PROXY_STATE_FILE" || true
fi
if [ "$PROXY_SHA" = "$PROXY_APPLIED_SHA" ] && [ "$PROXY_ID" = "$PROXY_APPLIED_ID" ]; then
  echo 'ProxySQL runtime configuration is unchanged, not reapplied'
else
  echo 'applying the ProxySQL runtime configuration'
  compose exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" proxysql \
    mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin < runtime/proxysql/apply.sql
  umask 077
  printf '%s %s\n' "$PROXY_SHA" "$PROXY_ID" > "$PROXY_STATE_FILE"
fi

echo
echo 'verifying the ProxySQL routes (report query -> hostgroup 30, OLTP -> 10)'
ROUTING_ARGS=''
if [ -n "$DOCKER_CONTEXT" ]; then
  ROUTING_ARGS="--context $DOCKER_CONTEXT"
fi
if [ "$RESET_STATS" -eq 1 ]; then
  ROUTING_ARGS="$ROUTING_ARGS --reset-stats"
fi
# shellcheck disable=SC2086  # a fixed set of space-free flags built just above
"$DIR/check-routing.sh" $ROUTING_ARGS

# The mode is not taken on trust: compare the modules the replica actually
# loads with the files that were built, so a stale image or an artifacts
# override cannot pass as the requested mode.
replica_plugin_sha() {
  compose exec -T replica sha256sum "$PLUGIN_DIR/$1" 2>/dev/null | awk '{print $1}'
}

replica_has_cdc_module() {
  compose exec -T replica test -f "$PLUGIN_DIR/duckdb_cdc.so" >/dev/null 2>&1
}

verify_replica_mode() {
  local engine_sha cdc_sha pair_engine pair_cdc
  cdc_sha=''
  engine_sha=$(replica_plugin_sha ha_duckdb.so || true)
  if [ -z "$engine_sha" ]; then
    echo "cannot read $PLUGIN_DIR/ha_duckdb.so in the replica" >&2
    return 1
  fi
  if replica_has_cdc_module; then
    cdc_sha=$(replica_plugin_sha duckdb_cdc.so || true)
  fi
  # Host-side pair modules: needed in both modes, because in the analytics mode
  # they tell a stale pair image from the release engine.
  pair_engine=''
  pair_cdc=''
  if [ -f "$PAIR_DIR/ha_duckdb.so" ]; then
    pair_engine=$(file_sha256 "$PAIR_DIR/ha_duckdb.so")
  fi
  if [ -f "$PAIR_DIR/duckdb_cdc.so" ]; then
    pair_cdc=$(file_sha256 "$PAIR_DIR/duckdb_cdc.so")
  fi
  if [ "$PAIR" -eq 1 ]; then
    if [ "$engine_sha" = "$pair_engine" ] && [ "$cdc_sha" = "$pair_cdc" ]; then
      MODE=pair
      return 0
    fi
    {
      echo 'the replica does not run the pair from local/images/mariadb/duckdb-pair:' >&2
      echo "  ha_duckdb.so   container $engine_sha  pair $pair_engine" >&2
      if [ -n "$cdc_sha" ]; then
        echo "  duckdb_cdc.so  container $cdc_sha  pair $pair_cdc" >&2
      else
        echo "  duckdb_cdc.so  container <absent>  pair $pair_cdc" >&2
      fi
      echo 'the container entrypoint copies every *.so from local/artifacts over the' >&2
      echo 'image plugins at start, and an older replica container may still hold' >&2
      echo 'other modules. Empty local/artifacts and re-run:' >&2
      echo '  ./local/up.sh --pair --no-build' >&2
    }
    return 1
  fi
  # analytics: the engine must come from the release package, not from the
  # local build. A duckdb_cdc.so in the plugin directory is fine here: that is
  # the documented local/artifacts path for the analytics mode.
  if [ -n "$pair_engine" ] && [ "$engine_sha" = "$pair_engine" ]; then
    {
      echo 'the replica runs the locally built engine, but the stand is set to analytics:' >&2
      echo "  ha_duckdb.so container $engine_sha  pair $pair_engine" >&2
      echo 'Switch to the pair with ./local/up.sh --pair, or rebuild the release' >&2
      echo 'image with ./local/up.sh (without --no-build).' >&2
      echo 'If local/artifacts contains ha_duckdb.so, remove it: the entrypoint' >&2
      echo 'copies it over the image plugin at container start.' >&2
    }
    return 1
  fi
  MODE=analytics
  return 0
}
MODE=''
verify_replica_mode

ENGINE_VERSION=$(compose exec -T replica mariadb -N -B -e \
  "SELECT PLUGIN_VERSION FROM information_schema.PLUGINS WHERE PLUGIN_NAME='DUCKDB'" 2>/dev/null | head -1 || true)
CDC_STATUS=$(compose exec -T replica mariadb -N -B -e \
  "SELECT PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME='DUCKDB_CDC'" 2>/dev/null | head -1 || true)

umask 077
{
  echo "bench_password: \"$BENCH_PASSWORD\""
  echo "cdc_password: \"$CDC_PASSWORD\""
  echo "monitor_password: \"$MONITOR_PASSWORD\""
  echo "proxy_admin_password: \"$PROXYSQL_ADMIN_PASSWORD\""
} > secrets.yml
chmod 600 secrets.yml

echo
echo 'local stand is up:'
echo '  OLTP MariaDB 13.2.1     127.0.0.1:13306  (container cdc-bench-source)'
echo '  DuckDB MariaDB 13.2.1   127.0.0.1:13307  (container cdc-bench-replica)'
echo '  ProxySQL 3.0.13         127.0.0.1:16033  admin 16032 (admin/admin from local/.env)'
echo
if [ "$MODE" = pair ]; then
  echo '  replica mode: pair — ha_duckdb.so and duckdb_cdc.so from one local build'
  echo "                ($PAIR_DIR)"
else
  echo '  replica mode: analytics — release DuckDB engine package'
fi
if [ -n "$ENGINE_VERSION" ]; then
  echo "  DuckDB engine: $ENGINE_VERSION"
else
  echo '  DuckDB engine: unknown (information_schema.PLUGINS has no DUCKDB row)'
fi
if [ "$MODE" = pair ]; then
  if [ -n "$CDC_STATUS" ]; then
    echo "  DUCKDB_CDC: $CDC_STATUS (runtime enable switch comes from local.yml)"
  else
    echo '  DUCKDB_CDC: baked into the image, not loaded yet (local.yml renders z90-duckdb-cdc.cnf)'
  fi
elif [ -n "$CDC_STATUS" ]; then
  echo "  DUCKDB_CDC: $CDC_STATUS (module from local/artifacts, enable switch comes from local.yml)"
fi
echo
echo 'next: provider the containers with the same roles as AWS:'
echo "  cd $ROOT && ansible-playbook -i ansible/inventories/local/hosts.yml ansible/playbooks/local.yml"
echo
if [ "$MODE" = pair ]; then
  echo 'note: the pair is in place but CDC is OFF until the cdc_plugin role enables it;'
  echo '      ./local/status.sh shows the modules, the plugin API and the CDC state.'
else
  echo 'note: the analytics image ships the release engine only; ./local/up.sh --pair'
  echo '      switches to the locally built engine + CDC pair.'
fi
