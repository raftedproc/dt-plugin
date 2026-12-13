#!/usr/bin/env bash
# Shared helpers for the CDC benchmark harness under bench/.
#
# This file is sourced by the entry scripts; it never runs a scenario on its
# own. Every database and load command is executed inside the stand's
# containers through the docker CLI, so the controller needs no database
# client and no host port mapping. The only addresses used are the compose
# container names and the loopback interface inside the ProxySQL container.
#
# Two conventions matter for correctness:
#   * exactly one harness process may drive the stand at a time (bench_lock_*);
#   * a CDC status variable that is missing or empty is never read as zero
#     (bench_cdc_backlog and friends fail loudly instead).
#
# shellcheck shell=bash

# Human-readable harness version; the exact code identity is the git describe
# string plus the digest of the harness files written to meta.json.
BENCH_VERSION="0.2.0"

BENCH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BENCH_REPO_ROOT=$(cd "$BENCH_DIR/.." && pwd)
BENCH_ENV_FILE=${BENCH_ENV_FILE:-"$BENCH_REPO_ROOT/local/.env"}
BENCH_ARTIFACTS_ROOT=${BENCH_ARTIFACTS_ROOT:-"$BENCH_REPO_ROOT/local/artifacts/bench"}
# A single lock per stand, independent of --artifacts, so two runs that write
# to different directories still cannot drive the same containers at once.
BENCH_LOCK_DIR=${BENCH_LOCK_DIR:-"${TMPDIR:-/tmp}/cdc-bench-harness/locks"}

BENCH_SOURCE_CONTAINER=${BENCH_SOURCE_CONTAINER:-cdc-bench-source}
BENCH_REPLICA_CONTAINER=${BENCH_REPLICA_CONTAINER:-cdc-bench-replica}
BENCH_CLIENT_CONTAINER=${BENCH_CLIENT_CONTAINER:-cdc-bench-client}
BENCH_PROXYSQL_CONTAINER=${BENCH_PROXYSQL_CONTAINER:-cdc-bench-proxysql}

BENCH_DATABASE=${BENCH_DATABASE:-cdc_bench}
BENCH_SYSBENCH_DIR=${BENCH_SYSBENCH_DIR:-/usr/share/sysbench}

BENCH_SOURCE_PORT=${BENCH_SOURCE_PORT:-3306}
BENCH_REPLICA_PORT=${BENCH_REPLICA_PORT:-3306}
BENCH_PROXY_PORT=${BENCH_PROXY_PORT:-6033}
BENCH_PROXY_ADMIN_PORT=${BENCH_PROXY_ADMIN_PORT:-6032}

BENCH_DRY_RUN=0
BENCH_CHECK_ONLY=0
BENCH_KEEP_REMOTE=0
BENCH_KEEP_HOLD=0
BENCH_FORCE_LOCK=0
BENCH_FORCE_LABEL=0
BENCH_DOCKER_CONTEXT=${BENCH_DOCKER_CONTEXT:-${DOCKER_CONTEXT:-}}
DOCKER=(docker)

BENCH_RUN_DIR=
BENCH_LABEL=
BENCH_REMOTE_DIR=
BENCH_SAMPLER_PID=
BENCH_STOP_FILE=
BENCH_CDC_TOUCHED=0
BENCH_CDC_ENABLED_BY_US=0
BENCH_CDC_ENABLED_BEFORE=
BENCH_SYSBENCH_ACTIVE=0

# Status of the run currently being produced. "partial" means the artifacts
# are usable but at least one promise of the run did not hold (query errors,
# a timed-out catch-up, a held-back apply path); the runner then exits 3.
BENCH_RUN_STATUS=ok
BENCH_PARTIAL_REASONS=()

# Lock state, filled by bench_lock_acquire.
BENCH_LOCK_PATH=
BENCH_LOCK_HELD=0
BENCH_LOCK_GATE=
BENCH_COMMAND_LINE=

# Discovered CDC status-variable names (the API differs between plugin builds).
BENCH_CDC_NAMES_CACHE=
BENCH_CDC_BACKLOG_NAME=
BENCH_CDC_SRC_NAME=
BENCH_CDC_BUFFERED_WARNED=0

# Source fixture facts, filled by bench_measure_source_fixture.
BENCH_FIXTURE_TABLES=
BENCH_FIXTURE_ROWS=
BENCH_FIXTURE_ROWS_ESTIMATE=

BENCH_SB_HOST=source
BENCH_SB_PORT=3306
BENCH_SB_USER=bench

# ---------------------------------------------------------------- logging

bench_log() {
  local ts
  ts=$(date +%H:%M:%S)
  printf '[%s] %s\n' "$ts" "$*" >&2
  if [ -n "${BENCH_RUN_DIR:-}" ] && [ -d "$BENCH_RUN_DIR" ]; then
    printf '%s %s\n' "$ts" "$*" >>"$BENCH_RUN_DIR/run.log"
  fi
}

bench_warn() { bench_log "warning: $*"; }

bench_die() {
  bench_log "error: $*"
  exit 1
}

bench_usage_error() {
  printf '%s: %s\n' "${0##*/}" "$*" >&2
  printf 'Try --help for usage.\n' >&2
  exit 2
}

# --------------------------------------------------------------- arguments

bench_require_uint() {
  local value=$1 name=$2
  case $value in
    ''|*[!0-9]*) bench_usage_error "$name must be a non-negative integer (got '$value')" ;;
  esac
}

bench_require_positive() {
  local value=$1 name=$2
  bench_require_uint "$value" "$name"
  if [ "$value" -eq 0 ]; then
    bench_usage_error "$name must be greater than zero"
  fi
}

bench_require_choice() { # value name allowed...
  local value=$1 name=$2
  shift 2
  local allowed
  for allowed in "$@"; do
    if [ "$value" = "$allowed" ]; then return 0; fi
  done
  bench_usage_error "$name must be one of: $* (got '$value')"
}

bench_require_cmd() {
  local cmd=$1
  command -v "$cmd" >/dev/null 2>&1 || bench_die "required command not found: $cmd"
}

bench_validate_label() { # label
  local label=$1
  case $label in
    ''|.|..) bench_usage_error "invalid --label '$label': use a plain directory name" ;;
  esac
  case $label in
    *[!A-Za-z0-9._-]*) bench_usage_error "invalid --label '$label': allowed characters are A-Z a-z 0-9 . _ -" ;;
  esac
}

bench_set_command() { # "what the user asked for"
  BENCH_COMMAND_LINE="${0##*/} $*"
}

# ----------------------------------------------------------- run status

bench_partial() { # reason
  BENCH_RUN_STATUS=partial
  BENCH_PARTIAL_REASONS+=("$1")
  bench_warn "partial run: $1"
}

bench_status_from_rc() { # rc
  case $1 in
    0) printf 'ok' ;;
    3) printf 'partial' ;;
    *) printf 'failed' ;;
  esac
}

# ------------------------------------------------------------------ docker

bench_set_context() {
  if [ -n "${1:-}" ]; then BENCH_DOCKER_CONTEXT=$1; fi
  if [ -n "$BENCH_DOCKER_CONTEXT" ]; then
    DOCKER=(docker --context "$BENCH_DOCKER_CONTEXT")
  else
    DOCKER=(docker)
  fi
}

bench_container_running() {
  local name=$1 state
  state=$("${DOCKER[@]}" inspect -f '{{.State.Running}}' "$name" 2>/dev/null) || return 1
  [ "$state" = "true" ]
}

bench_container_image_ref() { # container
  "${DOCKER[@]}" inspect -f '{{.Config.Image}}' "$1" 2>/dev/null || printf 'unknown'
}

bench_container_image_id() { # container
  "${DOCKER[@]}" inspect -f '{{.Image}}' "$1" 2>/dev/null || printf 'unknown'
}

bench_container_file_sha256() { # container path
  local out
  out=$("${DOCKER[@]}" exec "$1" sh -c 'p=$1; [ -f "$p" ] || { echo missing; exit 0; }; if command -v sha256sum >/dev/null 2>&1; then sha256sum "$p" | cut -d" " -f1; else echo unavailable; fi' sh "$2" 2>/dev/null) || out=unknown
  printf '%s' "${out:-unknown}"
}

bench_require_stand() {
  local service container
  bench_require_cmd docker
  for service in "$@"; do
    case $service in
      source) container=$BENCH_SOURCE_CONTAINER ;;
      replica) container=$BENCH_REPLICA_CONTAINER ;;
      client) container=$BENCH_CLIENT_CONTAINER ;;
      proxysql) container=$BENCH_PROXYSQL_CONTAINER ;;
      *) bench_die "unknown stand service: $service" ;;
    esac
    if ! bench_container_running "$container"; then
      bench_die "container $container is not running; start the stand with local/up.sh"
    fi
  done
}

# ----------------------------------------------------------- environment

bench_load_env() { # required... (db, monitor, proxy; default: all three)
  local required="${*:-db monitor proxy}"
  if [ ! -r "$BENCH_ENV_FILE" ]; then
    bench_die "cannot read $BENCH_ENV_FILE; run local/up.sh first or pass --env-file"
  fi
  # The file is generated by local/up.sh with simple KEY=value lines.
  set -a
  # shellcheck disable=SC1090
  . "$BENCH_ENV_FILE"
  set +a
  case " $required " in
    *" db "*) if [ -z "${BENCH_PASSWORD:-}" ]; then
      bench_die "BENCH_PASSWORD is not set in $BENCH_ENV_FILE"
    fi ;;
  esac
  case " $required " in
    *" monitor "*) if [ -z "${MONITOR_PASSWORD:-}" ]; then
      bench_die "MONITOR_PASSWORD is not set in $BENCH_ENV_FILE"
    fi ;;
  esac
  case " $required " in
    *" proxy "*) if [ -z "${PROXYSQL_ADMIN_PASSWORD:-}" ]; then
      bench_die "PROXYSQL_ADMIN_PASSWORD is not set in $BENCH_ENV_FILE"
    fi ;;
  esac
}

# ------------------------------------------------------------------ clock

bench_now() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print("%.6f" % time.time())'
  else
    date +%s
  fi
}

bench_now_int() { date +%s; }

bench_iso_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

bench_event_time() {
  local out=
  if [ "$BENCH_DRY_RUN" -eq 0 ] && bench_container_running "$BENCH_CLIENT_CONTAINER"; then
    out=$("${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" python3 -c 'import time; print("%.6f" % time.time())' 2>/dev/null) || out=
  fi
  if [ -z "$out" ]; then out=$(bench_now); fi
  printf '%s\n' "$out"
}

bench_clock_offset() {
  python3 - "$(bench_event_time)" "$(bench_now)" <<'PY'
import sys
print('%.3f' % (float(sys.argv[1]) - float(sys.argv[2])))
PY
}

# --------------------------------------------------------------- events

bench_event() {
  local name=$1 detail=${2:-} epoch safe
  if [ -z "${BENCH_RUN_DIR:-}" ] || [ ! -d "$BENCH_RUN_DIR" ]; then return 0; fi
  epoch=$(bench_event_time)
  safe=$(printf '%s' "$detail" | tr -d '"\\' | tr '\n' ' ')
  if [ -n "$safe" ]; then
    printf '{"event":"%s","epoch":%s,"detail":"%s"}\n' "$name" "$epoch" "$safe" >>"$BENCH_RUN_DIR/events.jsonl"
  else
    printf '{"event":"%s","epoch":%s}\n' "$name" "$epoch" >>"$BENCH_RUN_DIR/events.jsonl"
  fi
}

# A fresh run directory starts with an empty event stream: summarize.py takes
# the first event of each name, so appended events from an earlier run would
# silently define the windows of the new one.
bench_event_reset() {
  if [ -z "${BENCH_RUN_DIR:-}" ] || [ ! -d "$BENCH_RUN_DIR" ]; then return 0; fi
  : >"$BENCH_RUN_DIR/events.jsonl"
}

# ------------------------------------------------------------------- meta

bench_meta_set() {
  local key=$1 value=${2:-} safe
  if [ -z "${BENCH_RUN_DIR:-}" ]; then return 0; fi
  safe=$(printf '%s' "$value" | tr -d '\n')
  printf '%s=%s\n' "$key" "$safe" >>"$BENCH_RUN_DIR/meta.env"
}

bench_meta_flush() {
  if [ -z "${BENCH_RUN_DIR:-}" ]; then return 0; fi
  python3 "$BENCH_DIR/tools/write_meta.py" "$BENCH_RUN_DIR/meta.json" "$BENCH_RUN_DIR/meta.env"
}

bench_slug() {
  printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-'
}

# -------------------------------------------------------------------- lock

bench_lock_file() {
  local scope
  scope=$(bench_slug "${BENCH_DOCKER_CONTEXT:-local}")
  printf '%s/stand-%s.lock' "$BENCH_LOCK_DIR" "$scope"
}

bench_lock_owner_value() { # owner_file key
  local file=$1 key=$2 value=
  if [ -r "$file" ]; then
    value=$(sed -n "s/^$key: //p" "$file" | head -n 1)
  fi
  printf '%s' "$value"
}

bench_lock_write_owner() { # lock dir
  {
    printf 'pid: %s\n' "$$"
    printf 'host: %s\n' "$(hostname 2>/dev/null || printf 'unknown')"
    printf 'started_at: %s\n' "$(bench_iso_utc)"
    printf 'label: %s\n' "${BENCH_LABEL:-<unset>}"
    printf 'command: %s\n' "${BENCH_COMMAND_LINE:-$0}"
  } >"$1/owner" 2>/dev/null || true
}

bench_lock_holder_state() { # owner_file -> alive | dead | unknown
  local file=$1 pid host now_host
  pid=$(bench_lock_owner_value "$file" pid)
  host=$(bench_lock_owner_value "$file" host)
  now_host=$(hostname 2>/dev/null || printf 'unknown')
  if [ -z "$pid" ] || [ -z "$host" ]; then
    printf 'unknown'
    return 0
  fi
  if [ "$host" != "$now_host" ]; then
    printf 'unknown'
    return 0
  fi
  case $pid in
    ''|*[!0-9]*) printf 'unknown'; return 0 ;;
  esac
  if kill -0 "$pid" 2>/dev/null; then printf 'alive'; else printf 'dead'; fi
}

bench_lock_busy() { # reason
  local reason=$1 owner=$2 path=$3
  bench_log "error: another bench run is already using this stand on this controller"
  if [ -r "$owner" ]; then
    while IFS= read -r line; do
      bench_log "  $line"
    done <"$owner"
  fi
  case $reason in
    alive)
      bench_log "Two concurrent runs would fight over sysbench, duckdb_cdc_apply_hold and the ProxySQL rules."
      bench_log "Wait for that run to finish; it releases the lock when it exits."
      ;;
    unknown)
      bench_log "The lock owner cannot be verified on this host (see the host above)."
      bench_log "Pass --force only if you are sure no run is active on that host."
      ;;
    *)
      bench_log "Lock path: $path"
      ;;
  esac
  exit 75
}

bench_lock_acquire() { # force
  local force=${1:-0} lock dir owner state
  lock=$(bench_lock_file)
  dir="$lock.d"
  owner="$dir/owner"
  BENCH_LOCK_PATH=$lock
  mkdir -p "$BENCH_LOCK_DIR" || bench_die "cannot create the lock directory $BENCH_LOCK_DIR"
  # Serialise the stale-lock check and creation when flock(1) exists. The lock
  # itself is the directory: unlike an flock it survives a killed controller
  # and can be cleaned up by PID, and --force can take it over.
  if command -v flock >/dev/null 2>&1; then
    BENCH_LOCK_GATE="$lock.gate"
    exec 9>>"$BENCH_LOCK_GATE" || bench_die "cannot open the lock gate $BENCH_LOCK_GATE"
    flock 9 || bench_die "cannot take the lock gate $BENCH_LOCK_GATE"
  fi
  if ! mkdir "$dir" 2>/dev/null; then
    state=$(bench_lock_holder_state "$owner")
    case $state in
      dead)
        bench_log "taking over a stale bench lock left by a dead process ($dir)"
        rm -rf "$dir"
        mkdir "$dir" 2>/dev/null || bench_lock_busy dead "$owner" "$lock"
        ;;
      alive)
        bench_lock_busy alive "$owner" "$lock"
        ;;
      *)
        if [ "$force" -eq 1 ]; then
          bench_log "taking over the bench lock at $dir (--force)"
          rm -rf "$dir"
          mkdir "$dir" 2>/dev/null || bench_lock_busy forced "$owner" "$lock"
        else
          bench_lock_busy unknown "$owner" "$lock"
        fi
        ;;
    esac
  fi
  BENCH_LOCK_HELD=1
  bench_lock_write_owner "$dir"
  if [ -z "$(bench_lock_owner_value "$owner" pid)" ]; then
    rm -rf "$dir"
    bench_die "cannot record the lock owner in $owner"
  fi
  if [ -n "$BENCH_LOCK_GATE" ]; then
    flock -u 9 2>/dev/null || true
    exec 9>&-
    BENCH_LOCK_GATE=
  fi
}

bench_lock_release() {
  if [ "${BENCH_LOCK_HELD:-0}" -eq 1 ] && [ -n "${BENCH_LOCK_PATH:-}" ]; then
    rm -rf "${BENCH_LOCK_PATH}.d" 2>/dev/null || true
    BENCH_LOCK_HELD=0
  fi
}

# ---------------------------------------------------- artifacts and labels

bench_prepare_base_dir() { # dir
  local dir=$1
  case $dir in
    "$BENCH_ARTIFACTS_ROOT"/*) ;;
    *) bench_die "refusing to write outside the artifact root: $dir" ;;
  esac
  if [ -d "$dir" ] && [ -n "$(ls -A "$dir" 2>/dev/null || true)" ]; then
    if [ "${BENCH_FORCE_LABEL:-0}" -eq 1 ]; then
      bench_log "removing the existing artifact directory $dir (--force-label)"
      rm -rf -- "$dir"
    else
      bench_die "artifact directory $dir already exists and is not empty; a repeated --label would mix old and new runs. Choose another --label or pass --force-label to replace it."
    fi
  fi
  mkdir -p "$dir"
}

# ----------------------------------------------------------------- remote

bench_remote_deploy() { # suffix
  local suffix slug
  suffix=${1:-manual}
  slug=$(bench_slug "$suffix")
  BENCH_REMOTE_DIR="/tmp/cdc-bench-harness/$slug"
  BENCH_STOP_FILE="$BENCH_REMOTE_DIR/stop"
  "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" mkdir -p "$BENCH_REMOTE_DIR/remote" "$BENCH_REMOTE_DIR/queries"
  "${DOCKER[@]}" cp "$BENCH_DIR/remote/." "$BENCH_CLIENT_CONTAINER:$BENCH_REMOTE_DIR/remote" >/dev/null
  "${DOCKER[@]}" cp "$BENCH_DIR/queries/." "$BENCH_CLIENT_CONTAINER:$BENCH_REMOTE_DIR/queries" >/dev/null
}

bench_remote_cleanup() {
  if [ "$BENCH_KEEP_REMOTE" -eq 1 ]; then return 0; fi
  case ${BENCH_REMOTE_DIR:-} in
    /tmp/cdc-bench-harness/*)
      "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" rm -rf "$BENCH_REMOTE_DIR" >/dev/null 2>&1 || true
      ;;
  esac
  BENCH_REMOTE_DIR=
}

bench_remote_python() { # password script [args...]
  local password=$1 script=$2
  shift 2
  BENCH_DB_PASSWORD="$password" "${DOCKER[@]}" exec -i -e BENCH_DB_PASSWORD "$BENCH_CLIENT_CONTAINER" \
    python3 "$BENCH_REMOTE_DIR/remote/$script" "$@"
}

# ---------------------------------------------------------------- database

bench_replica_sql() {
  "${DOCKER[@]}" exec -i "$BENCH_REPLICA_CONTAINER" \
    mariadb --skip-ssl --connect-timeout=10 -N -B -e "$1"
}

bench_replica_sql_db() {
  "${DOCKER[@]}" exec -i "$BENCH_REPLICA_CONTAINER" \
    mariadb --skip-ssl --connect-timeout=10 -N -B -D "$BENCH_DATABASE" -e "$1"
}

bench_source_sql() {
  "${DOCKER[@]}" exec -i "$BENCH_SOURCE_CONTAINER" \
    mariadb --skip-ssl --connect-timeout=10 -N -B -e "$1"
}

bench_source_sql_db() {
  "${DOCKER[@]}" exec -i "$BENCH_SOURCE_CONTAINER" \
    mariadb --skip-ssl --connect-timeout=10 -N -B -D "$BENCH_DATABASE" -e "$1"
}

bench_client_sql() { # host port user sql
  local host=$1 port=$2 user=$3 sql=$4
  MYSQL_PWD="$BENCH_PASSWORD" "${DOCKER[@]}" exec -i -e MYSQL_PWD "$BENCH_CLIENT_CONTAINER" \
    mariadb --skip-ssl --connect-timeout=10 -h "$host" -P "$port" -u "$user" \
    -D "$BENCH_DATABASE" -N -B -e "$sql"
}

bench_proxy_sql() {
  MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD" "${DOCKER[@]}" exec -i -e MYSQL_PWD "$BENCH_PROXYSQL_CONTAINER" \
    mariadb --protocol=TCP --skip-ssl --connect-timeout=10 -h localhost -P "$BENCH_PROXY_ADMIN_PORT" -u admin -N -B -e "$1"
}

# --------------------------------------------------------------- cdc state

bench_cdc_status() {
  "${DOCKER[@]}" exec -i "$BENCH_REPLICA_CONTAINER" \
    mariadb --skip-ssl --connect-timeout=10 -N -B -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc%'"
}

bench_cdc_value() { # Duckdb_cdc_name
  local name=$1
  case $name in
    Duckdb_cdc_*) ;;
    *) bench_die "refusing to read unexpected status variable: $name" ;;
  esac
  bench_cdc_status | awk -F '\t' -v n="$name" 'tolower($1) == tolower(n) { print $2; exit }'
}

bench_cdc_set() { # duckdb_cdc_name value
  local name=$1 value=$2
  case $name in
    duckdb_cdc_*) ;;
    *) bench_die "refusing to set unexpected server variable: $name" ;;
  esac
  case $value in
    ''|*[!A-Za-z0-9_]*) bench_die "refusing to set $name to a suspicious value: $value" ;;
  esac
  bench_replica_sql "SET GLOBAL $name=$value" >/dev/null
  BENCH_CDC_TOUCHED=1
  bench_log "replica: SET GLOBAL $name=$value"
}

bench_cdc_restore() {
  if [ "$BENCH_KEEP_HOLD" -eq 1 ]; then return 0; fi
  if [ "${BENCH_CDC_TOUCHED:-0}" -eq 0 ]; then return 0; fi
  if ! bench_container_running "$BENCH_REPLICA_CONTAINER"; then return 0; fi
  bench_cdc_set duckdb_cdc_apply_hold OFF >/dev/null 2>&1 || bench_warn "could not reset duckdb_cdc_apply_hold"
  bench_cdc_set duckdb_cdc_reader_max_tps 0 >/dev/null 2>&1 || bench_warn "could not reset duckdb_cdc_reader_max_tps"
  if [ "${BENCH_CDC_ENABLED_BY_US:-0}" -eq 1 ]; then
    if bench_replica_sql 'SET GLOBAL duckdb_cdc_enabled=OFF' >/dev/null 2>&1; then
      bench_log 'replica: SET GLOBAL duckdb_cdc_enabled=OFF (was enabled by this run)'
      BENCH_CDC_ENABLED_BY_US=0
    else
      bench_warn 'could not disable duckdb_cdc_enabled again'
    fi
  fi
}

bench_cdc_reset_pacing() {
  if [ -n "$(bench_cdc_setting duckdb_cdc_apply_hold 2>/dev/null || true)" ]; then
    bench_cdc_set duckdb_cdc_apply_hold OFF
  fi
  if [ -n "$(bench_cdc_setting duckdb_cdc_reader_max_tps 2>/dev/null || true)" ]; then
    bench_cdc_set duckdb_cdc_reader_max_tps 0
  fi
}

bench_cdc_setting() { # returns the value of SHOW VARIABLES LIKE name
  local name=$1
  bench_replica_sql "SHOW VARIABLES LIKE '$name'" | awk -F '\t' 'NR == 1 { print $2 }'
}

bench_cdc_pacing_snapshot() {
  BENCH_PACING_BEFORE_HOLD=$(bench_cdc_setting duckdb_cdc_apply_hold 2>/dev/null || true)
  BENCH_PACING_BEFORE_PACE=$(bench_cdc_setting duckdb_cdc_reader_max_tps 2>/dev/null || true)
}

bench_cdc_names() {
  if [ -z "${BENCH_CDC_NAMES_CACHE:-}" ]; then
    BENCH_CDC_NAMES_CACHE=$(bench_cdc_status 2>/dev/null | awk -F '\t' 'NF >= 1 && $1 != "" { print tolower($1) }' | sort -u || true)
  fi
  printf '%s\n' "$BENCH_CDC_NAMES_CACHE"
}

bench_cdc_names_reset() {
  BENCH_CDC_NAMES_CACHE=
  BENCH_CDC_BACKLOG_NAME=
  BENCH_CDC_SRC_NAME=
}

bench_cdc_has() { # Duckdb_cdc_name
  local name
  name=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  # awk instead of grep -q: an early grep exit closes the pipe and pipefail
  # would report the resulting SIGPIPE as 'not found'.
  bench_cdc_names | awk -v wanted="$name" '$0 == wanted { found = 1 } END { exit(found ? 0 : 1) }'
}

bench_cdc_pick() { # candidate...
  local candidate
  for candidate in "$@"; do
    if bench_cdc_has "$candidate"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

# Like bench_cdc_pick, but also skips a variable that exists with an empty
# or non-numeric value: a build can expose a name without filling it in.
bench_cdc_pick_value() { # candidate...
  local candidate value
  for candidate in "$@"; do
    bench_cdc_has "$candidate" || continue
    value=$(bench_cdc_value "$candidate" 2>/dev/null || true)
    case $value in
      ''|*[!0-9]*) continue ;;
    esac
    printf '%s\n' "$candidate"
    return 0
  done
  return 1
}
# The backlog variable is named Duckdb_cdc_pending_records in the plugin
# builds reviewed on 2026-12, but 2.0.1-3 exposes Duckdb_cdc_backlog_records;
# accept either and fail loudly when neither exists.
bench_cdc_backlog_name() {
  local name
  if [ -n "${BENCH_CDC_BACKLOG_NAME:-}" ]; then
    printf '%s\n' "$BENCH_CDC_BACKLOG_NAME"
    return 0
  fi
  name=$(bench_cdc_pick_value Duckdb_cdc_backlog_records Duckdb_cdc_pending_records) \
    || name=$(bench_cdc_pick Duckdb_cdc_backlog_records Duckdb_cdc_pending_records) \
    || bench_die "the replica exposes neither Duckdb_cdc_backlog_records nor Duckdb_cdc_pending_records in SHOW GLOBAL STATUS; the CDC backlog cannot be measured (is the CDC module loaded?)"
  BENCH_CDC_BACKLOG_NAME=$name
  printf '%s\n' "$name"
}

bench_cdc_src_name() {
  local name
  if [ -n "${BENCH_CDC_SRC_NAME:-}" ]; then
    printf '%s\n' "$BENCH_CDC_SRC_NAME"
    return 0
  fi
  name=$(bench_cdc_pick Duckdb_cdc_src_transactions Duckdb_cdc_received) || return 1
  BENCH_CDC_SRC_NAME=$name
  printf '%s\n' "$name"
}

bench_cdc_backlog() {
  local name value
  name=$(bench_cdc_backlog_name)
  value=$(bench_cdc_value "$name" 2>/dev/null || true)
  case $value in
    ''|*[!0-9]*) bench_die "the replica returned an unusable $name value ('$value'); refusing to treat a missing backlog as zero" ;;
  esac
  printf '%s\n' "$value"
}

bench_cdc_buffered_optional() {
  local value
  value=$(bench_cdc_value Duckdb_cdc_buffered_records 2>/dev/null || true)
  case $value in
    ''|*[!0-9]*) printf '0\n' ;;  # warned once in bench_cdc_require_metrics
    *) printf '%s\n' "$value" ;;
  esac
}

bench_cdc_applied() {
  local value
  value=$(bench_cdc_value Duckdb_cdc_applied 2>/dev/null || true)
  case $value in
    ''|*[!0-9]*) bench_die "Duckdb_cdc_applied is missing or not numeric ('$value'); the apply rate cannot be measured" ;;
  esac
  printf '%s\n' "$value"
}

bench_cdc_state() {
  bench_cdc_value Duckdb_cdc_state 2>/dev/null || true
}

bench_cdc_check_state() {
  local state
  state=$(bench_cdc_state)
  case $state in
    ERROR) bench_die "CDC is in ERROR state: $(bench_cdc_value Duckdb_cdc_error 2>/dev/null || true)" ;;
    STOPPED) bench_die 'CDC is STOPPED; the measurement is invalid' ;;
  esac
}

bench_cdc_require_metrics() {
  local name
  if name=$(bench_cdc_pick_value Duckdb_cdc_backlog_records Duckdb_cdc_pending_records); then
    BENCH_CDC_BACKLOG_NAME=$name
  elif bench_cdc_has Duckdb_cdc_backlog_records || bench_cdc_has Duckdb_cdc_pending_records; then
    bench_die 'the CDC backlog variable exists but returns no numeric value; refusing to treat a missing backlog as zero (is the CDC module running?)'
  else
    bench_die 'the replica exposes neither Duckdb_cdc_backlog_records nor Duckdb_cdc_pending_records in SHOW GLOBAL STATUS; the CDC backlog cannot be measured (is the CDC module loaded?)'
  fi
  if name=$(bench_cdc_pick_value Duckdb_cdc_src_transactions Duckdb_cdc_received); then
    BENCH_CDC_SRC_NAME=$name
  else
    bench_warn 'the replica exposes neither Duckdb_cdc_src_transactions nor Duckdb_cdc_received with a numeric value; source_per_s will be skipped'
  fi
  bench_cdc_has Duckdb_cdc_buffered_records || bench_warn 'Duckdb_cdc_buffered_records is not exposed; the backlog wait ignores the internal buffer'
  bench_log "CDC metrics: backlog=$BENCH_CDC_BACKLOG_NAME applied=Duckdb_cdc_applied source=${BENCH_CDC_SRC_NAME:-none}"
}

bench_require_cdc() {
  local plugin enabled state
  plugin=$(bench_replica_sql "SELECT PLUGIN_NAME, PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME = 'DUCKDB_CDC'" 2>/dev/null || true)
  if [ -z "$plugin" ]; then
    bench_die "DUCKDB_CDC is not loaded on the replica: put duckdb_cdc.so into local/artifacts and restart the stand (local/up.sh --no-build); see local/README.md"
  fi
  case $plugin in
    *ACTIVE) ;;
    *) bench_die "DUCKDB_CDC is not ACTIVE: $plugin" ;;
  esac
  enabled=$(bench_replica_sql "SELECT @@global.duckdb_cdc_enabled" 2>/dev/null || true)
  case $enabled in
    1) ;;
    '') bench_die "the replica does not expose duckdb_cdc_enabled; the CDC module is not loaded" ;;
    *) bench_die "duckdb_cdc_enabled=$enabled on the replica; enable CDC before a CDC run (ansible role cdc_plugin or SET GLOBAL duckdb_cdc_enabled=ON)" ;;
  esac
  state=$(bench_cdc_value Duckdb_cdc_state 2>/dev/null || true)
  if [ -z "$state" ]; then
    bench_die "the replica exposes no Duckdb_cdc_state status; check SHOW GLOBAL STATUS LIKE 'Duckdb_cdc%'"
  fi
  if [ "$state" = "ERROR" ]; then
    bench_die "CDC is in ERROR state: $(bench_cdc_value Duckdb_cdc_error 2>/dev/null || true)"
  fi
  if [ "$state" = "STOPPED" ]; then
    bench_die 'CDC is STOPPED; start it with the cdc_plugin ansible role or SET GLOBAL duckdb_cdc_enabled=ON (--enable-cdc)'
  fi
  if [ -z "$(bench_cdc_value Duckdb_cdc_applied 2>/dev/null || true)" ]; then
    bench_die "the replica exposes no Duckdb_cdc_applied status; the harness needs it for the apply rate"
  fi
}

bench_cdc_wait_caught_up() { # timeout_seconds
  local timeout=${1:-300} deadline state backlog buffered applied prev stable
  deadline=$(( $(bench_now_int) + timeout ))
  prev=
  stable=0
  while :; do
    state=$(bench_cdc_state)
    if [ "$state" = "ERROR" ]; then
      bench_die "CDC is in ERROR state: $(bench_cdc_value Duckdb_cdc_error 2>/dev/null || true)"
    fi
    if [ "$state" = "STOPPED" ]; then
      bench_die 'CDC stopped during the run; the measurement is invalid'
    fi
    backlog=$(bench_cdc_backlog)
    buffered=$(bench_cdc_buffered_optional)
    applied=$(bench_cdc_applied)
    if [ "$state" = "RUNNING" ] && [ "$backlog" -eq 0 ] && [ "$buffered" -eq 0 ]; then
      if [ -n "$prev" ] && [ "$applied" = "$prev" ]; then
        stable=$((stable + 1))
      else
        stable=0
      fi
      if [ "$stable" -ge 1 ]; then return 0; fi
      prev=$applied
    else
      stable=0
      prev=
    fi
    if [ "$(bench_now_int)" -ge "$deadline" ]; then
      bench_warn "CDC did not become idle within ${timeout}s (state=${state:-?} backlog=${backlog:-?} buffered=${buffered:-?})"
      return 1
    fi
    sleep 2
  done
}

bench_wait_backlog_zero() { # timeout_seconds
  local timeout=${1:-1800} deadline backlog buffered applied prev stable state
  deadline=$(( $(bench_now_int) + timeout ))
  prev=
  stable=0
  while :; do
    state=$(bench_cdc_state)
    if [ "$state" = "ERROR" ]; then
      bench_die "CDC is in ERROR state: $(bench_cdc_value Duckdb_cdc_error 2>/dev/null || true)"
    fi
    if [ "$state" = "STOPPED" ]; then
      bench_die 'CDC stopped while waiting for the backlog to clear; the measurement is invalid'
    fi
    backlog=$(bench_cdc_backlog)
    buffered=$(bench_cdc_buffered_optional)
    applied=$(bench_cdc_applied)
    if [ "$backlog" -eq 0 ] && [ "$buffered" -eq 0 ]; then
      if [ -n "$prev" ] && [ "$applied" = "$prev" ]; then
        stable=$((stable + 1))
      else
        stable=0
      fi
      if [ "$stable" -ge 1 ]; then return 0; fi
      prev=$applied
    else
      stable=0
      prev=
    fi
    if [ "$(bench_now_int)" -ge "$deadline" ]; then
      bench_warn "backlog did not clear within ${timeout}s (backlog=${backlog:-?} buffered=${buffered:-?})"
      return 1
    fi
    sleep 1
  done
}

# ---------------------------------------------------------------- fixtures

bench_source_fixture_tables() {
  local count
  count=$(bench_source_sql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME REGEXP '^sbtest[0-9]+$' AND ENGINE = 'InnoDB'" 2>/dev/null || true)
  printf '%s' "$count"
}

bench_source_fixture_missing() { # tables
  local tables=$1 existing missing= name index
  existing=$(bench_source_sql "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME REGEXP '^sbtest[0-9]+$' AND ENGINE = 'InnoDB'" 2>/dev/null || true)
  for index in $(seq 1 "$tables"); do
    name="sbtest$index"
    if ! printf '%s\n' "$existing" | grep -Fxq "$name"; then
      missing="$missing $name"
    fi
  done
  printf '%s\n' "${missing# }"
}

bench_measure_source_fixture() {
  local count rows estimate
  count=$(bench_source_fixture_tables)
  case $count in ''|*[!0-9]*) bench_die 'cannot inspect the source fixture' ;; esac
  BENCH_FIXTURE_TABLES=$count
  BENCH_FIXTURE_ROWS=
  BENCH_FIXTURE_ROWS_ESTIMATE=
  if [ "$count" -ge 1 ]; then
    rows=$(bench_source_sql "SELECT COUNT(*) FROM \`$BENCH_DATABASE\`.sbtest1" 2>/dev/null || true)
    case $rows in ''|*[!0-9]*) bench_die 'cannot count rows in the source fixture' ;; esac
    BENCH_FIXTURE_ROWS=$rows
    estimate=$(bench_source_sql "SELECT SUM(TABLE_ROWS) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME REGEXP '^sbtest[0-9]+$' AND ENGINE = 'InnoDB'" 2>/dev/null || true)
    case $estimate in ''|*[!0-9]*) estimate=unknown ;; esac
    BENCH_FIXTURE_ROWS_ESTIMATE=$estimate
  fi
}

bench_meta_fixture_facts() {
  bench_meta_set fixture_tables "${BENCH_FIXTURE_TABLES:-unknown}"
  bench_meta_set table_size_measured "${BENCH_FIXTURE_ROWS:-unknown}"
  bench_meta_set table_rows_estimate "${BENCH_FIXTURE_ROWS_ESTIMATE:-unknown}"
}

bench_require_source_fixture() { # tables
  local tables=$1 count
  count=$(bench_source_fixture_tables)
  case $count in ''|*[!0-9]*) bench_die "cannot inspect the source fixture in $BENCH_DATABASE" ;; esac
  if [ "$count" -lt "$tables" ]; then
    bench_die "source has $count InnoDB sbtest tables, need $tables; run: bench/run_cdc_apply.sh --create-fixture (or sysbench prepare on the source)"
  fi
  bench_log "source fixture: $count InnoDB sbtest tables, sbtest1 rows=${BENCH_FIXTURE_ROWS:-?}"
}

bench_require_replica_fixture() { # tables
  local tables=$1 count
  count=$(bench_replica_sql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$BENCH_DATABASE' AND TABLE_NAME REGEXP '^sbtest[0-9]+$' AND ENGINE = 'DuckDB'" 2>/dev/null || true)
  case $count in ''|*[!0-9]*) bench_die "cannot inspect the replica fixture in $BENCH_DATABASE" ;; esac
  if [ "$count" -lt "$tables" ]; then
    bench_die "replica has $count DuckDB sbtest tables, need $tables; create the CDC snapshot first (ansible role cdc_plugin), then rerun"
  fi
  bench_log "replica fixture: $count DuckDB sbtest tables"
}

bench_require_no_sysbench() {
  if "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" pgrep -x sysbench >/dev/null 2>&1; then
    bench_die "another sysbench process is running in $BENCH_CLIENT_CONTAINER; wait for it or stop it"
  fi
}

bench_cleanup_sysbench() {
  if [ "${BENCH_SYSBENCH_ACTIVE:-0}" -eq 1 ]; then
    "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" pkill -x sysbench >/dev/null 2>&1 || true
    BENCH_SYSBENCH_ACTIVE=0
  fi
}

# ---------------------------------------------------------------- sysbench

bench_sysbench_target() { # host port user
  BENCH_SB_HOST=$1
  BENCH_SB_PORT=$2
  BENCH_SB_USER=$3
}

bench_sysbench_run() { # out seconds rate threads workload tables table_size seed
  local out=$1 seconds=$2 rate=$3 threads=$4 workload=$5 tables=$6 table_size=$7 seed=$8
  local args
  if ! "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" test -f "$BENCH_SYSBENCH_DIR/$workload.lua"; then
    bench_die "unknown sysbench workload: $workload (expected a .lua file under $BENCH_SYSBENCH_DIR in the client container)"
  fi
  args=(sysbench "$BENCH_SYSBENCH_DIR/$workload.lua"
    --db-driver=mysql
    --mysql-host="$BENCH_SB_HOST" --mysql-port="$BENCH_SB_PORT"
    --mysql-user="$BENCH_SB_USER" --mysql-db="$BENCH_DATABASE" --mysql-ssl=off
    "--mysql-ignore-errors=1213,1020,1205,1062"
    --tables="$tables" --table-size="$table_size" --auto-inc=off
    --threads="$threads" --time="$seconds" --report-interval=1 --percentile=95
    --rand-seed="$seed")
  if [ "$rate" -gt 0 ]; then args+=(--rate="$rate"); fi
  args+=(run)
  bench_log "sysbench $workload: ${seconds}s rate=${rate} threads=${threads} -> ${out##*/}"
  BENCH_SYSBENCH_ACTIVE=1
  MYSQL_PWD="$BENCH_PASSWORD" "${DOCKER[@]}" exec -i -e MYSQL_PWD "$BENCH_CLIENT_CONTAINER" \
    bash -c 'ulimit -n 1048576 2>/dev/null || true; exec "$@"' bash "${args[@]}" >"$out" 2>&1 \
    || bench_die "sysbench failed, see $out"
  BENCH_SYSBENCH_ACTIVE=0
}

bench_sysbench_common_args() { # workload tables table_size
  SYSBENCH_ARGS=(sysbench "$BENCH_SYSBENCH_DIR/$1.lua"
    --db-driver=mysql
    --mysql-host="$BENCH_SB_HOST" --mysql-port="$BENCH_SB_PORT"
    --mysql-user="$BENCH_SB_USER" --mysql-db="$BENCH_DATABASE" --mysql-ssl=off
    --tables="$2" --table-size="$3" --auto-inc=off)
}

bench_sysbench_prepare() { # out workload tables table_size
  local out=$1 workload=$2 tables=$3 table_size=$4
  if ! "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" test -f "$BENCH_SYSBENCH_DIR/$workload.lua"; then
    bench_die "unknown sysbench workload: $workload (expected a .lua file under $BENCH_SYSBENCH_DIR in the client container)"
  fi
  bench_sysbench_common_args "$workload" "$tables" "$table_size"
  bench_log "sysbench prepare: $workload tables=$tables size=$table_size"
  BENCH_SYSBENCH_ACTIVE=1
  MYSQL_PWD="$BENCH_PASSWORD" "${DOCKER[@]}" exec -i -e MYSQL_PWD "$BENCH_CLIENT_CONTAINER" \
    "${SYSBENCH_ARGS[@]}" prepare >"$out" 2>&1 \
    || bench_die "sysbench prepare failed, see $out"
  BENCH_SYSBENCH_ACTIVE=0
}

bench_sysbench_cleanup() { # out workload tables table_size
  local out=$1 workload=$2 tables=$3 table_size=$4
  if ! "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" test -f "$BENCH_SYSBENCH_DIR/$workload.lua"; then
    bench_die "unknown sysbench workload: $workload (expected a .lua file under $BENCH_SYSBENCH_DIR in the client container)"
  fi
  bench_sysbench_common_args "$workload" "$tables" "$table_size"
  bench_log "sysbench cleanup: dropping the sbtest tables ($workload tables=$tables)"
  MYSQL_PWD="$BENCH_PASSWORD" "${DOCKER[@]}" exec -i -e MYSQL_PWD "$BENCH_CLIENT_CONTAINER" \
    "${SYSBENCH_ARGS[@]}" cleanup >"$out" 2>&1 \
    || bench_die "sysbench cleanup failed, see $out"
}

# ----------------------------------------------------------------- sampler

bench_start_sampler() { # max_seconds require_prefix
  local max_seconds=$1 require=${2:-0} i
  local args
  : >"$BENCH_RUN_DIR/samples.csv"
  "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" rm -f "$BENCH_STOP_FILE" >/dev/null 2>&1 || true
  args=(python3 "$BENCH_REMOTE_DIR/remote/sample_metrics.py"
    --host replica --port "$BENCH_REPLICA_PORT" --user monitor
    --interval 1 --max-seconds "$max_seconds" --stop-file "$BENCH_STOP_FILE"
    --prefix Duckdb_cdc --extra-vars "Threads_running,Threads_connected,Queries,Uptime")
  if [ "$require" -eq 1 ]; then args+=(--require-prefix); fi
  BENCH_DB_PASSWORD="$MONITOR_PASSWORD" "${DOCKER[@]}" exec -i -e BENCH_DB_PASSWORD "$BENCH_CLIENT_CONTAINER" \
    "${args[@]}" >"$BENCH_RUN_DIR/samples.csv" 2>"$BENCH_RUN_DIR/sampler.log" &
  BENCH_SAMPLER_PID=$!
  for i in $(seq 1 50); do
    if [ -s "$BENCH_RUN_DIR/samples.csv" ]; then
      bench_log "sampler started (pid $BENCH_SAMPLER_PID)"
      return 0
    fi
    if ! kill -0 "$BENCH_SAMPLER_PID" 2>/dev/null; then break; fi
    sleep 0.1
  done
  bench_stop_sampler
  bench_die "the metrics sampler produced no samples, see $BENCH_RUN_DIR/sampler.log"
}

bench_stop_sampler() {
  local i
  if [ -z "${BENCH_SAMPLER_PID:-}" ]; then return 0; fi
  if kill -0 "$BENCH_SAMPLER_PID" 2>/dev/null; then
    "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" touch "$BENCH_STOP_FILE" >/dev/null 2>&1 || true
    for i in $(seq 1 15); do
      if ! kill -0 "$BENCH_SAMPLER_PID" 2>/dev/null; then break; fi
      sleep 1
    done
    if kill -0 "$BENCH_SAMPLER_PID" 2>/dev/null; then
      kill "$BENCH_SAMPLER_PID" 2>/dev/null || true
      "${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" pkill -f '/remote/sample_metrics.py' >/dev/null 2>&1 || true
    fi
    wait "$BENCH_SAMPLER_PID" 2>/dev/null || true
  else
    wait "$BENCH_SAMPLER_PID" 2>/dev/null || true
  fi
  BENCH_SAMPLER_PID=
}

# ----------------------------------------------------------------- proxysql

bench_proxy_digest_dump() { # out_file
  local out=$1
  {
    printf '# hostgroup\tdigest_text\tcount_star\tsum_time_us\tsum_rows_sent\n'
    bench_proxy_sql "SELECT hostgroup, digest_text, count_star, sum_time, sum_rows_sent FROM stats_mysql_query_digest ORDER BY count_star DESC"
  } >"$out"
}

# stats_mysql_query_digest is a view: DELETE does not reset it. Reading the
# companion stats_mysql_query_digest_reset view returns the rows and clears
# them, which is the supported way to start a routing measurement from zero.
bench_proxy_digest_reset() {
  bench_proxy_sql 'SELECT COUNT(*) FROM stats_mysql_query_digest_reset' >/dev/null
}

bench_proxy_digest_rows() {
  bench_proxy_sql "SELECT hostgroup, count_star, digest_text FROM stats_mysql_query_digest"
}

bench_proxy_route_matches_file() { # sql_file
  bench_proxy_digest_rows | python3 "$BENCH_DIR/tools/sql_digest.py" --match --file "$1"
}

bench_proxy_route_matches_text() { # sql
  bench_proxy_digest_rows | python3 "$BENCH_DIR/tools/sql_digest.py" --match --text "$1"
}

bench_proxy_rules_snapshot() { # out_file
  local out=$1
  {
    printf '# rule_id\tactive\n'
    bench_proxy_sql "SELECT rule_id, active FROM runtime_mysql_query_rules ORDER BY rule_id"
  } >"$out"
}

bench_proxy_rules_restore() { # file
  local file=$1 sql id active
  [ -r "$file" ] || return 1
  sql=
  while IFS='\t' read -r id active; do
    case $id in
      ''|'#'*) continue ;;
      *[!0-9]*) continue ;;
    esac
    case $active in
      0|1) ;;
      *) continue ;;
    esac
    sql="$sql UPDATE mysql_query_rules SET active=$active WHERE rule_id=$id;"
  done <"$file"
  if [ -z "$sql" ]; then return 0; fi
  bench_proxy_sql "$sql LOAD MYSQL QUERY RULES TO RUNTIME" >/dev/null
}

bench_proxy_rules_disable() {
  bench_proxy_sql "UPDATE mysql_query_rules SET active=0; LOAD MYSQL QUERY RULES TO RUNTIME" >/dev/null
}

bench_proxy_rule_active() { # rule_id
  bench_proxy_sql "SELECT active FROM runtime_mysql_query_rules WHERE rule_id=$1"
}

bench_proxy_catchall_add() { # hostgroup
  local hostgroup=$1
  bench_proxy_sql "DELETE FROM mysql_query_rules WHERE rule_id=90; INSERT INTO mysql_query_rules (rule_id, active, match_pattern, destination_hostgroup, apply) VALUES (90, 1, '^SELECT ', $hostgroup, 1); LOAD MYSQL QUERY RULES TO RUNTIME" >/dev/null
}

bench_proxy_catchall_remove() {
  bench_proxy_sql "DELETE FROM mysql_query_rules WHERE rule_id=90; LOAD MYSQL QUERY RULES TO RUNTIME" >/dev/null
}

# -------------------------------------------------------------------- fact

bench_sha256_file() {
  python3 - "$1" <<'PY'
import hashlib
import pathlib
import sys
path = pathlib.Path(sys.argv[1])
print(hashlib.sha256(path.read_bytes()).hexdigest())
PY
}

bench_harness_digest() {
  python3 - "$BENCH_DIR" <<'PY'
import hashlib
import pathlib
import sys
root = pathlib.Path(sys.argv[1])
suffixes = {'.sh', '.py', '.sql', '.md'}
files = []
for path in sorted(root.rglob('*')):
    if not path.is_file() or path.suffix not in suffixes:
        continue
    relative = path.relative_to(root)
    if relative.parts and relative.parts[0] == 'branching':
        continue
    files.append(path)
digest = hashlib.sha256()
for path in files:
    digest.update(str(path.relative_to(root)).encode('utf-8'))
    digest.update(b'\0')
    digest.update(path.read_bytes())
    digest.update(b'\0')
print(digest.hexdigest() + ':' + str(len(files)))
PY
}

bench_queries_digest() {
  python3 - "$BENCH_DIR/queries" <<'PY'
import hashlib
import pathlib
import sys
root = pathlib.Path(sys.argv[1])
files = sorted(path for path in root.glob('*.sql'))
digest = hashlib.sha256()
for path in files:
    digest.update(path.name.encode('utf-8'))
    digest.update(b'\0')
    digest.update(path.read_bytes())
    digest.update(b'\0')
print(digest.hexdigest() + ':' + str(len(files)))
PY
}

bench_git_commit() {
  git -C "$BENCH_REPO_ROOT" rev-parse --short HEAD 2>/dev/null || printf 'unknown'
}

bench_git_describe() {
  git -C "$BENCH_REPO_ROOT" describe --tags --always 2>/dev/null || bench_git_commit
}

bench_git_dirty() {
  local count
  count=$(git -C "$BENCH_REPO_ROOT" status --porcelain -- bench 2>/dev/null | wc -l | tr -d ' ')
  if [ "${count:-0}" -gt 0 ]; then printf 'dirty(%s files)' "$count"; else printf 'clean'; fi
}

bench_record_versions() {
  local src rep cli px
  src=$(bench_source_sql "SELECT @@version" 2>/dev/null || printf 'unknown')
  rep=$(bench_replica_sql "SELECT @@version" 2>/dev/null || printf 'unknown')
  cli=$("${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" sysbench --version 2>/dev/null || printf 'unknown')
  px=$("${DOCKER[@]}" exec "$BENCH_PROXYSQL_CONTAINER" proxysql --version 2>/dev/null | grep -m1 'ProxySQL version' || printf 'unknown')
  bench_meta_set source_version "$src"
  bench_meta_set replica_version "$rep"
  bench_meta_set client_sysbench "$cli"
  bench_meta_set proxysql_version "$px"
  bench_meta_set bench_version "$BENCH_VERSION ($(bench_git_describe), $(bench_git_dirty))"
  bench_meta_set bench_files_sha256 "$(bench_harness_digest)"
  bench_meta_set queries_sha256 "$(bench_queries_digest)"
  bench_meta_set git_commit "$(bench_git_commit)"
  bench_meta_set source_image "$(bench_container_image_ref "$BENCH_SOURCE_CONTAINER")@$(bench_container_image_id "$BENCH_SOURCE_CONTAINER")"
  bench_meta_set replica_image "$(bench_container_image_ref "$BENCH_REPLICA_CONTAINER")@$(bench_container_image_id "$BENCH_REPLICA_CONTAINER")"
  bench_meta_set client_image "$(bench_container_image_ref "$BENCH_CLIENT_CONTAINER")@$(bench_container_image_id "$BENCH_CLIENT_CONTAINER")"
  bench_meta_set proxysql_image "$(bench_container_image_ref "$BENCH_PROXYSQL_CONTAINER")@$(bench_container_image_id "$BENCH_PROXYSQL_CONTAINER")"
  bench_meta_set duckdb_so_sha256 "$(bench_container_file_sha256 "$BENCH_REPLICA_CONTAINER" /usr/lib/mysql/plugin/ha_duckdb.so)"
  bench_meta_set cdc_so_sha256 "$(bench_container_file_sha256 "$BENCH_REPLICA_CONTAINER" /usr/lib/mysql/plugin/duckdb_cdc.so)"
  bench_meta_set controller_uname "$(uname -srm 2>/dev/null || printf 'unknown')"
  bench_meta_set docker_server_version "$("${DOCKER[@]}" version --format '{{.Server.Version}}' 2>/dev/null || printf 'unknown')"
  bench_meta_set client_cpu "$("${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" nproc 2>/dev/null || printf 'unknown')"
  bench_meta_set client_mem_kb "$("${DOCKER[@]}" exec "$BENCH_CLIENT_CONTAINER" sh -c "awk '/^MemTotal:/{print \$2}' /proc/meminfo" 2>/dev/null || printf 'unknown')"
  bench_meta_set source_cpu_limit "$("${DOCKER[@]}" inspect -f '{{.HostConfig.NanoCpus}}' "$BENCH_SOURCE_CONTAINER" 2>/dev/null || printf 'unknown')"
  bench_meta_set replica_cpu_limit "$("${DOCKER[@]}" inspect -f '{{.HostConfig.NanoCpus}}' "$BENCH_REPLICA_CONTAINER" 2>/dev/null || printf 'unknown')"
}
