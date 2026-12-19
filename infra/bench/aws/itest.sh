#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
REPO=$(cd "$ROOT/.." && pwd)
SHAPE=build
WS=htap-cdcbuild
STAND=${CDC_ITEST_STAND:-$HERE/stand.sh}
DEST=${CDC_BENCH_STATE_ROOT:-$ROOT/local/artifacts/aws}/$WS/itest
REMOTE=cdc-itest
WAIT_MIN=${CDC_ITEST_WAIT_MIN:-480}
LOST_MIN=${CDC_ITEST_SSH_LOST_MIN:-20}
GRACE_MIN=${CDC_ITEST_GRACE_MIN:-120}

usage() {
  cat <<'USAGE'
Usage: bench/aws/itest.sh COMMAND [args]

CDC Python integration suite on the AWS build node (shape build, workspace htap-cdcbuild, one c7i.8xlarge,
Ubuntu 24.04 amd64). The node installs MariaDB 13.2.1 from archive.mariadb.org, builds the product pair
(engine ./build.sh, plugin ./build.sh --run-tests, test-only API modules) and the hooks pair
(DUCKDB_CDC_TEST_HOOKS=ON) and runs the tests one by one with a timeout each; see itest_node.sh.

The control machine needs no engine checkout. The engine travels as a source tarball made where an engine
checkout with initialised submodules exists, and is copied to the control machine:

  bench/aws/itest.sh pack-engine ENGINE_CHECKOUT OUT.tar.gz [COMMIT]   (default COMMIT: HEAD)

The plugin travels as 'git archive' of a commit of this repository (default HEAD); uncommitted changes are
not shipped, and nothing else of the working tree (secrets, stand state) leaves the machine.

Commands
  pack-engine DIR OUT [COMMIT]   engine sources at COMMIT plus its submodules at their pinned commits, MANIFEST;
                                 submodules of submodules stay empty, as in an engine checkout (the build does not use them)
  all --engine-tar F [--yes] [--ref REF] [--only LIST] [--keep]
                                 up, run, down; the stand is destroyed at the end unless --keep, or unless the node
                                 stayed unreachable (then it lives CDC_ITEST_GRACE_MIN, default 120 min, more)
  up [--yes]                     stand.sh build htap-cdcbuild up
  run --engine-tar F [--ref REF] [--only LIST]
                                 push, start, wait, pull; exit 1 when a test or build failed (artifacts are pulled anyway)
  push --engine-tar F [--ref REF]   copy the engine tarball, a plugin tarball, itest_node.sh and meta.env
  start [--only LIST]            start the node run detached (survives a dropped ssh session)
  wait                           follow the node log until the run ends (at most CDC_ITEST_WAIT_MIN, default 480 min);
                                 a dropped ssh session is attached again, until CDC_ITEST_SSH_LOST_MIN (default 20) min
                                 pass without any session
  status                         node: running or not, results so far
  pull                           mirror the node results to local/artifacts/aws/htap-cdcbuild/itest/
  down [--yes]                   stand.sh down (checks terraform state and the AWS list by the cluster tag htap-cdcbuild)
  leftovers                      stand.sh leftovers for htap-cdcbuild

LIST (comma-separated): unit, product, product-defaults, staged, a test file name such as cdc_plugin_integration
(both product pairs), defaults:NAME, staged:SCENARIO. Pair product pins the old apply path (pipeline, accumulate,
native decode OFF), pair product-defaults runs the same tests with the module's built-in defaults.
Results: itest/results.tsv (name, pair, checks, status, seconds, detail), itest/fixtures/*/**/*summary*.json,
itest/logs/, itest/build/, itest/BUILD_INFO, itest/node.rc. The pull replaces what an earlier pull left there.
CDC_BENCH_AWS_ACCOUNT and the usual stand.sh environment apply (BENCH_SSH_KEY, credentials).
USAGE
}

die() { printf 'itest.sh: %s\n' "$*" >&2; exit 1; }
stand() { "$STAND" "$SHAPE" "$WS" "$@"; }
on_node() { stand ssh build "$@"; }
TMPD=
scratch() {
  if [ -z "$TMPD" ]; then
    TMPD=$(mktemp -d)
    trap 'rm -rf "$TMPD"' EXIT
  fi
  mkdir -p "$TMPD/$1"
}

pack_engine() {
  local eng=${1:?pack-engine needs the engine checkout} out=${2:?pack-engine needs the output file} commit=${3:-HEAD}
  local sha tmp mode sub path n
  sha=$(git -C "$eng" rev-parse --verify "$commit^{commit}") || die "no commit $commit in $eng"
  scratch pack
  tmp=$TMPD/pack
  mkdir -p "$tmp/engine"
  git -C "$eng" archive --format=tar "$sha" | tar -xf - -C "$tmp/engine"
  {
    echo "engine_commit=$sha"
    echo "engine_describe=$(git -C "$eng" describe --always 2> /dev/null || echo unknown)"
    echo "packed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$tmp/engine/MANIFEST"
  n=0
  while read -r mode _ sub path; do
    [ "$mode" = 160000 ] || continue
    git -C "$eng/$path" cat-file -e "$sub^{commit}" 2> /dev/null || die "submodule $path does not have its pinned commit $sub: run 'git -C $eng submodule update --init'"
    git -C "$eng/$path" ls-tree -r "$sub" | awk -v p="$path" '$1 == "160000" {print "nested_not_packed " p "/" $4 "=" $3}' >> "$tmp/engine/MANIFEST"
    rm -rf "${tmp:?}/engine/$path"
    mkdir -p "$tmp/engine/$path"
    git -C "$eng/$path" archive --format=tar "$sub" | tar -xf - -C "$tmp/engine/$path"
    echo "submodule $path=$sub" >> "$tmp/engine/MANIFEST"
    n=$((n + 1))
  done < <(git -C "$eng" ls-tree -r "$sha")
  [ -f "$tmp/engine/build.sh" ] || die "$eng at $sha has no build.sh: not an engine checkout"
  tar -czf "$out" -C "$tmp" engine
  printf 'packed %s (%s submodules) into %s: %s\n' "$sha" "$n" "$out" "$(du -h "$out" | cut -f1)"
  cat "$tmp/engine/MANIFEST"
}

ENGINE_TAR=
REF=HEAD
ONLY=
YES=
KEEP=0
parse() {
  while [ $# -gt 0 ]; do
    case $1 in
      --engine-tar) ENGINE_TAR=${2:?--engine-tar needs a file}; shift 2 ;;
      --ref) REF=${2:?--ref needs a commit}; shift 2 ;;
      --only) ONLY=${2:?--only needs a list}; shift 2 ;;
      --yes) YES=--yes; shift ;;
      --keep) KEEP=1; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
  case $ONLY in *[!A-Za-z0-9_,:-]*) die "--only accepts letters, digits, '_', '-', ':' and ','" ;; esac
}

push() {
  [ -n "$ENGINE_TAR" ] || die "push needs --engine-tar FILE (made by pack-engine)"
  [ -f "$ENGINE_TAR" ] || die "no engine tarball $ENGINE_TAR"
  tar -tzf "$ENGINE_TAR" engine/MANIFEST > /dev/null 2>&1 || die "$ENGINE_TAR has no engine/MANIFEST: make it with pack-engine"
  local sha tmp dirty=0
  sha=$(git -C "$REPO" rev-parse --verify "$REF^{commit}") || die "no commit $REF in $REPO"
  if [ "$REF" = HEAD ] && [ -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]; then
    dirty=1
    echo "itest.sh: WARNING: $REPO has uncommitted changes; only commit $sha is shipped" >&2
  fi
  scratch push
  tmp=$TMPD/push
  mkdir -p "$tmp/in"
  git -C "$REPO" archive --format=tar.gz --prefix=plugin/ -o "$tmp/in/plugin.tar.gz" "$sha"
  cp "$ENGINE_TAR" "$tmp/in/engine.tar.gz"
  cp "$HERE/itest_node.sh" "$tmp/in/itest_node.sh"
  {
    echo "plugin_commit=$sha"
    echo "plugin_dirty_on_controller=$dirty"
    echo "pushed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$tmp/in/meta.env"
  on_node "command -v rsync > /dev/null || { sudo -n apt-get update -q && sudo -n apt-get install -y -q rsync; } > /dev/null; mkdir -p $REMOTE/in"
  stand rsync build -rt --delete "$tmp/in/" ":$REMOTE/in/"
  echo "pushed plugin $sha and $(basename "$ENGINE_TAR") to the build node"
}

start() {
  local args=""
  if [ -n "$ONLY" ]; then args=" --only $ONLY"; fi
  on_node "bash $REMOTE/in/itest_node.sh start$args"
}

wait_node() {
  local deadline lost_since="" rc left lines=+1 began now
  deadline=$(( $(date +%s) + WAIT_MIN * 60 ))
  while :; do
    left=$(( deadline - $(date +%s) ))
    if [ "$left" -le 0 ]; then echo "itest.sh: the node run is still going after $WAIT_MIN min" >&2; return 124; fi
    began=$(date +%s)
    rc=0
    on_node "bash $REMOTE/in/itest_node.sh wait $left $lines" || rc=$?
    [ "$rc" -eq 255 ] || return "$rc"
    now=$(date +%s)
    if [ -z "$lost_since" ] || [ $(( now - began )) -ge 120 ]; then lost_since=$began; fi
    if [ $(( now - lost_since )) -ge $(( LOST_MIN * 60 )) ]; then
      echo "itest.sh: no ssh session to the build node for $(( (now - lost_since) / 60 )) min; the node run may still be going" >&2
      return 255
    fi
    echo "itest.sh: the ssh session to the build node dropped; attaching again to the node run, which keeps going on the node" >&2
    lines=20
  done
}

pull() {
  mkdir -p "$DEST"
  stand rsync build -rtz --delete ":$REMOTE/results/" "$DEST/"
  if [ -f "$DEST/results.tsv" ]; then
    awk -F'\t' 'NR > 1 {n[$4]++} END {for (s in n) printf "%s=%d ", s, n[s]; print ""}' "$DEST/results.tsv"
  fi
  echo "pulled to $DEST"
}

run() {
  local rc=0 prc=0
  push
  start
  wait_node || rc=$?
  pull || prc=$?
  if [ "$rc" -eq 124 ]; then echo "itest.sh: the node run is still going after $WAIT_MIN min: '$0 wait' and '$0 pull' later, or '$0 down'" >&2; fi
  if [ "$prc" -ne 0 ]; then echo "itest.sh: pulling the results failed (rc=$prc)" >&2; [ "$rc" -ne 0 ] || rc=$prc; fi
  if [ "$rc" -eq 0 ]; then echo "all builds and tests passed"; else echo "itest.sh: failures, see $DEST/results.tsv" >&2; fi
  return "$rc"
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
cmd=$1
shift
case $cmd in
  pack-engine) pack_engine "$@" ;;
  up) parse "$@"; stand up ${YES:+"$YES"} ;;
  push) parse "$@"; push ;;
  start) parse "$@"; start ;;
  wait) wait_node ;;
  status) on_node "bash $REMOTE/in/itest_node.sh status" ;;
  pull) pull ;;
  run) parse "$@"; run ;;
  down) parse "$@"; stand down ${YES:+"$YES"} ;;
  leftovers) stand leftovers ;;
  all)
    parse "$@"
    [ -n "$ENGINE_TAR" ] && [ -f "$ENGINE_TAR" ] || die "all needs --engine-tar FILE (made by pack-engine)"
    rc=0
    stand up ${YES:+"$YES"} || rc=$?
    if [ "$rc" -eq 0 ]; then run || rc=$?; fi
    if [ "$KEEP" -eq 1 ]; then
      echo "the stand is kept (--keep): '$0 down' destroys it; the watchdog destroys it at its deadline otherwise"
    elif [ "$rc" -eq 255 ]; then
      echo "itest.sh: the build node did not answer, its run may still be going: the stand is kept for $GRACE_MIN min. '$0 wait', '$0 pull', then '$0 down'" >&2
      stand grace "$GRACE_MIN" || echo "itest.sh: setting the grace period failed: the watchdog destroys the stand at its deadline; '$0 down' destroys it now" >&2
    else
      drc=0
      stand down --yes || drc=$?
      if [ "$drc" -ne 0 ]; then echo "itest.sh: DOWN FAILED (rc=$drc): run '$0 leftovers' and '$0 down'" >&2; [ "$rc" -ne 0 ] || rc=$drc; fi
    fi
    exit "$rc"
    ;;
  -h | --help | help) usage ;;
  *) usage >&2; exit 2 ;;
esac
