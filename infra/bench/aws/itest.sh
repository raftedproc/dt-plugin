#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/login_env.sh"
relogin "$HERE/itest.sh" "$@"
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
RETRY_SEC=${CDC_ITEST_SSH_RETRY_SEC:-20}
WAIT_MARK="==> itest_node wait attached"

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

The plugin travels as 'git archive' of a commit of this repository, with ITEST_MANIFEST naming the commit;
uncommitted changes are not shipped, and nothing else of the working tree (secrets, stand state) leaves the
machine. Where this infra directory is not inside a git checkout (the control Mac holds a plain copy), make the
tarball on a checkout and pass it with --plugin-tar:

  bench/aws/itest.sh pack-plugin OUT.tar.gz [REF]   (default REF: HEAD)

Without --plugin-tar, push, run and all pack REF of the checkout around this directory themselves.

Commands
  pack-engine DIR OUT [COMMIT]   engine sources at COMMIT plus its submodules at their pinned commits, MANIFEST;
                                 submodules of submodules stay empty, as in an engine checkout (the build does not use them)
  pack-plugin OUT [REF]          plugin sources at REF of this checkout plus plugin/ITEST_MANIFEST
  all --engine-tar F [--plugin-tar F | --ref REF] --yes [--only LIST] [--keep]
                                 --yes is required. Check both tarballs, the account pin and credentials for
                                 CDC_ITEST_WAIT_MIN + 60 min, refuse when instances or volumes tagged htap-cdcbuild
                                 already exist, then up, run, down. All output goes
                                 to local/artifacts/aws/htap-cdcbuild/itest-all.log and is shown while the terminal
                                 lives; a closed terminal or a dead reader does not stop the run (SIGHUP and SIGPIPE are
                                 ignored). The stand is destroyed at the end, after a failure, an error, Ctrl-C or TERM
                                 as well (down runs in its own process group, once more if it fails, then sweep),
                                 unless --keep, or unless after the run started the node stopped answering or the
                                 results could not be pulled (then it lives CDC_ITEST_GRACE_MIN, default 120 min, more).
                                 A TERM sent to the itest.sh process alone waits for the ssh step running at that
                                 moment; Ctrl-C or a TERM to its process group (kill -TERM -- -PGID) acts at once
  up [--yes]                     stand.sh build htap-cdcbuild up
  run --engine-tar F [--plugin-tar F | --ref REF] [--only LIST]
                                 push, start, wait, pull; exit 1 when a test or build failed (artifacts are pulled anyway)
  push --engine-tar F [--plugin-tar F | --ref REF]
                                 refuse while a node run is going, then copy the engine tarball, the plugin tarball,
                                 itest_node.sh and meta.env
  start [--only LIST]            start the node run detached (survives a dropped ssh session)
  wait                           follow the node log until the run ends (at most CDC_ITEST_WAIT_MIN, default 480 min);
                                 a dropped session is attached again; attempts that reach no session are repeated every
                                 CDC_ITEST_SSH_RETRY_SEC (default 20) s until CDC_ITEST_SSH_LOST_MIN (default 20) min pass
  status                         node: running or not, results so far
  pull                           mirror the node results to local/artifacts/aws/htap-cdcbuild/itest/
  down [--yes]                   stand.sh down (checks terraform state and the AWS list by the cluster tag htap-cdcbuild)
  leftovers                      stand.sh leftovers for htap-cdcbuild

LIST (comma-separated): unit, product, product-defaults, staged, a test file name such as cdc_plugin_integration
(both product pairs), defaults:NAME, staged:SCENARIO. Pair product pins the old apply path (pipeline, accumulate,
native decode OFF), pair product-defaults runs the same tests with the module's built-in defaults.
Results: itest/results.tsv (name, pair, checks, status, seconds, detail), itest/fixtures/*/**/*summary*.json
(gzipped to *summary*.json.gz when larger than 1 MiB, after the node checked them),
itest/logs/, itest/build/, itest/BUILD_INFO, itest/node.rc. The pull replaces what an earlier pull left there.
CDC_BENCH_AWS_ACCOUNT and the usual stand.sh environment apply (BENCH_SSH_KEY, credentials).
USAGE
}

die() { printf 'itest.sh: %s\n' "$*" >&2; exit 1; }
stand() { "$STAND" "$SHAPE" "$WS" "$@"; }
stand_tries() {
  local n=$1
  shift
  BENCH_SSH_CONNECT_TRIES=$n "$STAND" "$SHAPE" "$WS" "$@"
}
on_node() { stand ssh build "$@"; }
sha256_of() {
  if command -v sha256sum > /dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

TMPD=
TEARDOWN=0
STARTED=0
IN_ALL=0
KEEP=0
scratch() {
  [ -n "$TMPD" ] || TMPD=$(mktemp -d)
  mkdir -p "$TMPD/$1"
}

ALL_LOG=
MIRROR=
OUTCOME=
final() {
  printf '%s\n' "$*" >&2
  if [ -n "$ALL_LOG" ]; then printf '%s\n' "$*" 2> /dev/null >&3 || true; fi
}

own_group() { perl -e 'setpgrp(0, 0); exec @ARGV or die "exec $ARGV[0]: $!\n"' "$@" < /dev/null; }

teardown() {
  local rc=$1 drc=0
  if [ "$KEEP" -eq 1 ]; then
    final "the stand is kept (--keep): '$0 down' destroys it; the watchdog destroys it at its deadline otherwise"
    OUTCOME="stand kept (--keep)"
    return "$rc"
  fi
  if [ "$rc" -eq 255 ] && [ "$STARTED" -eq 1 ]; then
    final "itest.sh: the build node stopped answering or the results were not pulled after the run started: the stand is kept for $GRACE_MIN min. '$0 wait', '$0 pull', then '$0 down'"
    if stand_tries 2 grace "$GRACE_MIN" < /dev/null; then OUTCOME="stand kept for $GRACE_MIN min: '$0 pull', then '$0 down'"
    else
      final "itest.sh: 'stand.sh grace' failed: the controller watchdog may already carry the grace deadline, but the node's own power-off timer was not moved"
      OUTCOME="stand kept, grace not fully set: '$0 pull', then '$0 down'"
    fi
    return "$rc"
  fi
  final "destroying the stand (rc=$rc)"
  own_group "$STAND" "$SHAPE" "$WS" down --yes || drc=$?
  if [ "$drc" -ne 0 ]; then
    final "itest.sh: stand down failed (rc=$drc); running it once more"
    drc=0
    own_group "$STAND" "$SHAPE" "$WS" down --yes || drc=$?
  fi
  if [ "$drc" -ne 0 ]; then
    final "itest.sh: stand down failed again (rc=$drc); sweeping the instances and volumes tagged cluster=$WS"
    own_group "$STAND" "$SHAPE" "$WS" sweep --yes || final "itest.sh: sweep failed (rc=$?)"
    OUTCOME="DOWN FAILED (rc=$drc): run '$0 leftovers' and '$0 down'"
    [ "$rc" -ne 0 ] || rc=$drc
  else
    OUTCOME="stand destroyed"
  fi
  return "$rc"
}

on_exit() {
  local rc=$?
  trap '' INT TERM PIPE HUP
  if [ -n "$MIRROR" ]; then kill "$MIRROR" 2> /dev/null || true; MIRROR=; fi
  if [ "$TEARDOWN" -eq 1 ]; then
    TEARDOWN=0
    teardown "$rc" || rc=$?
  fi
  if [ -n "$TMPD" ]; then rm -rf "$TMPD"; fi
  if [ -n "$ALL_LOG" ]; then final "itest.sh all: rc=$rc${OUTCOME:+, $OUTCOME}; log $ALL_LOG"; fi
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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

pack_plugin() {
  local out=${1:?pack-plugin needs the output file} ref=${2:-HEAD} sha tmp
  local top
  top=$(git -C "$REPO" rev-parse --show-toplevel 2> /dev/null) || top=
  if [ -z "$top" ] || [ "$(cd -P "$top" && pwd)" != "$(cd -P "$REPO" && pwd)" ]; then
    die "$REPO is not the top of a git checkout: make the plugin tarball with 'pack-plugin' on a checkout and pass --plugin-tar"
  fi
  sha=$(git -C "$REPO" rev-parse --verify "$ref^{commit}") || die "no commit $ref in $REPO"
  if [ "$ref" = HEAD ] && [ -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]; then
    echo "itest.sh: WARNING: $REPO has uncommitted changes; only commit $sha is packed" >&2
  fi
  scratch pplugin
  tmp=$TMPD/pplugin
  rm -rf "$tmp/plugin"
  git -C "$REPO" archive --format=tar --prefix=plugin/ "$sha" | tar -xf - -C "$tmp"
  {
    echo "plugin_commit=$sha"
    echo "plugin_describe=$(git -C "$REPO" describe --always 2> /dev/null || echo unknown)"
    echo "packed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$tmp/plugin/ITEST_MANIFEST"
  tar -czf "$out" -C "$tmp" plugin
  printf 'packed plugin %s into %s: %s\n' "$sha" "$out" "$(du -h "$out" | cut -f1)"
}

ENGINE_TAR=
PLUGIN_TAR=
REF=
ONLY=
YES=
parse() {
  while [ $# -gt 0 ]; do
    case $1 in
      --engine-tar) ENGINE_TAR=${2:?--engine-tar needs a file}; shift 2 ;;
      --plugin-tar) PLUGIN_TAR=${2:?--plugin-tar needs a file}; shift 2 ;;
      --ref) REF=${2:?--ref needs a commit}; shift 2 ;;
      --only) ONLY=${2:?--only needs a list}; shift 2 ;;
      --yes) YES=--yes; shift ;;
      --keep) KEEP=1; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
  case $ONLY in *[!A-Za-z0-9_,:-]*) die "--only accepts letters, digits, '_', '-', ':' and ','" ;; esac
  if [ -n "$PLUGIN_TAR" ] && [ -n "$REF" ]; then die "--plugin-tar and --ref exclude each other: the tarball names its own commit"; fi
}

ENGINE_COMMIT=
PLUGIN_COMMIT=
PREPARED=0
prepare() {
  [ "$PREPARED" -eq 0 ] || return 0
  [ -n "$ENGINE_TAR" ] || die "needs --engine-tar FILE (made by pack-engine)"
  [ -f "$ENGINE_TAR" ] || die "no engine tarball $ENGINE_TAR"
  ENGINE_COMMIT=$(tar -xzOf "$ENGINE_TAR" engine/MANIFEST 2> /dev/null | sed -n 's/^engine_commit=//p') || ENGINE_COMMIT=
  [ -n "$ENGINE_COMMIT" ] || die "$ENGINE_TAR has no engine/MANIFEST with engine_commit: make it with pack-engine"
  scratch push
  if [ -n "$PLUGIN_TAR" ]; then
    [ -f "$PLUGIN_TAR" ] || die "no plugin tarball $PLUGIN_TAR"
  else
    PLUGIN_TAR=$TMPD/push/plugin-packed.tar.gz
    pack_plugin "$PLUGIN_TAR" "${REF:-HEAD}"
  fi
  PLUGIN_COMMIT=$(tar -xzOf "$PLUGIN_TAR" plugin/ITEST_MANIFEST 2> /dev/null | sed -n 's/^plugin_commit=//p') || PLUGIN_COMMIT=
  [ -n "$PLUGIN_COMMIT" ] || die "$PLUGIN_TAR has no plugin/ITEST_MANIFEST with plugin_commit: make it with pack-plugin"
  tar -tzf "$PLUGIN_TAR" plugin/build.sh > /dev/null 2>&1 || die "$PLUGIN_TAR has no plugin/build.sh"
  PREPARED=1
}

node_idle() {
  local state
  state=$(on_node "pid=\$(cat $REMOTE/run.pid 2> /dev/null); if [ -n \"\$pid\" ] && [ -d /proc/\$pid ]; then echo running \$pid; else echo idle; fi") || return $?
  case $state in
    idle) return 0 ;;
    running*) echo "itest.sh: a node run is still going (${state#running }): '$0 wait' and '$0 pull' first; nothing was pushed" >&2; return 1 ;;
    *) echo "itest.sh: unexpected node state '$state'" >&2; return 1 ;;
  esac
}

push() {
  prepare
  node_idle || return $?
  local tmp=$TMPD/push
  rm -rf "$tmp/in"
  mkdir -p "$tmp/in"
  cp "$PLUGIN_TAR" "$tmp/in/plugin.tar.gz"
  cp "$ENGINE_TAR" "$tmp/in/engine.tar.gz"
  cp "$HERE/itest_node.sh" "$tmp/in/itest_node.sh"
  {
    echo "plugin_commit=$PLUGIN_COMMIT"
    echo "plugin_tarball=$(basename "$PLUGIN_TAR")"
    echo "engine_commit=$ENGINE_COMMIT"
    echo "node_script_sha256=$(sha256_of "$HERE/itest_node.sh")"
    echo "pushed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$tmp/in/meta.env"
  on_node "command -v rsync > /dev/null || { sudo -n apt-get -o DPkg::Lock::Timeout=900 update -q && sudo -n apt-get -o DPkg::Lock::Timeout=900 install -y -q rsync; } > /dev/null; mkdir -p $REMOTE/in" || return $?
  stand rsync build -rt --delete "$tmp/in/" ":$REMOTE/in/" || return $?
  echo "pushed plugin $PLUGIN_COMMIT and engine $ENGINE_COMMIT to the build node"
}

start() {
  local args=""
  if [ -n "$ONLY" ]; then args=" --only $ONLY"; fi
  on_node "bash $REMOTE/in/itest_node.sh start$args"
}

wait_node() {
  local deadline lost_since="" rc left lines=+1 began now w
  scratch wait
  w=$TMPD/wait
  deadline=$(( $(date +%s) + WAIT_MIN * 60 ))
  while :; do
    left=$(( deadline - $(date +%s) ))
    if [ "$left" -le 0 ]; then echo "itest.sh: the node run is still going after $WAIT_MIN min" >&2; return 124; fi
    began=$(date +%s)
    rm -f "$w/seen" "$w/rc"
    {
      rc=0
      stand_tries 1 ssh build "bash $REMOTE/in/itest_node.sh wait $left $lines" || rc=$?
      echo "$rc" > "$w/rc"
    } | awk -v f="$w/seen" -v m="$WAIT_MARK" '$0 == m { printf "" > f; close(f); next } { print; fflush() }'
    rc=$(cat "$w/rc")
    if [ -f "$w/seen" ]; then lost_since=""; fi
    [ "$rc" -eq 255 ] || return "$rc"
    lines=20
    if [ -f "$w/seen" ]; then
      echo "itest.sh: the ssh session to the build node dropped; attaching again to the node run, which keeps going on the node" >&2
      continue
    fi
    [ -n "$lost_since" ] || lost_since=$began
    now=$(date +%s)
    if [ $(( now - lost_since )) -ge $(( LOST_MIN * 60 )) ]; then
      echo "itest.sh: no ssh session to the build node for $(( (now - lost_since) / 60 )) min; the node run may still be going" >&2
      return 255
    fi
    echo "itest.sh: no ssh session to the build node; trying again in ${RETRY_SEC}s (giving up after $LOST_MIN min without one)" >&2
    sleep "$RETRY_SEC"
  done
}

pull() {
  mkdir -p "$DEST"
  stand rsync build -rt --delete ":$REMOTE/results/" "$DEST/" || return $?
  if [ -f "$DEST/results.tsv" ]; then
    awk -F'\t' 'NR > 1 {n[$4]++} END {for (s in n) printf "%s=%d ", s, n[s]; print ""}' "$DEST/results.tsv"
  fi
  echo "pulled to $DEST"
}

run() {
  local rc=0 prc=0
  push || return $?
  start || return $?
  STARTED=1
  wait_node || rc=$?
  pull || prc=$?
  if [ "$rc" -eq 124 ]; then
    if [ "$IN_ALL" -eq 1 ] && [ "$KEEP" -eq 0 ]; then echo "itest.sh: the node run is still going after $WAIT_MIN min: the results so far are pulled and the stand is destroyed" >&2
    else echo "itest.sh: the node run is still going after $WAIT_MIN min: '$0 wait' and '$0 pull' later, or '$0 down'" >&2; fi
  fi
  if [ "$prc" -ne 0 ]; then
    echo "itest.sh: pulling the results failed (rc=$prc): the node still holds them; '$0 pull' fetches them" >&2
    rc=255
  fi
  if [ "$rc" -eq 0 ]; then echo "all builds and tests passed"; else echo "itest.sh: failures, see $DEST/results.tsv" >&2; fi
  return "$rc"
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
cmd=$1
shift
case $cmd in
  pack-engine) pack_engine "$@" ;;
  pack-plugin) pack_plugin "$@" ;;
  up) parse "$@"; stand up ${YES:+"$YES"} ;;
  push) parse "$@"; push ;;
  start) parse "$@"; start ;;
  wait) wait_node ;;
  status) on_node "bash $REMOTE/in/itest_node.sh status" ;;
  pull) pull ;;
  run) parse "$@"; prepare; run ;;
  down) parse "$@"; stand down ${YES:+"$YES"} ;;
  leftovers) stand leftovers ;;
  all)
    parse "$@"
    IN_ALL=1
    [ -n "$YES" ] || die "all needs --yes: it starts billable instances and destroys them again without asking"
    prepare
    stand credcheck $((WAIT_MIN + 60)) || die "the AWS account pin or credentials do not hold for $((WAIT_MIN + 60)) min: nothing was started"
    counts=$(stand count | tail -n 1) || die "cannot count the instances tagged cluster=$WS: nothing was started"
    case $counts in
      "instances=0 volumes=0") ;;
      *) die "a stand $WS already exists ($counts): 'all' destroys only a stand it created; use '$0 run' on it and '$0 down' afterwards" ;;
    esac
    log=$(dirname "$DEST")/itest-all.log
    mkdir -p "$(dirname "$log")"
    : > "$log"
    trap '' PIPE HUP
    exec 3>&2
    ALL_LOG=$log
    echo "itest.sh all: the output goes to $ALL_LOG (shown here while this terminal lives)" >&2
    tail -n +1 -f "$ALL_LOG" >&3 2> /dev/null &
    MIRROR=$!
    exec >> "$ALL_LOG" 2>&1
    TEARDOWN=1
    stand up ${YES:+"$YES"} < /dev/null
    rc=0
    run || rc=$?
    exit "$rc"
    ;;
  -h | --help | help) usage ;;
  *) usage >&2; exit 2 ;;
esac
