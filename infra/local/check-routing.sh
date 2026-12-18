#!/usr/bin/env bash
# Verify ProxySQL routing in both directions:
#   * the analytical report query goes to the replica (hostgroup 30);
#   * ordinary OLTP statements stay on the source (hostgroup 10), i.e. the
#     report rule does not catch more than it should.
# By default only digest rows touched by this run's probes are compared, so a
# running benchmark keeps its statistics; --reset-stats clears them first.
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DOCKER_CONTEXT=$(printenv DOCKER_CONTEXT 2>/dev/null || true)
RESET_STATS=0

usage() {
  cat <<'EOF'
Usage: local/check-routing.sh [--context NAME] [--reset-stats]

  Verifies that the analytical report query reaches hostgroup 30 (replica) and
  that ordinary OLTP statements stay in hostgroup 10 (source).

  --context NAME  Use a Docker context, for example the homelab daemon.
  --reset-stats   Clear stats_mysql_query_digest before the probes. Without it
                  the check only looks at digest rows that its own probes
                  touched, so a running benchmark keeps its statistics.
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
    --reset-stats)
      RESET_STATS=1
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

admin_sql() {
  compose exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" proxysql \
    mariadb --skip-ssl -h127.0.0.1 -P6032 -uadmin -N -B -e "$1"
}

client_sql() {
  compose exec -T -e MYSQL_PWD="$BENCH_PASSWORD" client \
    mariadb --skip-ssl -hproxysql -P6033 -uapp -Dcdc_bench -N -B -e "$1"
}

if ! admin_sql 'SELECT 1' >/dev/null 2>&1; then
  echo 'the ProxySQL admin interface (127.0.0.1:6032) is not answering: ./local/up.sh' >&2
  exit 1
fi

if [ "$RESET_STATS" -eq 1 ]; then
  if ! admin_sql 'DELETE FROM stats_mysql_query_digest' >/dev/null 2>&1; then
    echo 'warning: cannot reset stats_mysql_query_digest; stale rows may confuse the checks' >&2
  fi
else
  echo 'note: stats_mysql_query_digest is kept (--reset-stats clears it);'
  echo '      only digest rows updated by the probes below are checked'
fi

check_route() {
  local label=$1 like=$2 expected=$3 rows hostgroup count seen bad
  seen=''
  bad=0
  rows=$(admin_sql "SELECT hostgroup, count_star FROM stats_mysql_query_digest WHERE digest_text LIKE '$like'$DIGEST_SINCE ORDER BY count_star DESC" 2>/dev/null || true)
  if [ -z "$rows" ]; then
    echo "no digest row for $label: the probe did not reach ProxySQL" >&2
    return 1
  fi
  while IFS=$(printf '\t') read -r hostgroup count; do
    if [ -z "$hostgroup" ]; then
      continue
    fi
    if [ -n "$seen" ]; then
      seen="$seen, hostgroup $hostgroup (count $count)"
    else
      seen="hostgroup $hostgroup (count $count)"
    fi
    if [ "$hostgroup" != "$expected" ]; then
      bad=1
    fi
  done <<< "$rows"
  if [ "$bad" -ne 0 ]; then
    echo "$label went to $seen, expected hostgroup $expected" >&2
    return 1
  fi
  printf '%s -> %s\n' "$label" "$seen"
}

FAILED=0
POINT_OK=0
# Rows older than the probes belong to earlier runs (or to a benchmark that is
# already running): ignore them unless the statistics were just reset.
DIGEST_SINCE=''
PROBE_START=''
if [ "$RESET_STATS" -eq 0 ]; then
  if admin_sql 'SELECT last_seen FROM stats_mysql_query_digest LIMIT 0' >/dev/null 2>&1; then
    # Take the timestamp from ProxySQL itself: with --context the local clock
    # may be offset from the daemon that stamps last_seen. Older admin builds
    # have no strftime(); fall back to the host clock then.
    PROBE_START=$(admin_sql "SELECT strftime('%s','now')" 2>/dev/null | tr -d '[:space:]' || true)
    case "$PROBE_START" in
      ''|*[!0-9]*) PROBE_START=$(date +%s) ;;
    esac
    DIGEST_SINCE=" AND last_seen >= $PROBE_START"
  else
    echo 'warning: this ProxySQL has no stats_mysql_query_digest.last_seen;' >&2
    echo '         stale digest rows may be mixed into the checks' >&2
  fi
fi

# 1. The analytical report query must be routed to the replica.
if ! client_sql 'SELECT id,k FROM sbtest3 ORDER BY k LIMIT 1' >/dev/null; then
  echo 'the report probe failed on the backend (is the replica running?)' >&2
  exit 1
fi

# 2. A plain OLTP statement must stay on the source, not be caught by the rule.
if ! client_sql 'SELECT CONNECTION_ID()' >/dev/null; then
  echo 'the OLTP probe failed on the backend (is the source running?)' >&2
  exit 1
fi

# 3. When bench data exists on the source, also probe a real point select.
if client_sql 'SELECT 1 FROM cdc_bench.sbtest3 LIMIT 1' >/dev/null 2>&1; then
  client_sql 'SELECT id,k FROM sbtest3 WHERE id=1' >/dev/null 2>&1 || true
  POINT_OK=1
else
  echo 'note: cdc_bench.sbtest3 is not on the source yet (bench prepare not run);'
  echo '      the point-select probe is skipped'
fi

# Give ProxySQL a moment to publish the digest rows of the probes.
sleep 1

check_route 'report query' 'SELECT id,k FROM sbtest3 ORDER BY k%' 30 || FAILED=1
check_route 'OLTP query SELECT CONNECTION_ID()' 'SELECT CONNECTION_ID%' 10 || FAILED=1
if [ "$POINT_OK" -eq 1 ]; then
  check_route 'OLTP point select' 'SELECT id,k FROM sbtest3 WHERE id%' 10 || FAILED=1
fi
if [ "$FAILED" -ne 0 ]; then
  echo 'routing check failed' >&2
  exit 1
fi
echo
echo 'routing is correct: report query -> hostgroup 30, OLTP -> hostgroup 10'
