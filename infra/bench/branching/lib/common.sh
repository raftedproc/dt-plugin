#!/usr/bin/env bash
# Shared helpers for the branching benchmark harness (bench/branching).
#
# The file is sourced by prepare_fs.sh, check_env.sh, run_branch_bench.sh and
# dry_run.sh; it never runs a scenario on its own. Every command that changes
# the system goes through mb_run(), so --dry-run stays honest by construction:
# a phase cannot silently touch the disk because one call forgot the flag.
#
# Everything the harness creates lives under one root (default
# /var/tmp/mdb-branch-bench):
#
#   .mdb-branch-bench-root    marker file; without it nothing is deleted
#   state/fs.env              what prepare_fs.sh created (image, loop, mount)
#   images/<fs>-<size>g.img   preallocated loop image
#   mnt/<fs>-<size>g/         mountpoint of that image (lab/, datadir/, dumps/)
#   locks/bench.lock          flock: only one scenario at a time
#   tmp/                      scratch files, always named mdb-*
#
# shellcheck shell=bash

MDB_BENCH_VERSION="0.1.0"

MDB_BENCH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
MDB_REPO_ROOT=$(cd "$MDB_BENCH_DIR/../.." && pwd)

MDB_DEFAULT_ROOT=${MDB_DEFAULT_ROOT:-/var/tmp/mdb-branch-bench}
MDB_ARTIFACTS_ROOT=${MDB_ARTIFACTS_ROOT:-"$MDB_REPO_ROOT/local/artifacts/branching"}
MDB_ROOT_MARKER=.mdb-branch-bench-root
MDB_MARKER_TEXT="mdb-branch-bench root v1"
MDB_FS_LABEL=mdb-bench
MDB_MAX_LAB_PATH_BYTES=48

# Defaults mirror the branchctl defaults; the run script can override them.
MDB_BRANCHCTL=${MDB_BRANCHCTL:-}
MDB_SERVER=${MDB_SERVER:-/usr/sbin/mariadbd}
MDB_INSTALL_DB=${MDB_INSTALL_DB:-/usr/bin/mariadb-install-db}
MDB_CLIENT=${MDB_CLIENT:-/usr/bin/mariadb}
MDB_USER=${MDB_USER:-mysql}

MDB_ROOT=$MDB_DEFAULT_ROOT
MDB_DRY_RUN=0
MDB_VERBOSE=0
MDB_LABEL=
MDB_FS=
MDB_SIZE_GIB=
MDB_RUN=0
MDB_KEEP=0
MDB_CSV=
MDB_RUN_LOG=
MDB_ARTIFACT_DIR=
MDB_CLEANUP_DONE=0

# ---------------------------------------------------------------- logging

mb_log() {
  local ts stamp
  ts=$(date +%H:%M:%S)
  printf "[%s] %s\n" "$ts" "$*" >&2
  if [ -n "${MDB_RUN_LOG:-}" ]; then
    stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    printf "%s %s\n" "$stamp" "$*" >>"$MDB_RUN_LOG" 2>/dev/null || true
  fi
}

mb_debug() {
  if [ "${MDB_VERBOSE:-0}" -eq 1 ]; then mb_log "debug: $*"; fi
}

mb_warn() { mb_log "warning: $*"; }

mb_die() {
  mb_log "error: $*"
  exit 1
}

mb_usage_error() {
  printf "%s: %s\n" "${0##*/}" "$*" >&2
  printf "Try --help for usage.\n" >&2
  exit 2
}

# --------------------------------------------------------------- arguments

mb_require_uint() {
  local value=$1 name=$2
  case $value in
    ""|*[!0-9]*) mb_usage_error "$name must be a non-negative integer (got $value)" ;;
  esac
}

mb_require_positive() {
  local value=$1 name=$2
  mb_require_uint "$value" "$name"
  if [ "$value" -eq 0 ]; then mb_usage_error "$name must be greater than zero"; fi
}

mb_require_range() { # value name min max
  local value=$1 name=$2 min=$3 max=$4
  mb_require_positive "$value" "$name"
  if [ "$value" -lt "$min" ] || [ "$value" -gt "$max" ]; then
    mb_usage_error "$name must be between $min and $max (got $value)"
  fi
}

mb_require_choice() { # value name allowed...
  local value=$1 name=$2
  shift 2
  local allowed
  for allowed in "$@"; do
    if [ "$value" = "$allowed" ]; then return 0; fi
  done
  mb_usage_error "$name must be one of: $* (got $value)"
}

mb_require_cmd() {
  local cmd=$1 hint=${2:-}
  if ! command -v "$cmd" >/dev/null 2>&1; then
    if [ -n "$hint" ]; then mb_die "required command not found: $cmd ($hint)"; fi
    mb_die "required command not found: $cmd"
  fi
}

mb_require_label() {
  local label=${1:-}
  case $label in
    "") mb_usage_error "--label must not be empty" ;;
    .|..) mb_usage_error "--label must not be $label" ;;
    *[!A-Za-z0-9._-]*) mb_usage_error "--label must match [A-Za-z0-9._-] (got $label)" ;;
  esac
  if [ "${#label}" -gt 64 ]; then mb_usage_error "--label is longer than 64 characters"; fi
}

mb_require_root() {
  if [ "$(id -u)" -eq 0 ]; then return 0; fi
  printf "%s: needs root for loop devices, mounts and branchctl; run: sudo bash %s ...\n" \
    "${0##*/}" "$0" >&2
  exit 1
}

mb_require_linux() {
  case $(uname -s) in
    Linux) return 0 ;;
    *) mb_die "this harness runs on Linux only (loop devices, mounts, branchctl); host is $(uname -s)" ;;
  esac
}

# ------------------------------------------------------------------- clock

# EPOCHREALTIME is a bash 5.0 built-in (microseconds, no fork). The host's
# `date` is uutils coreutils 0.12, whose +%s%3N intermittently jumps backwards
# (seen -685 ms), which produced negative durations in metrics; it is not used.
# Older bash falls back to python3; values stay integer milliseconds either way.
mb_now_ms() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    local t=${EPOCHREALTIME}
    printf '%s\n' "$(( ${t%.*} * 1000 + 10#${t#*.} / 1000 ))"
    return 0
  fi
  python3 -c "import time; print(int(time.time() * 1000))"
}

mb_elapsed_ms() { # start_ms
  local start=$1 now
  now=$(mb_now_ms)
  printf "%s\n" "$((now - start))"
}

# ---------------------------------------------------------------- dry run

mb_is_dry() {
  if [ "${MDB_DRY_RUN:-0}" -eq 1 ]; then return 0; fi
  return 1
}

mb_quote() {
  local out="" arg
  for arg in "$@"; do
    out="$out$(printf "%q" "$arg") "
  done
  printf "%s" "${out% }"
}

# The only way the harness starts a command. In dry-run it prints the exact
# argv it would have executed and returns success.
mb_run() {
  if mb_is_dry; then
    printf "DRY: %s\n" "$(mb_quote "$@")"
    return 0
  fi
  if [ "${MDB_VERBOSE:-0}" -eq 1 ]; then mb_log "+ $(mb_quote "$@")"; fi
  "$@"
}

mb_run_as_user() { # user cmd...
  local user=$1
  shift
  case ${MDB_RUNAS:-runuser} in
    runuser) mb_run runuser -u "$user" -- "$@" ;;
    setpriv) mb_run setpriv --reuid "$user" --regid "$user" --clear-groups -- "$@" ;;
    *) mb_die "unsupported MDB_RUNAS=${MDB_RUNAS:-}; expected runuser or setpriv" ;;
  esac
}

# ------------------------------------------------------------------ paths

# realpath semantics for paths that may not exist yet. python3 is a hard
# dependency of the harness, and unlike "readlink -m" it behaves the same on
# GNU and BSD userlands.
mb_canonical_path() { # path (may not exist)
  python3 -c "import os,sys; print(os.path.realpath(sys.argv[1]))" "$1"
}

mb_root_canonical() { mb_canonical_path "$MDB_ROOT"; }

mb_path_under() { # path base
  local path=$1 base=$2
  if [ "$path" = "$base" ]; then return 0; fi
  case $path in
    "$base"/*) return 0 ;;
  esac
  return 1
}

mb_require_marker() {
  local marker="$MDB_ROOT/$MDB_ROOT_MARKER"
  if [ ! -f "$marker" ]; then
    mb_die "refusing to use $MDB_ROOT: no $MDB_ROOT_MARKER marker, so it was not created by this harness"
  fi
  if [ "$(cat "$marker" 2>/dev/null)" != "$MDB_MARKER_TEXT" ]; then
    mb_die "refusing to use $MDB_ROOT: marker contents are not $MDB_MARKER_TEXT"
  fi
}

mb_init_root() {
  local marker="$MDB_ROOT/$MDB_ROOT_MARKER"
  if [ "$MDB_DRY_RUN" -eq 1 ]; then
    printf "DRY: mkdir -p %s/{state,images,mnt,locks,tmp}\n" "$MDB_ROOT"
    printf "DRY: write marker %s\n" "$marker"
    return 0
  fi
  if [ -e "$MDB_ROOT" ] && [ ! -f "$marker" ]; then
    if [ -n "$(find "$MDB_ROOT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
      mb_die "refusing to use existing non-empty $MDB_ROOT: it carries no marker file"
    fi
    rmdir "$MDB_ROOT" 2>/dev/null || true
  fi
  mkdir -p "$MDB_ROOT/state" "$MDB_ROOT/images" "$MDB_ROOT/mnt" \
    "$MDB_ROOT/locks" "$MDB_ROOT/tmp"
  if [ ! -f "$marker" ]; then
    printf "%s\n" "$MDB_MARKER_TEXT" >"$marker"
    chmod 0644 "$marker"
  fi
}

# Deletes one path, and only under the marked root. Every recursive removal in
# this harness goes through here: a literal rm -rf is not used anywhere.
mb_safe_rm_rf() {
  local target=${1:-} canon base
  if [ -z "$target" ]; then mb_die "refusing to remove an empty path"; fi
  case $target in
    /*) ;;
    *) mb_die "refusing to remove a relative path: $target" ;;
  esac
  canon=$(mb_canonical_path "$target")
  case $canon in
    /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/var/lib|/var/log|/var/tmp)
      mb_die "refusing to remove a system path: $canon" ;;
  esac
  base=$(mb_root_canonical)
  if ! mb_path_under "$canon" "$base"; then
    mb_die "refusing to remove $canon: outside $MDB_ROOT"
  fi
  if [ "$canon" = "$base" ]; then
    mb_die "refusing to remove the bench root itself: $canon"
  fi
  mb_require_marker
  mb_log "remove $canon"
  if [ "$MDB_DRY_RUN" -eq 1 ]; then
    printf "DRY: rm -rf --one-file-system %s\n" "$(mb_quote "$canon")"
    return 0
  fi
  rm -rf --one-file-system -- "$canon"
}

mb_state_path() { printf "%s\n" "$MDB_ROOT/state/fs.env"; }

mb_state_load() {
  local path
  path=$(mb_state_path)
  if [ ! -f "$path" ]; then
    mb_die "no prepared filesystem under $MDB_ROOT: run prepare_fs.sh --fs <fs> --size <GiB> first"
  fi
  # The file is written by prepare_fs.sh under the marked root, one KEY=value
  # per line, with no shell code in the values.
  set -a
  # shellcheck disable=SC1090
  . "$path"
  set +a
  local missing=
  [ -n "${FS:-}" ] || missing="$missing FS"
  [ -n "${SIZE_GIB:-}" ] || missing="$missing SIZE_GIB"
  [ -n "${EXTRA_GIB:-}" ] || missing="$missing EXTRA_GIB"
  [ -n "${IMAGE:-}" ] || missing="$missing IMAGE"
  [ -n "${MOUNTPOINT:-}" ] || missing="$missing MOUNTPOINT"
  [ -n "${LOOP:-}" ] || missing="$missing LOOP"
  [ -n "${LAB_ROOT:-}" ] || missing="$missing LAB_ROOT"
  [ -n "${DATADIR:-}" ] || missing="$missing DATADIR"
  [ -n "${DUMPS:-}" ] || missing="$missing DUMPS"
  if [ -n "$missing" ]; then mb_die "state file $path lacks:$missing"; fi
  if ! mb_path_under "$(mb_canonical_path "$IMAGE")" "$(mb_root_canonical)"; then
    mb_die "state file points outside $MDB_ROOT: IMAGE=$IMAGE"
  fi
  if ! mb_path_under "$(mb_canonical_path "$MOUNTPOINT")" "$(mb_root_canonical)"; then
    mb_die "state file points outside $MDB_ROOT: MOUNTPOINT=$MOUNTPOINT"
  fi
}

# ------------------------------------------------------------------- csv

mb_csv_init() { # path
  local path=$1
  MDB_CSV=$path
  if [ "$MDB_DRY_RUN" -eq 1 ]; then
    printf "DRY: write csv header to %s\n" "$path"
    return 0
  fi
  printf "timestamp,label,run,phase,metric,value,unit,fs,size_gib,note\n" >|"$path"
}

# Long format on purpose: one row per metric keeps summarize.py independent of
# how many runs, filesystems and sizes a label accumulated.
mb_metric() { # phase metric value [unit] [note]
  local phase=$1 metric=$2 value=${3:-} unit=${4:-} note=${5:-} ts safe
  if [ -z "$MDB_CSV" ]; then return 0; fi
  if [ -z "$value" ]; then return 0; fi
  if [ "$MDB_DRY_RUN" -eq 1 ]; then
    printf "DRY: metric %s/%s=%s %s\n" "$phase" "$metric" "$value" "$unit"
    return 0
  fi
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  safe=$(printf "%s" "$note" | tr ",\n\r" ";;;")
  printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n" \
    "$ts" "$MDB_LABEL" "$MDB_RUN" "$phase" "$metric" "$value" "$unit" "$MDB_FS" "$MDB_SIZE_GIB" "$safe" \
    >>"$MDB_CSV"
}

mb_meta_set() { # key value
  local key=$1 value
  value=$(printf "%s" "${2:-}" | tr "\n\r" "  ")
  if [ -z "$MDB_ARTIFACT_DIR" ]; then return 0; fi
  if [ "$MDB_DRY_RUN" -eq 1 ]; then return 0; fi
  printf "%s=%s\n" "$key" "$value" >>"$MDB_ARTIFACT_DIR/meta.env"
}

mb_meta_flush() {
  if [ -z "$MDB_ARTIFACT_DIR" ] || [ "$MDB_DRY_RUN" -eq 1 ]; then return 0; fi
  if [ ! -f "$MDB_ARTIFACT_DIR/meta.env" ]; then return 0; fi
  python3 "$MDB_BENCH_DIR/measure.py" meta \
    --env "$MDB_ARTIFACT_DIR/meta.env" \
    --out "$MDB_ARTIFACT_DIR/meta.json" \
    --repo "$MDB_REPO_ROOT" >/dev/null
}

# --------------------------------------------------------------- branchctl

mb_branchctl() {
  mb_run "$MDB_BRANCHCTL" --root "$LAB_ROOT" "$@"
}

mb_lab_field() { # instance field
  local name=$1 field=$2
  if mb_is_dry; then
    printf "<%s.%s>" "$name" "$field"
    return 0
  fi
  python3 "$MDB_BENCH_DIR/measure.py" lab \
    --branchctl "$MDB_BRANCHCTL" --lab-root "$LAB_ROOT" \
    --instance "$name" --field "$field"
}

# ------------------------------------------------------------------- sql

# The client runs as the MariaDB service account: the lab authenticates it
# through the unix_socket plugin, so the account name must equal the OS user.
mb_sql() { # socket sql
  local socket=$1 sql=$2
  local -a args
  args=("$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$socket"
    "--user=$MDB_USER" --batch --raw --skip-column-names --skip-reconnect
    "--connect-timeout=10" -e "$sql")
  mb_run_as_user "$MDB_USER" "${args[@]}"
}

mb_sql_db() { # socket database sql
  local socket=$1 database=$2 sql=$3
  local -a args
  args=("$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$socket"
    "--user=$MDB_USER" "--database=$database" --batch --raw --skip-column-names
    --skip-reconnect "--connect-timeout=10" -e "$sql")
  mb_run_as_user "$MDB_USER" "${args[@]}"
}

mb_sql_file() { # socket file
  local socket=$1 file=$2
  local -a args
  args=("$MDB_CLIENT" --no-defaults --protocol=SOCKET "--socket=$socket"
    "--user=$MDB_USER" --batch --raw --skip-column-names --skip-reconnect
    "--connect-timeout=10")
  mb_run_as_user "$MDB_USER" "${args[@]}" <"$file"
}

# --------------------------------------------------------------- artifacts

mb_artifact_init() { # dir
  local dir=$1
  MDB_ARTIFACT_DIR=$dir
  if [ "$MDB_DRY_RUN" -eq 1 ]; then
    printf "DRY: mkdir -p %s\n" "$dir"
    return 0
  fi
  mkdir -p "$dir"
  MDB_RUN_LOG="$dir/run.log"
  : >"$MDB_RUN_LOG"
  : >"$dir/meta.env"
}

mb_artifact_dir_exists() { # dir
  if [ -e "$1/metrics.csv" ] || [ -e "$1/meta.json" ]; then return 0; fi
  return 1
}
