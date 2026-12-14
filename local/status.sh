#!/usr/bin/env bash
# Show the replica mode, the DuckDB engine and CDC status, ProxySQL routes
# and the CDC progress (state, applied position, lag).
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DOCKER_CONTEXT=$(printenv DOCKER_CONTEXT 2>/dev/null || true)

usage() {
  cat <<'EOF'
Usage: local/status.sh [--context NAME]

  Shows the replica mode, the DuckDB engine and CDC status, the ProxySQL
  routes and the CDC progress (state, applied position, lag).

  --context NAME  Use a Docker context, for example the homelab daemon.
  -h, --help      Show this help.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --context)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo '--context needs a name' >&2
        exit 2
      fi
      DOCKER_CONTEXT=$2
      shift
      ;;
    --context=*)
      DOCKER_CONTEXT=${1#--context=}
      if [ -z "$DOCKER_CONTEXT" ]; then
        echo '--context needs a name' >&2
        exit 2
      fi
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

cd "$DIR"
[ -f .env ] || { echo 'run local/up.sh first' >&2; exit 1; }
set -a; . ./.env; set +a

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

PAIR_DIR="$DIR/images/mariadb/duckdb-pair"
ARTIFACTS_DIR="$DIR/artifacts"
PLUGIN_DIR=/usr/lib/mysql/plugin

file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    openssl dgst -sha256 "$1" | awk '{print $NF}'
  fi
}

container_sha() {
  compose exec -T replica sha256sum "$1" 2>/dev/null | awk '{print $1}' || true
}

has_cdc_module() {
  compose exec -T replica test -f "$PLUGIN_DIR/duckdb_cdc.so" >/dev/null 2>&1
}

plugin_api() {
  printf '%s' "$1" | sed -n 's/.*;duckdb-api=//p'
}

echo '== containers'
compose ps || true
echo

REPLICA_ID=$(compose ps -q replica 2>/dev/null || true)
if [ -z "$REPLICA_ID" ]; then
  echo 'the replica container is not running: ./local/up.sh' >&2
  exit 1
fi

ENGINE_SHA=$(container_sha "$PLUGIN_DIR/ha_duckdb.so")
CDC_PRESENT=0
CDC_SHA=''
if has_cdc_module; then
  CDC_PRESENT=1
  CDC_SHA=$(container_sha "$PLUGIN_DIR/duckdb_cdc.so")
fi
PAIR_ENGINE_SHA=''
PAIR_CDC_SHA=''
if [ -f "$PAIR_DIR/ha_duckdb.so" ]; then
  PAIR_ENGINE_SHA=$(file_sha256 "$PAIR_DIR/ha_duckdb.so")
fi
if [ -f "$PAIR_DIR/duckdb_cdc.so" ]; then
  PAIR_CDC_SHA=$(file_sha256 "$PAIR_DIR/duckdb_cdc.so")
fi

echo '== replica mode'
if [ -n "$PAIR_ENGINE_SHA" ] && [ "$ENGINE_SHA" = "$PAIR_ENGINE_SHA" ]; then
  if [ -n "$PAIR_CDC_SHA" ] && [ "$CDC_SHA" = "$PAIR_CDC_SHA" ]; then
    echo '  pair: ha_duckdb.so and duckdb_cdc.so match local/images/mariadb/duckdb-pair'
  else
    echo '  pair engine, but duckdb_cdc.so does not match local/images/mariadb/duckdb-pair:'
    CDC_SHA_SHOW='<missing>'
    if [ -n "$CDC_SHA" ]; then CDC_SHA_SHOW=$CDC_SHA; fi
    PAIR_CDC_SHA_SHOW='<missing>'
    if [ -n "$PAIR_CDC_SHA" ]; then PAIR_CDC_SHA_SHOW=$PAIR_CDC_SHA; fi
    echo "    duckdb_cdc.so  container $CDC_SHA_SHOW  pair $PAIR_CDC_SHA_SHOW"
  fi
elif [ "$CDC_PRESENT" -eq 1 ] && [ -z "$PAIR_ENGINE_SHA" ]; then
  echo '  unknown: the container has duckdb_cdc.so, but there is no local pair build to compare'
elif [ "$CDC_PRESENT" -eq 1 ]; then
  echo '  analytics: release DuckDB engine package, with a CDC module in the container'
  if [ -n "$PAIR_CDC_SHA" ] && [ "$CDC_SHA" != "$PAIR_CDC_SHA" ]; then
    echo '  note: that duckdb_cdc.so is not from the pair build (local/artifacts copy)'
  fi
else
  echo '  analytics: release DuckDB engine package, no CDC module in the container'
  if [ -n "$PAIR_ENGINE_SHA" ] && [ -n "$PAIR_CDC_SHA" ]; then
    echo "  note: the pair is built on this host ($PAIR_DIR);"
    echo '        ./local/up.sh --pair switches the stand to it'
  fi
fi
for artifact in "$ARTIFACTS_DIR"/*.so; do
  [ -e "$artifact" ] || continue
  echo "  warning: $artifact is copied over the image plugins at container start"
done
echo

echo '== replica plugins'
PLUGINS=$(compose exec -T replica mariadb -N -B -e \
  "SELECT PLUGIN_NAME, PLUGIN_STATUS, PLUGIN_VERSION FROM information_schema.PLUGINS WHERE PLUGIN_NAME LIKE 'DUCKDB%'" 2>/dev/null || true)
ENGINE_STATUS=''
ENGINE_VERSION=''
CDC_STATUS=''
CDC_VERSION=''
while IFS=$(printf '\t') read -r name status version; do
  if [ -z "$name" ]; then
    continue
  fi
  case "$name" in
    DUCKDB) ENGINE_STATUS=$status; ENGINE_VERSION=$version ;;
    DUCKDB_CDC) CDC_STATUS=$status; CDC_VERSION=$version ;;
  esac
done <<< "$PLUGINS"

if [ -n "$ENGINE_STATUS" ]; then
  printf '  engine  %-8s %s\n' "$ENGINE_STATUS" "$ENGINE_VERSION"
else
  echo '  engine  MISSING (information_schema.PLUGINS has no DUCKDB row:'
  echo '          check the plugin directory, libatomic1 and the server log)'
fi
if [ -n "$CDC_STATUS" ]; then
  printf '  CDC     %-8s %s\n' "$CDC_STATUS" "$CDC_VERSION"
elif [ "$CDC_PRESENT" -eq 1 ]; then
  echo '  CDC     NOT LOADED (duckdb_cdc.so is in the container, no DUCKDB_CDC plugin)'
else
  echo '  CDC     absent (engine-only image, no duckdb_cdc.so)'
fi

ENGINE_API=$(plugin_api "$ENGINE_VERSION")
CDC_API=$(plugin_api "$CDC_VERSION")
if [ -n "$ENGINE_API" ]; then
  echo "  plugin API: $ENGINE_API"
fi
if [ -n "$ENGINE_API" ] && [ -n "$CDC_API" ] && [ "$ENGINE_API" != "$CDC_API" ]; then
  echo "  warning: plugin API mismatch: engine $ENGINE_API, CDC $CDC_API" >&2
  echo '           the two modules come from different builds; rebuild the pair' >&2
fi
if [ "$CDC_PRESENT" -eq 1 ] && [ -z "$CDC_STATUS" ]; then
  echo '  warning: duckdb_cdc.so is installed but the module is not loaded:' >&2
  echo '           check plugin-load-add in /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf,' >&2
  echo '           the server log (docker compose logs replica) and the plugin API.' >&2
  echo '           A module built for another API is rejected at load time.' >&2
fi
if [ -n "$CDC_STATUS" ] && [ "$CDC_STATUS" != ACTIVE ]; then
  echo "  warning: DUCKDB_CDC is $CDC_STATUS, expected ACTIVE" >&2
fi
echo

echo '== CDC state'
if [ -z "$CDC_STATUS" ]; then
  echo '  not loaded, nothing to apply (engine-only stand or module not configured yet)'
else
  CDC_ROWS=$(compose exec -T replica mariadb -N -B -e \
    "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'" 2>/dev/null || true)
  print_cdc() {
    local name=$1 value
    value=$(printf '%s\n' "$CDC_ROWS" | awk -v n="$name" '$1 == n { sub(/^[^ \t]+[ \t]+/, ""); print; exit }')
    if [ -n "$value" ]; then
      printf '  %-32s %s\n' "$name" "$value"
    else
      printf '  %-32s %s\n' "$name" '<unset>'
    fi
  }
  print_cdc Duckdb_cdc_state
  print_cdc Duckdb_cdc_source_connected
  print_cdc Duckdb_cdc_applied
  print_cdc Duckdb_cdc_received
  print_cdc Duckdb_cdc_pending_records
  print_cdc Duckdb_cdc_apply_lag_seconds
  print_cdc Duckdb_cdc_error
  ENABLED=$(compose exec -T replica mariadb -N -B -e \
    "SELECT @@global.duckdb_cdc_enabled" 2>/dev/null || true)
  if [ -n "$ENABLED" ]; then
    echo "  duckdb_cdc_enabled               $ENABLED"
  fi
fi
echo

echo '== source'
compose exec -T source mariadb -N -e \
  "SELECT @@version, @@log_bin, @@binlog_format, @@binlog_row_image, @@binlog_checksum, @@have_ssl;" 2>/dev/null || true
echo

echo '== replica basics'
compose exec -T replica mariadb -N -e \
  "SELECT @@version, @@have_ssl; SELECT ENGINE, SUPPORT FROM information_schema.ENGINES WHERE ENGINE='DuckDB';" 2>/dev/null || true
echo

echo '== proxysql'
compose exec -T proxysql proxysql --version 2>/dev/null | head -1 || true
compose exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" proxysql \
  mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin -N -e \
  "SELECT hostgroup_id, hostname, port, status FROM runtime_mysql_servers;" 2>/dev/null || true
echo '== query rules'
compose exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" proxysql \
  mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin -N -e \
  "SELECT rule_id, match_pattern, destination_hostgroup FROM runtime_mysql_query_rules;" 2>/dev/null || true
