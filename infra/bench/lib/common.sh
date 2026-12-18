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
# The directory lives on the controller; the lock *name* is derived from the
# docker endpoint and the container names (bench_lock_scope), so one daemon
# addressed through --context or through DOCKER_HOST yields the same lock.
BENCH_LOCK_DIR=${BENCH_LOCK_DIR:-"${TMPDIR:-/tmp}/cdc-bench-harness/locks"}
# Persistent state that must survive --force-label (which removes the whole
# label directory): the ProxySQL rule snapshot, and anything else an operator
# needs after a killed run.
BENCH_STATE_DIR=${BENCH_STATE_DIR:-"$BENCH_REPO_ROOT/local/artifacts/bench-state"}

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
BENCH_TRANSPORT=${BENCH_TRANSPORT:-docker}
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

# Lock state, filled by bench_lock_acquire. The token identifies this run's
# owner file: after a --force takeover the old process must not remove the new
# owner's lock.
BENCH_LOCK_PATH=
BENCH_LOCK_HELD=0
BENCH_LOCK_TOKEN=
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
# Accept a measured fixture whose row count differs from --table-size by this
# much and still treat the run as comparable.
BENCH_FIXTURE_TOLERANCE_PCT=${BENCH_FIXTURE_TOLERANCE_PCT:-5}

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

# A partial run keeps its artifacts and exits 3. The reasons are written to
# meta.json right away, because the rollup has to say why a run was left out
# of the medians instead of silently dropping it.
bench_partial() { # reason
  local joined= reason
  BENCH_RUN_STATUS=partial
  BENCH_PARTIAL_REASONS+=("$1")
  bench_warn "partial run: $1"
  # One reason was just appended, so the array is never empty here.
  for reason in "${BENCH_PARTIAL_REASONS[@]}"; do
    if [ -z "$joined" ]; then joined=$reason; else joined="$joined; $reason"; fi
  done
  bench_meta_set partial_reasons "$joined"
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
  if [ "$BENCH_TRANSPORT" = ssh ]; then
    DOCKER=("$BENCH_DIR/lib/ssh_docker.sh")
  elif [ -n "$BENCH_DOCKER_CONTEXT" ]; then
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
  if [ "$BENCH_TRANSPORT" = ssh ]; then bench_require_cmd ssh; else bench_require_cmd docker; fi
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

bench_event() { # name [detail] [epoch]
  local name=$1 detail=${2:-} epoch=${3:-} safe
  if [ -z "${BENCH_RUN_DIR:-}" ] || [ ! -d "$BENCH_RUN_DIR" ]; then return 0; fi
  if [ -z "$epoch" ]; then epoch=$(bench_event_time); fi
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

# The endpoint the docker CLI would actually talk to: a context carries its
# own endpoint, and DOCKER_HOST is the endpoint when no context is selected.
# `docker context inspect` reads local context metadata only (no daemon
# round-trip), so an unreachable stand cannot make lock acquisition hang.
bench_docker_endpoint() {
  local endpoint=
  if [ "$BENCH_TRANSPORT" = ssh ]; then
    printf 'ssh:%s' "${BENCH_SSH_HOST_CLIENT:-unset}"
    return 0
  fi
  if [ -n "${BENCH_DOCKER_CONTEXT:-}" ]; then
    if command -v docker >/dev/null 2>&1; then
      endpoint=$(docker context inspect "$BENCH_DOCKER_CONTEXT" --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)
    fi
    if [ -z "$endpoint" ]; then endpoint="context:$BENCH_DOCKER_CONTEXT"; fi
  else
    endpoint=${DOCKER_HOST:-unix:///var/run/docker.sock}
  fi
  printf '%s' "$endpoint"
}

# The lock identity is the daemon endpoint plus the container names, not the
# --context argument: driving one daemon through `--context homelab` and
# through `DOCKER_HOST=<that context's endpoint>` has to produce the same
# lock, otherwise two runs over one stand never see each other. The cksum
# suffixes keep the name unique after the readable part is truncated.
bench_lock_scope() {
  local endpoint containers slug tag sum
  endpoint=$(bench_docker_endpoint)
  containers="${BENCH_SOURCE_CONTAINER},${BENCH_REPLICA_CONTAINER},${BENCH_CLIENT_CONTAINER},${BENCH_PROXYSQL_CONTAINER}"
  # cksum over the full identity keeps two stands on one daemon apart even
  # when the readable part is truncated.
  sum=$(printf 'endpoint=%s;containers=%s' "$endpoint" "$containers" | cksum | awk '{print $1}')
  slug=$(bench_slug "$endpoint")
  slug=${slug:0:40}
  slug=${slug%-}
  tag=$(bench_slug "$BENCH_CLIENT_CONTAINER")
  tag=${tag:0:20}
  tag=${tag%-}
  printf 'stand-%s-%s-%s' "$slug" "$tag" "$sum"
}

bench_lock_file() {
  printf '%s/%s.lock' "$BENCH_LOCK_DIR" "$(bench_lock_scope)"
}

bench_lock_owner_value() { # owner_file key
  local file=$1 key=$2 value=
  if [ -r "$file" ]; then
    value=$(sed -n "s/^$key: //p" "$file" | head -n 1)
  fi
  printf '%s' "$value"
}

# Process start time (locale-dependent but stable on one host), used to tell a
# live owner from a recycled PID.
bench_process_start() { # pid
  ps -o lstart= -p "$1" 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' || true
}

# A random token written into the owner file. It is the only proof that the
# lock directory still belongs to this process: two runs can share a PID only
# by accident, but after a --force takeover the old owner would otherwise
# remove the new owner's lock when it eventually finishes.
bench_lock_token_new() {
  local token=
  if [ -r /dev/urandom ] && command -v od >/dev/null 2>&1; then
    token=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  fi
  if [ -z "$token" ]; then
    token="$(bench_now_int)-$$-${RANDOM:-0}"
  fi
  printf '%s' "$token"
}

bench_lock_write_owner() { # lock dir
  {
    printf 'pid: %s\n' "$$"
    printf 'host: %s\n' "$(hostname 2>/dev/null || printf 'unknown')"
    printf 'started_at: %s\n' "$(bench_iso_utc)"
    printf 'process_started_at: %s\n' "$(bench_process_start $$)"
    printf 'token: %s\n' "${BENCH_LOCK_TOKEN:-}"
    printf 'label: %s\n' "${BENCH_LABEL:-<unset>}"
    printf 'command: %s\n' "${BENCH_COMMAND_LINE:-$0}"
  } >"$1/owner" 2>/dev/null || true
}

bench_lock_holder_state() { # owner_file -> alive | dead | unknown
  local file=$1 pid host now_host recorded current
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
  # kill -0 reports EPERM (a live process owned by another user) exactly like
  # ESRCH, so a run of another user used to look dead and was taken over. ps
  # sees the process either way.
  if command -v ps >/dev/null 2>&1; then
    if ! ps -p "$pid" >/dev/null 2>&1; then printf 'dead'; return 0; fi
  elif ! kill -0 "$pid" 2>/dev/null; then
    printf 'dead'
    return 0
  fi
  # A PID recycled by an unrelated process would keep a dead run's lock alive
  # forever; compare the process start time recorded in the owner file.
  recorded=$(bench_lock_owner_value "$file" process_started_at)
  if [ -n "$recorded" ]; then
    current=$(bench_process_start "$pid")
    if [ -n "$current" ] && [ "$current" != "$recorded" ]; then
      printf 'dead'
      return 0
    fi
  fi
  printf 'alive'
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

# Move a stale or forced lock out of the way with one atomic rename instead of
# `rm -rf` + `mkdir`: two processes that both decide to take over cannot both
# become the owner, because only one rename succeeds and only the mkdir after
# it can win (the loser sees a live owner and exits 75).
bench_lock_take_over() { # dir
  local dir=$1 stale
  stale="$dir.stale.$$"
  rm -rf -- "$stale" 2>/dev/null || true
  mv -- "$dir" "$stale" 2>/dev/null || return 1
  rm -rf -- "$stale" 2>/dev/null || true
  mkdir "$dir" 2>/dev/null
}

# Leftovers of a takeover that was itself killed between the rename and the
# rm. The current owner is the only writer, so reaping is safe.
bench_lock_reap_stale() { # dir
  local dir=$1 stale
  for stale in "$dir".stale.*; do
    [ -e "$stale" ] || continue
    rm -rf -- "$stale" 2>/dev/null || true
  done
}

bench_lock_acquire() { # force
  local force=${1:-0} lock dir owner state
  lock=$(bench_lock_file)
  dir="$lock.d"
  owner="$dir/owner"
  mkdir -p "$BENCH_LOCK_DIR" || bench_die "cannot create the lock directory $BENCH_LOCK_DIR"
  BENCH_LOCK_PATH=$lock
  BENCH_LOCK_HELD=0
  BENCH_LOCK_TOKEN=$(bench_lock_token_new)
  if mkdir "$dir" 2>/dev/null; then
    bench_lock_reap_stale "$dir"
  else
    state=$(bench_lock_holder_state "$owner")
    case $state in
      alive)
        bench_lock_busy alive "$owner" "$lock"
        ;;
      dead)
        bench_log "taking over a stale bench lock left by a dead process ($dir)"
        bench_lock_take_over "$dir" || bench_lock_busy dead "$owner" "$lock"
        bench_lock_reap_stale "$dir"
        ;;
      *)
        if [ "$force" -eq 1 ]; then
          bench_log "taking over the bench lock at $dir (--force)"
          bench_lock_take_over "$dir" || bench_lock_busy forced "$owner" "$lock"
          bench_lock_reap_stale "$dir"
        else
          bench_lock_busy unknown "$owner" "$lock"
        fi
        ;;
    esac
  fi
  BENCH_LOCK_HELD=1
  bench_lock_write_owner "$dir"
  if [ -z "$(bench_lock_owner_value "$owner" pid)" ]; then
    rm -rf -- "$dir"
    BENCH_LOCK_HELD=0
    bench_die "cannot record the lock owner in $owner"
  fi
}

# The lock directory is removed only when the owner file still carries this
# process' PID and token. After a --force takeover the stand belongs to another
# run: deleting its lock here would let a third run start next to it.
bench_lock_release() {
  local dir owner pid token
  if [ "${BENCH_LOCK_HELD:-0}" -ne 1 ] || [ -z "${BENCH_LOCK_PATH:-}" ]; then
    return 0
  fi
  dir="${BENCH_LOCK_PATH}.d"
  owner="$dir/owner"
  BENCH_LOCK_HELD=0
  if [ ! -d "$dir" ]; then
    BENCH_LOCK_PATH=
    return 0
  fi
  if [ -r "$owner" ]; then
    pid=$(bench_lock_owner_value "$owner" pid)
    token=$(bench_lock_owner_value "$owner" token)
    if [ "$pid" != "$$" ] || [ "$token" != "${BENCH_LOCK_TOKEN:-}" ]; then
      bench_log "not releasing $dir: it belongs to another run now (owner pid ${pid:-?}); this run lost the lock to --force"
      BENCH_LOCK_PATH=
      return 0
    fi
  else
    bench_warn "the lock owner file $owner is gone; removing $dir, which this process still created"
  fi
  rm -rf -- "$dir" 2>/dev/null || true
  bench_lock_reap_stale "$dir"
  BENCH_LOCK_PATH=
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

bench_flag_value() {
  case ${1^^} in
    1 | TRUE | ON) echo ON ;;
    0 | FALSE | OFF) echo OFF ;;
    *) printf '%s\n' "${1^^}" ;;
  esac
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
  BENCH_CDC_TOUCHED=1
  if ! bench_replica_sql "SET GLOBAL $name=$value" >/dev/null; then
    bench_warn "replica refused SET GLOBAL $name=$value"
    return 1
  fi
  local now
  now=$(bench_cdc_setting "$name" 2>/dev/null || true)
  if [ "$(bench_flag_value "$now")" != "$(bench_flag_value "$value")" ]; then
    bench_warn "replica reports $name=$now after SET GLOBAL $name=$value"
    return 1
  fi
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

bench_status_get() {
  awk -F '\t' -v n="$2" 'tolower($1) == tolower(n) && !found { print $2; found = 1 }' <<<"$1"
}

bench_cdc_release_hold() {
  local sent returned server released now
  sent=$(bench_event_time)
  BENCH_CDC_TOUCHED=1
  if ! server=$(bench_replica_sql 'SET GLOBAL duckdb_cdc_apply_hold=OFF; SELECT UNIX_TIMESTAMP(NOW(6))'); then
    bench_warn 'replica refused SET GLOBAL duckdb_cdc_apply_hold=OFF'
    return 1
  fi
  returned=$(bench_event_time)
  released=$(python3 - "$sent" "$returned" "$server" <<'PY'
import sys
sent, returned = float(sys.argv[1]), float(sys.argv[2])
try:
    server = float(sys.argv[3].split()[-1])
except (IndexError, ValueError):
    server = returned
print('%.6f' % min(max(server, sent), max(sent, returned)))
PY
  )
  bench_event release_sent '' "$sent"
  bench_event release '' "$released"
  now=$(bench_cdc_setting duckdb_cdc_apply_hold 2>/dev/null || true)
  if [ "$(bench_flag_value "$now")" != OFF ]; then
    bench_warn "replica reports duckdb_cdc_apply_hold=$now after SET GLOBAL duckdb_cdc_apply_hold=OFF"
    return 1
  fi
  bench_log 'replica: SET GLOBAL duckdb_cdc_apply_hold=OFF'
}

bench_source_head() {
  local row
  row=$(bench_source_sql 'SHOW MASTER STATUS' 2>/dev/null) || return 1
  row=$(awk -F '\t' 'NR == 1 && $1 ~ /^[A-Za-z0-9._-]+$/ && $2 ~ /^[0-9]+$/ { print $1 "\t" $2 }' <<<"$row")
  [ -n "$row" ] || return 1
  printf '%s\n' "$row"
}

bench_source_tail_idle() {
  local file=$1 position=$2 rows
  case $file in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case $position in ''|*[!0-9]*) return 1 ;; esac
  rows=$(bench_source_sql "SHOW BINLOG EVENTS IN '$file' FROM $position LIMIT 200" 2>/dev/null) || return 1
  awk -F '\t' '$3 == "Gtid" { busy = 1 } END { exit((busy || NR >= 200) ? 1 : 0) }' <<<"$rows"
}

BENCH_CDC_GATE=
BENCH_CDC_GATE_DETAIL=
BENCH_HEAD_STALL_SECONDS=${BENCH_HEAD_STALL_SECONDS:-30}

bench_cdc_wait_caught_up() { # timeout_seconds [applied|received]
  local timeout=${1:-300} mode=${2:-applied} deadline snapshot state backlog buffered applied received
  local rfile rpos head hfile hpos at_head done signature previous quiet_since now stable
  deadline=$(( $(bench_now_int) + timeout ))
  previous=
  quiet_since=
  stable=0
  BENCH_CDC_GATE=timeout
  BENCH_CDC_GATE_DETAIL=
  while :; do
    snapshot=$(bench_cdc_status 2>/dev/null || true)
    state=$(bench_status_get "$snapshot" Duckdb_cdc_state)
    if [ "$state" = "ERROR" ]; then
      bench_die "CDC is in ERROR state: $(bench_status_get "$snapshot" Duckdb_cdc_error)"
    fi
    if [ "$state" = "STOPPED" ]; then
      bench_die 'CDC stopped during the run; the measurement is invalid'
    fi
    backlog=$(bench_status_get "$snapshot" "$(bench_cdc_backlog_name)")
    case $backlog in
      ''|*[!0-9]*) bench_die "the replica returned an unusable backlog value ('$backlog'); refusing to treat a missing backlog as zero" ;;
    esac
    buffered=$(bench_status_get "$snapshot" Duckdb_cdc_buffered_records)
    case $buffered in ''|*[!0-9]*) buffered=0 ;; esac
    applied=$(bench_status_get "$snapshot" Duckdb_cdc_applied)
    received=$(bench_status_get "$snapshot" Duckdb_cdc_received)
    rfile=$(bench_status_get "$snapshot" Duckdb_cdc_received_file)
    rpos=$(bench_status_get "$snapshot" Duckdb_cdc_received_position)
    head=$(bench_source_head || true)
    hfile=${head%%$'\t'*}
    hpos=${head##*$'\t'}
    done=0
    if [ "$mode" = received ]; then
      if [ "$buffered" -eq 0 ]; then done=1; fi
    elif [ "$state" = "RUNNING" ] && [ "$backlog" -eq 0 ] && [ "$buffered" -eq 0 ]; then
      case "$applied|$received" in
        *[!0-9\|]*|'|'*|*'|') done=1 ;;
        *) if [ "$applied" -ge "$received" ]; then done=1; fi ;;
      esac
    fi
    signature="$state|$backlog|$buffered|$applied|$received|$rfile|$rpos|$head"
    BENCH_CDC_GATE_DETAIL="state=${state:-?} backlog=$backlog buffered=$buffered reader=${rfile:-?}:${rpos:-?} source=${hfile:-?}:${hpos:-?}"
    case $rpos in ''|*[!0-9]*) rfile= ;; esac
    if [ -n "$rfile" ] && [ -n "$head" ]; then
      at_head=
      if [ "$rfile" = "$hfile" ] && [ "$rpos" -eq "$hpos" ]; then
        at_head=head
      elif [ "$rfile" = "$hfile" ] && [ "$rpos" -lt "$hpos" ] && [ "$done" -eq 1 ] && bench_source_tail_idle "$rfile" "$rpos"; then
        at_head=tail
      fi
      if [ -n "$at_head" ] && [ "$done" -eq 1 ]; then
        BENCH_CDC_GATE=$at_head
        return 0
      fi
      now=$(bench_now_int)
      if [ "$mode" = applied ] && [ "$done" -eq 1 ] && [ "$signature" = "$previous" ]; then
        if [ -z "$quiet_since" ]; then quiet_since=$now; fi
        if [ $((now - quiet_since)) -ge "$BENCH_HEAD_STALL_SECONDS" ]; then
          BENCH_CDC_GATE=stalled
          bench_warn "the reader stays behind the source binlog head and nothing moves ($BENCH_CDC_GATE_DETAIL)"
          return 2
        fi
      else
        quiet_since=
      fi
    else
      if [ "$done" -eq 1 ] && [ "$signature" = "$previous" ]; then
        stable=$((stable + 1))
      else
        stable=0
      fi
      if [ "$stable" -ge 2 ]; then
        BENCH_CDC_GATE=unverified
        return 0
      fi
    fi
    previous=$signature
    if [ "$(bench_now_int)" -ge "$deadline" ]; then
      bench_warn "CDC did not reach the source binlog head within ${timeout}s ($BENCH_CDC_GATE_DETAIL)"
      return 1
    fi
    sleep 1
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

# sysbench generates ids 1..--table-size, so a fixture that is smaller than the
# requested size turns every UPDATE and point SELECT for the missing ids into a
# no-op: TPS keeps looking normal while the work and the binlog volume shrink.
# A larger fixture is only a subset workload. Never let either pass silently.
bench_fixture_size_verdict() { # measured requested -> ok | short | long | unknown
  local measured=$1 requested=$2 low high
  case $measured in ''|*[!0-9]*) printf 'unknown'; return 0 ;; esac
  case $requested in ''|*[!0-9]*) printf 'unknown'; return 0 ;; esac
  low=$(( requested - requested * BENCH_FIXTURE_TOLERANCE_PCT / 100 ))
  high=$(( requested + requested * BENCH_FIXTURE_TOLERANCE_PCT / 100 ))
  if [ "$measured" -lt "$low" ]; then printf 'short'; return 0; fi
  if [ "$measured" -gt "$high" ]; then printf 'long'; return 0; fi
  printf 'ok'
}

bench_check_fixture_size() { # requested
  local requested=$1 measured=${BENCH_FIXTURE_ROWS:-} verdict
  verdict=$(bench_fixture_size_verdict "$measured" "$requested")
  case $verdict in
    ok)
      bench_meta_set fixture_consistent 1
      bench_log "fixture size matches --table-size $requested (sbtest1: $measured rows)"
      ;;
    short)
      bench_meta_set fixture_consistent 0
      bench_die "the source fixture has $measured rows in sbtest1 but --table-size $requested was requested: sysbench would update ids that do not exist, so the documented load (and the binlog the CDC reads) would be smaller. Pass --table-size $measured, or rebuild the fixture with --force-fixture --table-size $requested."
      ;;
    long)
      bench_meta_set fixture_consistent 0
      bench_partial "the source fixture has $measured rows in sbtest1, more than --table-size $requested: sysbench touches only ids 1..$requested, so the measured load is a subset of the fixture (pass --table-size $measured, or rebuild)"
      ;;
    *)
      bench_meta_set fixture_consistent unknown
      bench_warn 'cannot verify --table-size against the source fixture: the sbtest1 row count is unknown'
      ;;
  esac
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
    || bench_sysbench_failed "$out" "$rate"
  BENCH_SYSBENCH_ACTIVE=0
}

bench_sysbench_failed() { # out rate
  BENCH_SYSBENCH_ACTIVE=0
  if [ "$2" -gt 0 ] && grep -q 'event queue is full' "$1"; then
    bench_meta_set ceiling_hit 1
    bench_partial "rate $2 tx/s is above what the source delivers: sysbench stopped with 'The event queue is full' (ceiling), see $1"
    if [ "${BENCH_CEILING_NONFATAL:-0}" = 1 ]; then return 0; fi
    exit 3
  fi
  bench_die "sysbench failed, see $1"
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
  while IFS=$'\t' read -r id active; do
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

# rule_id=90 is reserved for the temporary catch-all that scenario D installs
# (^SELECT -> the DuckDB hostgroup, apply=1). A run that is killed with SIGKILL
# cannot remove it, and every later scenario C would then send the whole OLTP
# stream to the replica while the routing check (which looks at the report
# queries only) still reports success. Both --check and the preflight look for
# it by this id.
bench_proxy_rule90_state() { # active | inactive | absent | unknown
  local rows active
  rows=$(bench_proxy_sql "SELECT rule_id, active FROM runtime_mysql_query_rules WHERE rule_id=90" 2>/dev/null) || { printf 'unknown'; return 0; }
  rows=$(printf '%s' "$rows" | tr -d '\r')
  if [ -z "$rows" ]; then printf 'absent'; return 0; fi
  active=$(printf '%s\n' "$rows" | tail -n 1 | awk -F '\t' '{print $2}')
  case $active in
    1) printf 'active' ;;
    0) printf 'inactive' ;;
    *) printf 'unknown' ;;
  esac
}

bench_proxy_catchall_active() {
  [ "$(bench_proxy_rule90_state)" = active ]
}

# The snapshot has to outlive the artifact directory: --force-label removes
# <artifacts>/<label>, and after a killed run that snapshot is the only record
# of the rules the stand had before the harness touched them.
bench_proxy_rules_snapshot_persist() { # source_tsv
  local source=$1 dir out
  dir="$BENCH_STATE_DIR/proxy-rules"
  if ! mkdir -p "$dir" 2>/dev/null; then
    bench_warn "cannot create $dir; the ProxySQL rule snapshot stays only in the run directory"
    return 1
  fi
  out="$dir/before-$(date +%Y%m%d-%H%M%S).tsv"
  if ! cp -- "$source" "$out" 2>/dev/null; then
    bench_warn "cannot copy the ProxySQL rule snapshot to $out"
    return 1
  fi
  cp -- "$source" "$dir/before-latest.tsv" 2>/dev/null || true
  printf '%s' "$out"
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
