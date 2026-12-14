#!/usr/bin/env bash
# Shared helpers for the local stand scripts. Sourced, never executed.
#
# The caller sets STAND_DIR to the local/ directory before sourcing this file.
# DOCKER_CONTEXT, when non-empty, is the effective --context of the caller.
#
# What lives here:
#   * the stand identity (COMPOSE_PROJECT_NAME) and an ownership guard that
#     keeps two clones from taking over each other's project;
#   * a lock outside the clone, keyed by project and Docker context, so two
#     clones with the same project serialise instead of racing;
#   * atomic temporary-file bookkeeping with one cleanup trap.
#
# Bash 3.2 compatible on purpose: macOS ships /bin/bash 3.2.
# shellcheck shell=bash

stand_tmpfiles=''
stand_lockdir=''
stand_lock_owned=0
stand_cleanup_installed=0

stand_die() {
  echo "$*" >&2
  exit 1
}

stand_warn() {
  echo "warning: $*" >&2
}

# docker with the context of the caller, when one was selected.
stand_dk() {
  if [ -n "${DOCKER_CONTEXT:-}" ]; then
    docker --context "$DOCKER_CONTEXT" "$@"
  else
    docker "$@"
  fi
}

stand_cleanup() {
  local f pidfile
  if [ -n "$stand_lockdir" ] && [ "$stand_lock_owned" -eq 1 ]; then
    pidfile="$stand_lockdir/pid"
    rm -f "$pidfile" 2>/dev/null || true
    rmdir "$stand_lockdir" 2>/dev/null || true
  fi
  if [ -n "$stand_tmpfiles" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      rm -f "$f" 2>/dev/null || true
    done <<EOF
$stand_tmpfiles
EOF
  fi
}

# One EXIT/INT/TERM trap for every temporary file and the lock directory.
stand_trap_install() {
  [ "$stand_cleanup_installed" -eq 1 ] && return 0
  stand_cleanup_installed=1
  trap 'stand_cleanup' EXIT
  trap 'stand_cleanup; exit 130' INT
  trap 'stand_cleanup; exit 143' TERM
}

# stand_tmp <dir> <prefix>: an empty file whose removal is part of cleanup.
# It sets STAND_TMP_FILE instead of printing the path: a command substitution
# would update the cleanup list in a subshell and the file would survive a
# failed run (that is exactly what left ".env.XXXXXX" files behind before).
stand_tmp() {
  local dir=$1 prefix=$2 file
  file=$(mktemp "$dir/$prefix.XXXXXX") || stand_die "cannot create a temporary file in $dir"
  stand_tmpfiles="$stand_tmpfiles
$file"
  STAND_TMP_FILE=$file
}

# Forget a temporary file that was renamed into place (or removed) already.
stand_tmp_done() {
  local done_file=$1 kept='' f
  if [ -z "$stand_tmpfiles" ]; then
    return 0
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ "$f" = "$done_file" ]; then
      continue
    fi
    kept="$kept
$f"
  done <<EOF
$stand_tmpfiles
EOF
  stand_tmpfiles=$kept
}

# stand_env_value <key> [file]: the value of KEY in local/.env, or empty.
stand_env_value() {
  local key=$1 file=${2:-$STAND_DIR/.env}
  [ -f "$file" ] || return 0
  sed -n "s/^${key}=//p" "$file" 2>/dev/null | head -1
}

# The stand identity: environment, then local/.env, then the historical name.
stand_project_name() {
  local project=${COMPOSE_PROJECT_NAME:-}
  if [ -z "$project" ]; then
    project=$(stand_env_value COMPOSE_PROJECT_NAME)
  fi
  if [ -z "$project" ]; then
    project=cdc-bench
  fi
  case "$project" in
    [a-z0-9]*) ;;
    *) stand_die "invalid COMPOSE_PROJECT_NAME '$project': it must start with a lowercase letter or a digit" ;;
  esac
  case "$project" in
    *[!a-z0-9_-]*) stand_die "invalid COMPOSE_PROJECT_NAME '$project': only lowercase letters, digits, '-' and '_' are allowed" ;;
  esac
  printf '%s\n' "$project"
}

# Part of the lock name: the daemon is part of what the lock protects.
stand_context_key() {
  local ctx=${DOCKER_CONTEXT:-default}
  printf '%s' "$ctx" | tr -c 'A-Za-z0-9_.-' '_'
}

# Lock for one project on one daemon. It deliberately lives outside the clone:
# a per-clone lock (the previous design) does not keep two worktrees of the
# same project apart, and those share container names and data volumes.
stand_lock() {
  local project=$1 what=${2:-stand} key ctxkey file lockdir pid
  if [ "${STAND_LOCK_HELD:-0}" = 1 ]; then
    return 0
  fi
  key=$(printf '%s' "$project" | tr -c 'A-Za-z0-9_.-' '_')
  ctxkey=$(stand_context_key)
  file="${TMPDIR:-/tmp}/cdc-bench-stand-${key}-${ctxkey}.lock"
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$file" || stand_die "cannot open the lock file $file"
    if ! flock -n 9; then
      stand_die "another local/ script is running for project '$project': $file"
    fi
  else
    lockdir="$file.d"
    if ! mkdir "$lockdir" 2>/dev/null; then
      pid=$(cat "$lockdir/pid" 2>/dev/null || true)
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        stand_die "another local/ script is running (pid $pid): $lockdir"
      fi
      stand_warn "removing the stale lock of a killed $what run"
      rm -f "$lockdir/pid" 2>/dev/null || true
      rmdir "$lockdir" 2>/dev/null || true
      mkdir "$lockdir" 2>/dev/null || stand_die "cannot create the lock $lockdir"
    fi
    printf '%s\n' "$$" > "$lockdir/pid"
    stand_lockdir=$lockdir
    stand_lock_owned=1
  fi
  STAND_LOCK_HELD=1
  export STAND_LOCK_HELD
  stand_trap_install
}

# stand_env_upsert <key> <value>: atomic update of local/.env, mode 600.
stand_env_upsert() {
  local key=$1 value=$2 tmp file line found=0
  file="$STAND_DIR/.env"
  stand_tmp "$STAND_DIR" .env
  tmp=$STAND_TMP_FILE
  : > "$tmp"
  if [ -f "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$key="*)
          printf '%s=%s\n' "$key" "$value" >> "$tmp"
          found=1
          ;;
        *)
          printf '%s\n' "$line" >> "$tmp"
          ;;
      esac
    done < "$file"
  fi
  if [ "$found" -eq 0 ]; then
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  chmod 600 "$tmp"
  mv "$tmp" "$file"
  stand_tmp_done "$tmp"
}

# Refuse to act on a compose project that belongs to another clone.
#
# The project name, the container names and the data volumes are daemon-wide.
# Without this check a second clone with the same (default) project silently
# recreates the first stand, and "down --volumes" there deletes its data.
stand_assert_owner() {
  local project=$1 force=$2 action=$3 owner here here_real suffix name
  name=$(stand_dk ps -a --filter "label=com.docker.compose.project=$project" --format '{{.Names}}' 2>/dev/null | head -1) || true
  [ -n "$name" ] || return 0
  owner=$(stand_dk inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$name" 2>/dev/null || true)
  [ -n "$owner" ] || return 0
  # Docker Compose records the path it was given; compare both the logical and
  # the resolved form so a symlinked checkout is not reported as a foreign clone.
  here=$(cd "$STAND_DIR" && pwd)/compose.yaml
  here_real=$(cd "$STAND_DIR" && pwd -P)/compose.yaml
  case ",$owner," in
    *",$here,"*|*",$here_real,"*) return 0 ;;
  esac
  if [ "$force" -eq 1 ]; then
    stand_warn "project '$project' belongs to another clone ($owner); continuing because of --force"
    return 0
  fi
  suffix=$(basename "$(cd "$STAND_DIR/.." && pwd)")
  suffix=$(printf '%s' "$suffix" | tr -c 'A-Za-z0-9_-' '_')
  {
    echo "the compose project '$project' already runs containers created from another clone:"
    echo "  there: $owner"
    echo "  here:  $here"
    echo
    echo "One project means one set of container names and one set of data"
    echo "volumes, so '$action' here would hit the stand that lives there."
    echo "Run this clone as a stand of its own instead:"
    echo
    echo "  COMPOSE_PROJECT_NAME=${project}-${suffix} ./local/up.sh"
    echo
    echo "The name is stored in local/.env, so later scripts find the stand."
    echo "To take over the existing project anyway (after stopping that stand),"
    echo "add --force."
  } >&2
  exit 1
}
