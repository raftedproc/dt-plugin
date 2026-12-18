#!/usr/bin/env bash
# Build and start the homelab stand, render configuration and secrets.
#
# The replica has two modes, stored in REPLICA_TARGET (local/.env):
#   analytics       the release DuckDB engine package: engine only, no CDC
#   analytics-pair  a locally built ha_duckdb.so + duckdb_cdc.so from one tree
# --pair and --analytics switch the mode; see "Режим пары" in local/README.md.
#
# The stand identity is COMPOSE_PROJECT_NAME (default cdc-bench). It names the
# containers, the network and the data volumes, and up.sh refuses to take over
# a project that was created from another clone: two clones sharing one project
# share containers and volumes, and "down --volumes" from either hits both.
# A second clone on the same daemon has to run with its own name (--name).
#
# Bind-mount sources are resolved by the Docker daemon, not by this host (the
# build context is the opposite: the CLI sends it). STAND_ROOT is local/ as the
# daemon sees it; with --context it is required, and it is verified through a
# probe file before anything starts.
set -euo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$DIR/.." && pwd)
NO_BUILD=0
MODE_REQUEST=''
RESET_STATS=0
FORCE=0
NAME_REQUEST=''
DOCKER_CONTEXT=$(printenv DOCKER_CONTEXT 2>/dev/null || true)
STAND_ROOT_REQUEST=${STAND_ROOT:-}
PAIR_DIR="$DIR/images/mariadb/duckdb-pair"
PLUGIN_DIR=/usr/lib/mysql/plugin
ENV_FILE="$DIR/.env"
SECRETS_FILE="$DIR/secrets.yml"

usage() {
  cat <<'EOF'
Usage: local/up.sh [--pair | --analytics] [--no-build] [--reset-stats]
                   [--force] [--name PROJECT] [--context NAME]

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
  --force       Adopt a compose project that was created from another clone.
                Without it up.sh refuses (see COMPOSE_PROJECT_NAME below).
  --name PROJECT
                Stand name (lowercase letters, digits, '-' and '_'), same as
                COMPOSE_PROJECT_NAME=PROJECT. The name
                decides the container names, the network and the volume names;
                it is saved in local/.env so later scripts find the stand.
  --context NAME
                Use a Docker context, for example the homelab daemon. Bind
                mounts are resolved on that daemon, so STAND_ROOT=/path there
                is required; see local/README.md for the remote-daemon setup.
  -h, --help    Show this help.

The selected mode is written to local/.env as REPLICA_TARGET, which docker
compose also reads, so later runs keep the mode until it is switched.

local/.env is written atomically, validated on every start (all passwords are
present, not the REPLACE_ME placeholders of .env.example, long enough and
renderer-safe) and migrated: missing keys are added
without touching the existing passwords. Both init SQL files run CREATE USER
IF NOT EXISTS plus ALTER USER, so an existing account follows a changed .env.

A plain run is idempotent for ProxySQL: the container is restarted only when a
backend container was recreated, and the runtime configuration is reapplied
after every restart and whenever local/.env or local/config/proxysql* changed.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --pair) MODE_REQUEST=pair ;;
    --analytics|--engine-only) MODE_REQUEST=analytics ;;
    --no-build) NO_BUILD=1 ;;
    --reset-stats) RESET_STATS=1 ;;
    --force) FORCE=1 ;;
    --name)
      shift
      if [ -z "${1:-}" ]; then echo '--name needs a project name' >&2; exit 2; fi
      NAME_REQUEST=$1
      ;;
    --name=*)
      NAME_REQUEST=${1#--name=}
      if [ -z "$NAME_REQUEST" ]; then echo '--name needs a project name' >&2; exit 2; fi
      ;;
    --context)
      shift
      if [ -z "${1:-}" ]; then echo '--context needs a name' >&2; exit 2; fi
      DOCKER_CONTEXT=$1
      ;;
    --context=*)
      DOCKER_CONTEXT=${1#--context=}
      if [ -z "$DOCKER_CONTEXT" ]; then echo '--context needs a name' >&2; exit 2; fi
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
if [ -n "$DOCKER_CONTEXT" ]; then
  export DOCKER_CONTEXT
fi

command -v openssl >/dev/null || { echo 'openssl is required' >&2; exit 1; }
command -v docker >/dev/null || { echo 'docker is required' >&2; exit 1; }

STAND_DIR=$DIR
# shellcheck source=lib.sh
. "$DIR/lib.sh"
stand_trap_install

# Plain functions instead of docker/compose arrays: no array expansion, so the
# script stays bash 3.2 compatible and quote-safe.
cd "$DIR"
dk() {
  if [ -n "$DOCKER_CONTEXT" ]; then
    docker --context "$DOCKER_CONTEXT" "$@"
  else
    docker "$@"
  fi
}
compose() {
  dk compose -f compose.yaml "$@"
}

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

# Atomic update of one key in local/.env (temporary file plus rename).
set_env_value() {
  local key=$1 value=$2 tmp
  stand_tmp "$DIR" .env
  tmp=$STAND_TMP_FILE
  if grep -q "^$key=" "$ENV_FILE"; then
    sed "s|^$key=.*|$key=$value|" "$ENV_FILE" > "$tmp"
  else
    cat "$ENV_FILE" > "$tmp"
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  chmod 600 "$tmp"
  mv "$tmp" "$ENV_FILE"
  stand_tmp_done "$tmp"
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

# Bind-mount sources, as paths relative to STAND_ROOT. The probe file inside
# runtime/ tells whether the daemon sees this clone and not another copy.
BIND_FILES=(
  compose.yaml
  runtime/config/99-local-source.cnf
  runtime/config/99-local-replica.cnf
  runtime/init/source.sql
  runtime/init/replica.sql
  runtime/proxysql/proxysql.cnf
  runtime/proxysql/apply.sql
  runtime/proxysql/health.cnf
  runtime/tls/ca.pem
  runtime/tls/server-cert.pem
  runtime/tls/server-key.pem
  config/proxysql-healthcheck.sh
)
BIND_DIRS=(
  runtime/client-work
  artifacts
  runtime/tls
)

# --context is only special when it selects a daemon other than the current
# one: the usual run (no context, or the same context as "docker context show")
# still uses this machine's file system.
foreign_context() {
  local current
  [ -n "$DOCKER_CONTEXT" ] || return 1
  current=$(dk context show 2>/dev/null || true)
  [ -n "$current" ] || return 0
  [ "$current" != "$DOCKER_CONTEXT" ]
}

# Where local/ lives for the daemon. With --context the daemon's file system is
# what counts, so a guessed path would mount empty directories instead of the
# rendered configuration; make the operator spell it out.
resolve_stand_root() {
  local input=$STAND_ROOT_REQUEST
  STAND_ROOT_EXPLICIT=0
  if [ -z "$input" ]; then
    # local/.env may carry the path too (it is read by compose as well), so an
    # operator does not have to repeat STAND_ROOT on every --context run.
    input=$(stand_env_value STAND_ROOT)
  fi
  if [ -n "$input" ]; then
    STAND_ROOT_EXPLICIT=1
  fi
  if [ -z "$input" ]; then
    if foreign_context; then
      cat >&2 <<'EOF'
--context selects another Docker daemon. The build context is sent to it, but
bind mounts are resolved on its file system, so this clone's local/ directory
has to exist there. Point STAND_ROOT at it explicitly:

  STAND_ROOT=/path/on/that/host/cdc-bench-infra/local ./local/up.sh --context homelab

or put the same line into local/.env.

The usual setup needs no --context: run ./local/up.sh from the clone that lives
on the target host. See local/README.md for the remote-daemon setup.
EOF
      exit 2
    fi
    STAND_ROOT=$(cd "$DIR" && pwd -P)
    return 0
  fi
  case "$input" in
    /*) STAND_ROOT=$input ;;
    *)
      if foreign_context; then
        echo "STAND_ROOT must be an absolute path on the Docker daemon (got '$input')" >&2
        exit 2
      fi
      STAND_ROOT=$(cd "$DIR/$input" 2>/dev/null && pwd -P) || {
        echo "STAND_ROOT=$input does not exist under $DIR" >&2
        exit 2
      }
      ;;
  esac
}
resolve_stand_root

# The project name is the stand identity. --name wins over the environment, the
# environment wins over local/.env, and the stored name is what later scripts
# use, so a name given once is remembered.
if [ -n "$NAME_REQUEST" ]; then
  COMPOSE_PROJECT_NAME=$NAME_REQUEST
  export COMPOSE_PROJECT_NAME
fi
PROJECT_EXPLICIT=0
if [ -n "${COMPOSE_PROJECT_NAME:-}" ]; then
  PROJECT_EXPLICIT=1
fi
PROJECT=$(stand_project_name)
COMPOSE_PROJECT_NAME=$PROJECT
export COMPOSE_PROJECT_NAME
stand_lock "$PROJECT" up.sh

# --- local/.env: atomic generation, migration and validation ---------------
ENV_CHANGED=0

env_ensure_key() {
  local file=$1 key=$2 default=$3 value
  value=$(sed -n "s|^${key}=||p" "$file" 2>/dev/null | head -1)
  if [ -n "$value" ]; then
    return 0
  fi
  if [ "$default" = RANDOM ]; then
    default=$(openssl rand -hex 16)
  fi
  printf '%s=%s\n' "$key" "$default" >> "$file"
  echo "local/.env: added $key" >&2
  ENV_CHANGED=1
}

env_require_key() {
  local file=$1 key=$2 kind=$3 value
  value=$(sed -n "s|^${key}=||p" "$file" 2>/dev/null | head -1)
  if [ -z "$value" ]; then
    echo "local/.env: $key is empty; delete the line and re-run ./local/up.sh to regenerate it" >&2
    exit 1
  fi
  case "$kind" in
    password)
      case "$value" in
        *REPLACE_ME*)
          echo "local/.env: $key still holds the REPLACE_ME placeholder from .env.example;" >&2
          echo "           delete the line and re-run ./local/up.sh to generate a password" >&2
          exit 1
          ;;
      esac
      if [ "${#value}" -lt 8 ]; then
        echo "local/.env: $key is shorter than 8 characters" >&2
        exit 1
      fi
      case "$value" in
        *[!A-Za-z0-9._+~-]*)
          echo "local/.env: $key contains characters the SQL/ProxySQL renderer cannot handle" >&2
          echo "           (allowed: letters, digits, . _ + ~ -)" >&2
          exit 1
          ;;
      esac
      ;;
    version)
      case "$value" in
        *[!A-Za-z0-9.:+~_=-]*)
          echo "local/.env: $key contains unexpected characters" >&2
          exit 1
          ;;
      esac
      ;;
  esac
}

env_check_duplicates() {
  local file=$1 key count
  for key in MARIADB_VERSION MARIADB_PACKAGE_VERSION DUCKDB_PLUGIN_PACKAGE_VERSION \
             BENCH_PASSWORD CDC_PASSWORD MONITOR_PASSWORD PROXYSQL_ADMIN_PASSWORD; do
    count=$(grep -c "^${key}=" "$file" 2>/dev/null || true)
    if [ "${count:-0}" -gt 1 ]; then
      echo "local/.env: $key appears $count times; keep one line" >&2
      exit 1
    fi
  done
}

prepare_env() {
  local tmp key
  stand_tmp "$DIR" .env
  tmp=$STAND_TMP_FILE
  if [ -f "$ENV_FILE" ]; then
    cp "$ENV_FILE" "$tmp"
  else
    : > "$tmp"
  fi
  chmod 600 "$tmp"
  env_ensure_key "$tmp" MARIADB_VERSION 13.2.1
  env_ensure_key "$tmp" MARIADB_PACKAGE_VERSION '1:13.2.1+maria~ubu2404'
  env_ensure_key "$tmp" DUCKDB_PLUGIN_PACKAGE_VERSION '1:13.2.1-2.0.1+maria~ubu2404'
  env_ensure_key "$tmp" BENCH_PASSWORD RANDOM
  env_ensure_key "$tmp" CDC_PASSWORD RANDOM
  env_ensure_key "$tmp" MONITOR_PASSWORD RANDOM
  env_ensure_key "$tmp" PROXYSQL_ADMIN_PASSWORD RANDOM
  env_ensure_key "$tmp" LOCAL_BIND_ADDR 127.0.0.1
  env_check_duplicates "$tmp"
  for key in MARIADB_VERSION MARIADB_PACKAGE_VERSION DUCKDB_PLUGIN_PACKAGE_VERSION; do
    env_require_key "$tmp" "$key" version
  done
  for key in BENCH_PASSWORD CDC_PASSWORD MONITOR_PASSWORD PROXYSQL_ADMIN_PASSWORD; do
    env_require_key "$tmp" "$key" password
  done
  if [ "$ENV_CHANGED" -eq 0 ] && [ -f "$ENV_FILE" ] && cmp -s "$tmp" "$ENV_FILE"; then
    stand_tmp_done "$tmp"
    rm -f "$tmp"
    chmod 600 "$ENV_FILE" 2>/dev/null || true
    return 0
  fi
  mv "$tmp" "$ENV_FILE"
  stand_tmp_done "$tmp"
  chmod 600 "$ENV_FILE"
  echo "wrote $ENV_FILE (mode 600)"
}
prepare_env

stored_project=$(stand_env_value COMPOSE_PROJECT_NAME)
# Remember a non-default name in local/.env (reset --full archives the file, so
# this is also what makes the stand findable after a reset). The default name
# needs no line: compose and the scripts already default to it.
if [ "$PROJECT_EXPLICIT" -eq 1 ] && [ "$PROJECT" != cdc-bench ] && [ "$stored_project" != "$PROJECT" ]; then
  stand_env_upsert COMPOSE_PROJECT_NAME "$PROJECT"
  echo "local/.env: COMPOSE_PROJECT_NAME=$PROJECT"
fi

# Defaults before local/.env: the file overrides them and may also carry
# REPLICA_TARGET, which docker compose reads on its own.
MARIADB_VERSION=13.2.1
MARIADB_PACKAGE_VERSION=1:13.2.1+maria~ubu2404
REPLICA_TARGET=''
set -a
# shellcheck source=/dev/null
. "$ENV_FILE"
set +a
# The environment decides these two, not a stray line in local/.env.
COMPOSE_PROJECT_NAME=$PROJECT
export COMPOSE_PROJECT_NAME
export STAND_ROOT

# An explicit STAND_ROOT is part of the stand configuration (the daemon path of
# this local/ directory), so keep it in local/.env: a later reset --full
# archives that file and the next run must not lose the path.
if [ "$STAND_ROOT_EXPLICIT" -eq 1 ] && [ "$(stand_env_value STAND_ROOT)" != "$STAND_ROOT" ]; then
  case "$STAND_ROOT" in
    *[[:space:]]*)
      stand_warn "STAND_ROOT contains whitespace; not saving it to local/.env (pass it in the environment instead)"
      ;;
    *)
      stand_env_upsert STAND_ROOT "$STAND_ROOT"
      echo "local/.env: STAND_ROOT=$STAND_ROOT"
      ;;
  esac
fi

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

# One project per daemon: another clone with the same name would share the
# containers and the volumes, so refuse before touching anything.
stand_assert_owner "$PROJECT" "$FORCE" "./local/up.sh"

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

mkdir -p runtime/config runtime/tls runtime/init runtime/proxysql runtime/client-work artifacts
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
render config/proxysql-health.cnf.tmpl runtime/proxysql/health.cnf

# The probe proves that STAND_ROOT on the daemon is this clone: a path that
# exists but belongs to another copy of the repository would otherwise mount
# that copy's configuration and passwords.
STAND_PROBE=$(openssl rand -hex 16)
printf '%s\n' "$STAND_PROBE" > runtime/.stand-probe
chmod 600 runtime/.stand-probe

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

# Bind sources on the machine that really mounts them. A local run can check
# them directly; with --context only the daemon can answer, through a container
# that has the same path mounted.
check_bind_sources_local() {
  local f missing=0
  for f in "${BIND_FILES[@]}"; do
    if [ ! -f "$STAND_ROOT/$f" ]; then
      echo "missing bind-mount source: $STAND_ROOT/$f" >&2
      missing=1
    fi
  done
  for f in "${BIND_DIRS[@]}"; do
    if [ ! -d "$STAND_ROOT/$f" ]; then
      echo "missing bind-mount directory: $STAND_ROOT/$f" >&2
      missing=1
    fi
  done
  probe=$(cat "$STAND_ROOT/runtime/.stand-probe" 2>/dev/null || true)
  if [ "$probe" != "$STAND_PROBE" ]; then
    echo "STAND_ROOT=$STAND_ROOT is not this clone: runtime/.stand-probe differs" >&2
    missing=1
  fi
  [ "$missing" -eq 0 ]
}

check_bind_sources_remote() {
  local image=$1 args
  if ! dk image inspect "$image" >/dev/null 2>&1; then
    echo "image $image is not on the Docker daemon: run ./local/up.sh without --no-build" >&2
    return 1
  fi
  args=("${BIND_FILES[@]}")
  for f in "${BIND_DIRS[@]}"; do
    args+=("d:$f")
  done
  # shellcheck disable=SC2016  # the code runs in the container, not here
  dk run --rm --network none --entrypoint /bin/sh \
    -e "STAND_PROBE=$STAND_PROBE" \
    -v "$STAND_ROOT:/stand:ro" "$image" -c '
      probe=${STAND_PROBE:-}
      got=$(cat /stand/runtime/.stand-probe 2>/dev/null || true)
      if [ -z "$probe" ] || [ "$got" != "$probe" ]; then
        echo "STAND_ROOT is not this clone on the Docker daemon: runtime/.stand-probe differs or is missing" >&2
        exit 1
      fi
      rc=0
      for f in "$@"; do
        case "$f" in
          d:*)
            if [ ! -d "/stand/${f#d:}" ]; then
              echo "missing on the Docker daemon: /stand/${f#d:}" >&2
              rc=1
            fi
            ;;
          *)
            if [ ! -f "/stand/$f" ]; then
              echo "missing on the Docker daemon: /stand/$f" >&2
              rc=1
            fi
            ;;
        esac
      done
      exit "$rc"
    ' sh "${args[@]}"
}

if foreign_context; then
  check_bind_sources_remote "$REPLICA_IMAGE" || exit 1
else
  check_bind_sources_local || exit 1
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

# Wait for the readiness probe, not for "the process answers": the healthcheck
# is the same authenticated read that docker health uses, so a stand whose
# grants, catalog or DuckDB plugin is broken fails here instead of looking up.
wait_healthy() {
  local service=$1 id status i
  for i in $(seq 1 150); do
    id=$(container_id "$service")
    if [ -n "$id" ]; then
      status=$(dk inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id" 2>/dev/null || true)
      case "$status" in
        healthy) return 0 ;;
        none)
          echo "$service has no healthcheck: the image predates the readiness probe" >&2
          echo 'rebuild it with ./local/up.sh (without --no-build)' >&2
          return 1
          ;;
      esac
    fi
    sleep 2
  done
  echo "$service did not become healthy" >&2
  compose logs --tail 50 "$service" >&2 || true
  return 1
}
wait_healthy source
wait_healthy replica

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
PROXY_STATE_FILE="$DIR/runtime/proxysql/.applied"
PROXY_RESTARTED=0
if [ -n "$PROXY_ID_BEFORE" ] && [ "$PROXY_ID" = "$PROXY_ID_BEFORE" ] &&
   { [ "$SOURCE_ID" != "$SOURCE_ID_BEFORE" ] || [ "$REPLICA_ID" != "$REPLICA_ID_BEFORE" ]; }; then
  echo 'restarting proxysql: a backend container was recreated'
  compose restart proxysql >/dev/null
  PROXY_RESTARTED=1
  PROXY_ID=$(container_id proxysql)
  # A restart keeps the container id but drops the runtime state. Drop the
  # record of the last successful apply as well: if the apply below fails, the
  # next run has to see an invalidated state instead of a stale "applied".
  rm -f "$PROXY_STATE_FILE"
fi

echo 'applying the idempotent init SQL'
compose exec -T source mariadb < runtime/init/source.sql
compose exec -T replica mariadb < runtime/init/replica.sql

# secrets.yml is a derivative of local/.env, and the init SQL above has just
# brought the database accounts in line with it. Write it before the routing
# gate: a failing gate must not leave Ansible with the previous passwords.
write_secrets() {
  local tmp
  stand_tmp "$DIR" .secrets.yml
  tmp=$STAND_TMP_FILE
  umask 077
  {
    echo "bench_password: \"$BENCH_PASSWORD\""
    echo "cdc_password: \"$CDC_PASSWORD\""
    echo "monitor_password: \"$MONITOR_PASSWORD\""
    echo "proxy_admin_password: \"$PROXYSQL_ADMIN_PASSWORD\""
  } > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$SECRETS_FILE"
  stand_tmp_done "$tmp"
  chmod 600 "$SECRETS_FILE"
}
write_secrets

wait_for_proxysql() {
  local i
  for i in $(seq 1 60); do
    if compose exec -T proxysql \
         mariadb --defaults-extra-file=/etc/proxysql-health.cnf --connect-timeout=2 \
         -N -B -e 'SELECT 1' >/dev/null 2>&1; then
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
# benchmark. Reapply it only when the rendered configuration changed, when the
# ProxySQL container is new, or when it was restarted in this run: a restart
# keeps the container id but drops the runtime state, so the saved sha/id pair
# alone cannot prove that the SQL is still applied. The restart above removes
# the state file for exactly that reason.
proxy_fingerprint() {
  { cat runtime/proxysql/proxysql.cnf; printf '\n'; cat runtime/proxysql/apply.sql; } | stream_sha256
}
PROXY_SHA=$(proxy_fingerprint)
PROXY_APPLIED_SHA=''
PROXY_APPLIED_ID=''
if [ -f "$PROXY_STATE_FILE" ]; then
  read -r PROXY_APPLIED_SHA PROXY_APPLIED_ID < "$PROXY_STATE_FILE" || true
fi
if [ "$PROXY_RESTARTED" -eq 0 ] &&
   [ "$PROXY_SHA" = "$PROXY_APPLIED_SHA" ] && [ "$PROXY_ID" = "$PROXY_APPLIED_ID" ]; then
  echo 'ProxySQL runtime configuration is unchanged, not reapplied'
else
  echo 'applying the ProxySQL runtime configuration'
  compose exec -T proxysql \
    mariadb --defaults-extra-file=/etc/proxysql-health.cnf -N -B < runtime/proxysql/apply.sql
  umask 077
  printf '%s %s\n' "$PROXY_SHA" "$PROXY_ID" > "$PROXY_STATE_FILE"
fi

# The routing probe needs both backends ONLINE (the monitor user exists only
# after the init SQL above), otherwise a client query can be shed.
wait_proxy_backends() {
  local i online
  for i in $(seq 1 30); do
    online=$(compose exec -T proxysql \
      mariadb --defaults-extra-file=/etc/proxysql-health.cnf -N -B \
      -e "SELECT COUNT(*) FROM runtime_mysql_servers WHERE status='ONLINE'" 2>/dev/null || true)
    if [ "$online" = 2 ]; then
      return 0
    fi
    sleep 2
  done
  echo 'the ProxySQL backends did not become ONLINE (expected 2)' >&2
  compose exec -T proxysql mariadb --defaults-extra-file=/etc/proxysql-health.cnf -N -B \
    -e 'SELECT hostgroup_id, hostname, status FROM runtime_mysql_servers' >&2 || true
  return 1
}
wait_proxy_backends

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

echo
echo 'local stand is up:'
echo "  project: $PROJECT   (bind root on the Docker daemon: $STAND_ROOT)"
echo "  OLTP MariaDB 13.2.1     127.0.0.1:13306  (container $PROJECT-source)"
echo "  DuckDB MariaDB 13.2.1   127.0.0.1:13307  (container $PROJECT-replica)"
echo "  ProxySQL 3.0.13         127.0.0.1:16033  admin 16032 (user admin, password PROXYSQL_ADMIN_PASSWORD from local/.env)"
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
if [ "$PROJECT" != cdc-bench ]; then
  echo "note: this stand is project '$PROJECT'; ansible/inventories/local and bench/"
  echo '      address the default cdc-bench-* containers.'
  echo
fi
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
