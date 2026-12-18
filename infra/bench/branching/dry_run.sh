#!/usr/bin/env bash
# dry_run.sh - print the exact commands of a branching matrix, execute nothing.
#
# The script is safe to run on any machine, without root and without any of the
# benchmark tools: it only builds and prints command lines. With --full it also
# asks run_branch_bench.sh and prepare_fs.sh for their own --dry-run expansion,
# so the printed plan cannot drift away from what the scripts really do.

set -euo pipefail

PROG=${0##*/}
MDB_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/common.sh
. "$MDB_SCRIPT_DIR/lib/common.sh"

FS_SPEC=both
SIZES=20
RUNS=3
LABEL_PREFIX=branch
BRANCHCTL=
FULL=0
COMMANDS_ONLY=0

usage() {
  cat <<USAGE
Usage: $PROG [options]

Prints the commands of a branching matrix (filesystem x size) without running
them. Nothing is created, mounted or removed.

Options:
  --fs btrfs|xfs|both   filesystems in the matrix (default both)
  --size LIST           comma-separated sizes in GiB (default 20)
  --runs N              repetitions per cell (default 3)
  --label-prefix P      label prefix, the suffix is fixed to "dry" (default branch)
  --root DIR            bench root (default $MDB_DEFAULT_ROOT)
  --branchctl PATH      branchctl binary for the plan
  --full                also print the internal phase plan of each script
  --commands-only       print commands only, without comments
  -h, --help            this help

Examples:
  bash $PROG
  bash $PROG --fs xfs --size 20,40 --runs 2 --full
  bash $PROG --fs btrfs --size 20 --commands-only | bash   # only when you mean it

Exit codes: 0 ok, 2 usage error.
USAGE
}

while [ $# -gt 0 ]; do
  case $1 in
    --fs) shift; FS_SPEC=${1:-}; if [ -z "$FS_SPEC" ]; then mb_usage_error "--fs needs a value"; fi ;;
    --fs=*) FS_SPEC=${1#*=} ;;
    --size) shift; SIZES=${1:-}; if [ -z "$SIZES" ]; then mb_usage_error "--size needs a value"; fi ;;
    --size=*) SIZES=${1#*=} ;;
    --runs) shift; RUNS=${1:-}; if [ -z "$RUNS" ]; then mb_usage_error "--runs needs a value"; fi ;;
    --runs=*) RUNS=${1#*=} ;;
    --label-prefix) shift; LABEL_PREFIX=${1:-}; if [ -z "$LABEL_PREFIX" ]; then mb_usage_error "--label-prefix needs a value"; fi ;;
    --label-prefix=*) LABEL_PREFIX=${1#*=} ;;
    --root) shift; MDB_ROOT=${1:-}; if [ -z "$MDB_ROOT" ]; then mb_usage_error "--root needs a path"; fi ;;
    --root=*) MDB_ROOT=${1#*=} ;;
    --branchctl) shift; BRANCHCTL=${1:-}; if [ -z "$BRANCHCTL" ]; then mb_usage_error "--branchctl needs a path"; fi ;;
    --branchctl=*) BRANCHCTL=${1#*=} ;;
    --full) FULL=1 ;;
    --commands-only) COMMANDS_ONLY=1 ;;
    -h|--help) usage; exit 0 ;;
    *) mb_usage_error "unknown argument: $1" ;;
  esac
  shift
done

mb_require_choice "$FS_SPEC" "--fs" btrfs xfs both
mb_require_positive "$RUNS" "--runs"
mb_require_label "$LABEL_PREFIX"
case $MDB_ROOT in
  /*) ;;
  *) mb_usage_error "--root must be absolute" ;;
esac

case $FS_SPEC in
  btrfs) FS_LIST=(btrfs) ;;
  xfs) FS_LIST=(xfs) ;;
  *) FS_LIST=(btrfs xfs) ;;
esac

SIZE_LIST=()
IFS=, read -r -a raw_sizes <<<"$SIZES"
for item in ${raw_sizes[@]+"${raw_sizes[@]}"}; do
  item=${item// /}
  if [ -z "$item" ]; then continue; fi
  mb_require_range "$item" "--size" 1 1024
  SIZE_LIST+=("$item")
done
if [ "${#SIZE_LIST[@]}" -eq 0 ]; then mb_usage_error "--size needs at least one value"; fi

comment() {
  if [ "$COMMANDS_ONLY" -eq 0 ]; then printf "%s\n" "$*"; fi
}

command_line() { printf "%s\n" "$*"; }

artifacts() {
  printf "%s\n" "$MDB_ARTIFACTS_ROOT/$1"
}

plan_cell() { # fs size
  local fs=$1 size=$2 label
  label="$LABEL_PREFIX-$fs-${size}g-dry"
  comment ""
  comment "# ---------------------------------------------------------------- $fs, ${size} GiB"
  comment "# preconditions (read-only)"
  command_line "bash $MDB_SCRIPT_DIR/check_env.sh --fs $fs --size $size --root $MDB_ROOT"
  comment ""
  comment "# prepare the loop image once; repeat calls are no-ops"
  command_line "sudo bash $MDB_SCRIPT_DIR/prepare_fs.sh --fs $fs --size $size --root $MDB_ROOT"
  comment ""
  comment "# the scenario: init, fill, snapshot, branch, restart, write, probes"
  local -a run_args
  run_args=(bash "$MDB_SCRIPT_DIR/run_branch_bench.sh" --fs "$fs" --size "$size"
    --runs "$RUNS" --label "$label" --root "$MDB_ROOT")
  if [ -n "$BRANCHCTL" ]; then run_args+=(--branchctl "$BRANCHCTL"); fi
  command_line "sudo $(mb_quote "${run_args[@]}")"
  comment ""
  comment "# the same command with the internal phase plan"
  command_line "$(mb_quote "${run_args[@]}") --dry-run | sed 's/^/    /'"
  comment ""
  comment "# summary for this label"
  command_line "python3 $MDB_SCRIPT_DIR/summarize.py $(artifacts "$label")"
  if [ "$FULL" -eq 1 ]; then
    comment ""
    comment "# ---- expanded plan (dry-run of the scripts themselves) ----"
    produce_expansion "$fs" "$size" "$label"
  fi
}

produce_expansion() { # fs size label
  local fs=$1 size=$2 label=$3 output
  if output=$(bash "$MDB_SCRIPT_DIR/prepare_fs.sh" --fs "$fs" --size "$size" \
    --root "$MDB_ROOT" --dry-run 2>&1); then
    printf "%s\n" "$output" | sed "s/^/    /"
  else
    printf "    (prepare_fs.sh --dry-run for %s %sGiB failed)\n" "$fs" "$size"
  fi
  if output=$(bash "$MDB_SCRIPT_DIR/run_branch_bench.sh" --fs "$fs" --size "$size" \
    --runs "$RUNS" --label "$label" --root "$MDB_ROOT" --dry-run 2>&1); then
    printf "%s\n" "$output" | sed "s/^/    /"
  else
    printf "    (run_branch_bench.sh --dry-run for %s %sGiB failed)\n" "$fs" "$size"
  fi
}

if [ "$COMMANDS_ONLY" -eq 0 ]; then
  printf "# dry run: nothing below is executed\n"
  printf "# fs: %s, sizes: %s GiB, runs: %s, root: %s, artifacts: %s\n" \
    "$FS_SPEC" "$(printf "%s " ${SIZE_LIST[@]+"${SIZE_LIST[@]}"} | sed "s/ *$//")" \
    "$RUNS" "$MDB_ROOT" "$MDB_ARTIFACTS_ROOT"
fi

for fs in ${FS_LIST[@]+"${FS_LIST[@]}"}; do
  for size in ${SIZE_LIST[@]+"${SIZE_LIST[@]}"}; do
    plan_cell "$fs" "$size"
  done
done

comment ""
comment "# ---------------------------------------------------------------- cleanup"
comment "# remove one cell (refuses while a lab still lives there; add --drop-lab)"
for fs in ${FS_LIST[@]+"${FS_LIST[@]}"}; do
  for size in ${SIZE_LIST[@]+"${SIZE_LIST[@]}"}; do
    command_line "sudo bash $MDB_SCRIPT_DIR/prepare_fs.sh --fs $fs --size $size --root $MDB_ROOT --clean"
  done
done
comment ""
comment "# summary over every label under the artifacts root"
command_line "python3 $MDB_SCRIPT_DIR/summarize.py $MDB_ARTIFACTS_ROOT"

if [ "$COMMANDS_ONLY" -eq 0 ]; then
  printf "\n# tell-tale: no image, mount or lab was created by this run\n"
fi