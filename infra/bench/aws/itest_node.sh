#!/usr/bin/env bash
set -euo pipefail
export TERM=dumb

SELF=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")
BASE=${ITEST_BASE:-$(cd "$(dirname "$SELF")/.." && pwd)}
IN=$BASE/in
WORK=$BASE/work
RES=$BASE/results
SERVER_VERSION=${ITEST_SERVER_VERSION:-13.2.1}
mem_jobs() {
  local n m
  n=$(nproc)
  m=$(awk '/^MemTotal:/ {print int($2 / 1048576 / 3)}' /proc/meminfo)
  [ "$m" -ge 1 ] || m=1
  [ "$m" -ge "$n" ] || n=$m
  echo "$n"
}
JOBS=${ITEST_JOBS:-$(mem_jobs)}
APT=(apt-get -o DPkg::Lock::Timeout=900)
WAIT_MARK="==> itest_node wait attached"
STAGED_EXPECT=${ITEST_STAGED_EXPECT:-64}
UNIT_TIMEOUT=${ITEST_UNIT_TIMEOUT:-600}
SCENARIO_TIMEOUT=${ITEST_SCENARIO_TIMEOUT:-1200}
TIMEOUT_SCALE=${ITEST_TIMEOUT_SCALE:-1}

usage() {
  cat <<'USAGE'
Usage: itest_node.sh run|start|wait|status [options]

Runs on the build node (Ubuntu 24.04, amd64) as root; re-executes itself through sudo -n otherwise.
Expects BASE/in/engine.tar.gz (from itest.sh pack-engine), BASE/in/plugin.tar.gz and BASE/in/meta.env,
where BASE is the parent of the directory holding this script (or ITEST_BASE).

  run [--only LIST]   install MariaDB SERVER_VERSION from archive.mariadb.org and the build tools, unpack,
                      build the product pair (engine ./build.sh, plugin ./build.sh --run-tests, test-only API
                      modules) and the hooks pair (DUCKDB_CDC_TEST_HOOKS=ON), then run the tests one by one
  start [--only LIST] the same, detached; output in BASE/results/run.log
  wait [SECONDS] [LINES]  print a marker line, then follow run.log until the detached run ends (default: no limit,
                      from the first line); exit with its status
  status              running or not, and results.tsv so far

LIST is comma-separated: unit, product, product-defaults, staged, a test name (cdc_plugin_integration, runs in
both product pairs), defaults:NAME (only with the built-in apply defaults), or staged:SCENARIO.
Pair product starts the target with apply-pipeline, apply-accumulate and native-decode OFF (CDC_IT_APPLY_PATH=legacy);
pair product-defaults runs the same tests with the module's built-in defaults (CDC_IT_APPLY_PATH=defaults), and
each summary must show the switches the pair asked for. Staged scenarios set their own paths and run once.
Results: BASE/results/results.tsv (name, pair, checks, status, seconds, detail), logs/, fixtures/, build/,
BUILD_INFO, node.rc. A test passes when it exits 0 and every summary JSON it wrote has status pass.

Environment: ITEST_JOBS (default: nproc, at most one job per 3 GiB of memory), ITEST_SCENARIO_TIMEOUT (s, default 1200), ITEST_UNIT_TIMEOUT
(s, default 600), ITEST_TIMEOUT_SCALE (multiplies the per-file timeouts, default 1), ITEST_STAGED_EXPECT
(default 64 scenarios), ITEST_SERVER_VERSION (default 13.2.1).
USAGE
}

UNIT_TESTS="cdc_benchmark_stats_test cdc_benchmark_reuse_test cdc_source_head_test cdc_shutdown_order_gdb_test cdc_bootstrap_test cdc_package_smoke_test"
PRODUCT_TESTS="cdc_api_integration:1800 cdc_plugin_integration:2400 cdc_batch_ready_integration:1800 cdc_table_filter_integration:3600 cdc_table_filter_ddl_integration:5400 cdc_ddl_recovery_integration:1800 cdc_spool_group_integration:1800 cdc_active_shutdown_integration:1800 cdc_shutdown_order_gdb:1800 cdc_fault_recovery_integration:3600"

die() { printf 'itest_node: %s\n' "$*" >&2; exit 1; }
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }

as_root() {
  local v envs=()
  [ "$(id -u)" -ne 0 ] || return 0
  for v in ${!ITEST_@}; do envs+=("$v=${!v}"); done
  exec sudo -n env ${envs[@]+"${envs[@]}"} ITEST_BASE="$BASE" bash "$SELF" "$@"
}

ONLY=
selected() {
  local name=$1 group=$2 item
  [ -z "$ONLY" ] && return 0
  for item in ${ONLY//,/ }; do
    case $item in
      "$name" | "$group") return 0 ;;
    esac
  done
  return 1
}

row() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" >> "$RES/results.tsv"
  chmod -R a+rX "$RES"
  log "$4  $1 ($2) checks=$3 ${5}s $6"
}

FAILED=0
stage() {
  local name=$1 start rc
  shift
  start=$(date +%s)
  log "stage $name"
  set +e
  bash "$SELF" _fn "$@" > "$RES/build/$name.log" 2>&1
  rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    row "$name" stage - pass $(( $(date +%s) - start )) -
  else
    FAILED=$((FAILED + 1))
    row "$name" stage - fail $(( $(date +%s) - start )) "rc=$rc, see build/$name.log"
    tail -n 30 "$RES/build/$name.log" | tr '\r' '\n' | tail -n 30 >&2
  fi
  return "$rc"
}

quiet_apt() {
  [ -d /run/systemd/system ] || return 0
  local u
  for u in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
    if systemctl cat "$u" > /dev/null 2>&1; then systemctl stop "$u"; fi
  done
  systemd-run --wait --quiet -p After=apt-daily.service -p After=apt-daily-upgrade.service true
  echo "apt timers and unattended-upgrades stopped; running apt jobs finished"
}

install_deps() {
  export DEBIAN_FRONTEND=noninteractive
  quiet_apt
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
  chmod 755 /usr/sbin/policy-rc.d
  "${APT[@]}" update -q
  "${APT[@]}" install -y -q --no-install-recommends ca-certificates build-essential git cmake patch pkg-config curl \
    libssl-dev libcurl4-openssl-dev zlib1g-dev file lsb-release python3 gdb rsync iproute2 procps
  cat > /etc/apt/sources.list.d/mariadb.sources <<REPO
X-Repolib-Name: MariaDB $SERVER_VERSION
Types: deb
URIs: https://archive.mariadb.org/mariadb-${SERVER_VERSION}/repo/ubuntu
Suites: noble
Components: main
Trusted: yes
REPO
  cat > /etc/apt/preferences.d/mariadb-itest <<'PIN'
Package: *
Pin: origin archive.mariadb.org
Pin-Priority: 1001

Package: mariadb-plugin-duckdb
Pin: release *
Pin-Priority: -1
PIN
  "${APT[@]}" update -q
  local cand
  cand=$(apt-cache policy mariadb-server | sed -n 's/^ *Candidate: //p')
  case $cand in *":$SERVER_VERSION+"* | "$SERVER_VERSION+"*) echo "mariadb-server candidate $cand" ;; *) echo "mariadb-server candidate is $cand, not $SERVER_VERSION from archive.mariadb.org"; return 1 ;; esac
  "${APT[@]}" install -y -q --no-install-recommends mariadb-server mariadb-client mariadb-test libmariadb-dev
  rm -f /usr/sbin/policy-rc.d
  if [ -d /run/systemd/system ]; then systemctl disable --now mariadb > /dev/null 2>&1 || true; fi
  local got
  got=$(/usr/sbin/mariadbd --version)
  case $got in *" Ver $SERVER_VERSION-"*) echo "server: $got" ;; *) echo "mariadbd is not $SERVER_VERSION: $got"; return 1 ;; esac
  if grep -q 'install ok' <<< "$(dpkg-query -W -f='${Status}' mariadb-plugin-duckdb 2> /dev/null)"; then echo "mariadb-plugin-duckdb is installed: the fixture could pick its module"; return 1; fi
  for f in cacert.pem untrusted-cacert.pem server-cert.pem server-key.pem; do
    [ -f "/usr/share/mariadb/mariadb-test/std_data/$f" ] || { echo "TLS asset $f is missing"; return 1; }
  done
  python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' || { echo "python3 older than 3.11"; return 1; }
  if command -v aa-status > /dev/null && aa-status --enabled 2> /dev/null; then
    if grep -q mariadbd <<< "$(aa-status | awk '/profiles are in enforce mode/ {f = 1; next} /profiles are in|processes have profiles/ {f = 0} f')"; then
      echo "AppArmor enforces a mariadbd profile: the fixtures run mariadbd from /tmp with modules from the work tree"; return 1
    fi
    echo "AppArmor: no mariadbd profile in enforce mode"
  fi
}

unpack_one() {
  local tarball=$1 dest=$2 want have
  UNPACKED=0
  want=$(sha256sum "$tarball" | cut -d' ' -f1)
  have=$(cat "$dest.sha256" 2> /dev/null || true)
  if [ "$want" = "$have" ] && [ -d "$dest" ]; then echo "$dest already holds $tarball ($want)"; return 0; fi
  echo "unpacking $tarball: the build trees made from the previous sources are removed (archive mtimes cannot drive an incremental build)"
  UNPACKED=1
  rm -rf "$dest" "$dest.tmp"
  mkdir -p "$dest.tmp"
  tar -xzf "$tarball" -C "$dest.tmp"
  [ "$(find "$dest.tmp" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ] || { echo "$tarball must hold one top directory"; return 1; }
  mv "$dest.tmp"/* "$dest"
  rmdir "$dest.tmp"
  echo "$want" > "$dest.sha256"
}

unpack() {
  mkdir -p "$WORK/src"
  if ! unpack_one "$IN/engine.tar.gz" "$WORK/src/engine"; then return 1; fi
  if [ "$UNPACKED" -eq 1 ]; then rm -rf "$WORK/engine" "$WORK/engine-hooks" "$WORK/sdk" "$WORK/sdk-hooks" "$WORK/cdc" "$WORK/cdc-hooks"; fi
  if ! unpack_one "$IN/plugin.tar.gz" "$WORK/src/plugin"; then return 1; fi
  if [ "$UNPACKED" -eq 1 ]; then rm -rf "$WORK/cdc" "$WORK/cdc-hooks"; fi
  [ -f "$WORK/src/engine/build.sh" ] && [ -d "$WORK/src/engine/third_parties/duckdb/src" ] || { echo "engine tarball has no build.sh or no DuckDB sources"; return 1; }
  [ -f "$WORK/src/plugin/build.sh" ] && [ -d "$WORK/src/plugin/mysql-test/duckdb" ] || { echo "plugin tarball has no build.sh or tests"; return 1; }
  local ev pv
  ev=$(cat "$WORK/src/engine/VERSIONS")
  pv=$(cat "$WORK/src/plugin/VERSIONS")
  [ "$ev" = "$pv" ] || { echo "engine VERSIONS '$ev' differs from plugin VERSIONS '$pv'"; return 1; }
  echo "versions: $ev"
}

engine_build() {
  local dir=$1 sdk=$2 rc=0
  (cd "$WORK/src/engine" && ./build.sh -t RelWithDebInfo -j "$JOBS" -c --build-dir "$dir" --sdk-prefix "$sdk") || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "engine build.sh failed (rc=$rc); its output is cut to one line per step, the compiler output of the failing step follows"
    cmake --build "$dir" -j "$JOBS" 2>&1 | tail -n 200
    return "$rc"
  fi
}

build_product() {
  engine_build "$WORK/engine" "$WORK/sdk"
  (cd "$WORK/src/plugin" && ./build.sh --sdk "$WORK/sdk" --mariadb-prefix /usr -t RelWithDebInfo --build-dir "$WORK/cdc" -j "$JOBS" --run-tests)
  cmake --build "$WORK/cdc" -j "$JOBS" --target cdc_api_probe cdc_api_legacy_engine cdc_api_bad_engine
  for f in "$WORK/engine/ha_duckdb.so" "$WORK/cdc/duckdb_cdc.so" "$WORK/cdc/cdc_api_probe.so" "$WORK/cdc/cdc_api_legacy_engine.so" "$WORK/cdc/cdc_api_bad_engine.so"; do
    [ -f "$f" ] || { echo "missing $f"; return 1; }
  done
  if grep -q '^DUCKDB_CDC_TEST_HOOKS:BOOL=ON' "$WORK/engine/CMakeCache.txt" "$WORK/cdc/CMakeCache.txt"; then echo "the product pair has test hooks"; return 1; fi
}

build_hooks() {
  cmake -S "$WORK/src/engine" -B "$WORK/engine-hooks" -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_PREFIX_PATH=/usr \
    -DINSTALL_LAYOUT=DEB -DCMAKE_EXPORT_COMPILE_COMMANDS=1 -DDUCKDB_CDC_TEST_HOOKS=ON
  engine_build "$WORK/engine-hooks" "$WORK/sdk-hooks"
  (cd "$WORK/src/plugin" && ./build.sh --sdk "$WORK/sdk-hooks" --mariadb-prefix /usr -t RelWithDebInfo --build-dir "$WORK/cdc-hooks" -j "$JOBS" --test-hooks)
  for c in "$WORK/engine-hooks/CMakeCache.txt" "$WORK/cdc-hooks/CMakeCache.txt"; do
    grep -q '^DUCKDB_CDC_TEST_HOOKS:BOOL=ON' "$c" || { echo "$c does not have DUCKDB_CDC_TEST_HOOKS=ON"; return 1; }
  done
  [ -f "$WORK/engine-hooks/ha_duckdb.so" ] && [ -f "$WORK/cdc-hooks/duckdb_cdc.so" ] || { echo "hooks modules missing"; return 1; }
}

build_info() {
  {
    echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    cat "$IN/meta.env" 2> /dev/null || true
    sed 's/^/engine_manifest: /' "$WORK/src/engine/MANIFEST" 2> /dev/null || true
    sed 's/^/plugin_manifest: /' "$WORK/src/plugin/ITEST_MANIFEST" 2> /dev/null || true
    echo "node_script_sha256: $(sha256sum "$SELF" | cut -d' ' -f1)"
    echo "plugin_node_script_sha256: $(sha256sum "$WORK/src/plugin/infra/bench/aws/itest_node.sh" 2> /dev/null | cut -d' ' -f1)"
    echo "versions: $(cat "$WORK/src/plugin/VERSIONS" 2> /dev/null)"
    echo "server: $(/usr/sbin/mariadbd --version)"
    echo "libmariadb-dev: $(dpkg-query -W -f='${Version}' libmariadb-dev)"
    echo "compiler: $(g++ --version | head -1)"
    echo "cmake: $(cmake --version | head -1)"
    echo "python: $(python3 --version)"
    echo "gdb: $(gdb --version | head -1)"
    echo "os: $(. /etc/os-release && echo "$PRETTY_NAME") $(uname -m) $(uname -r)"
    echo "cpus: $(nproc), jobs: $JOBS, memory: $(free -g | awk '/^Mem:/ {print $2}') GiB"
    for f in engine/ha_duckdb.so cdc/duckdb_cdc.so engine-hooks/ha_duckdb.so cdc-hooks/duckdb_cdc.so; do
      [ -f "$WORK/$f" ] || continue
      echo "$f: $(sha256sum "$WORK/$f" | cut -d' ' -f1) $(grep -a -o '[0-9][0-9.]*-[0-9]*;duckdb-api=[0-9]*' "$WORK/$f" | sort -u | tr '\n' ' ')"
    done
  } > "$RES/BUILD_INFO"
}

fixture_dirs() { find /tmp -maxdepth 1 \( -name 'cdc-plugin-*' -o -name 'cdc-binlog-gate-*' \) -type d 2> /dev/null | sort; }

ports_busy() { [ -n "$(ss -Hltn '( sport = :24491 or sport = :24492 )' 2> /dev/null)" ]; }

summarize() {
  python3 -I - "$@" <<'PY'
import json, pathlib, sys
dest = pathlib.Path(sys.argv[1])
want = sys.argv[2] if len(sys.argv) > 2 else ""
checks, bad, n, seen = 0, [], 0, 0
for f in sorted(dest.rglob("*summary*.json")):
    n += 1
    try:
        data = json.loads(f.read_text())
    except ValueError as error:
        bad.append("%s: unreadable (%s)" % (f.relative_to(dest), error))
        continue
    if not isinstance(data, dict):
        bad.append("%s: not a JSON object" % f.relative_to(dest))
        continue
    checks += len(data.get("checks", []))
    if data.get("status") != "pass":
        bad.append("%s: status %s %s" % (f.relative_to(dest), data.get("status"), (data.get("error") or "")[:200]))
    if want and "apply_switches" in data:
        seen += 1
        path, switches = want.split("=")
        if data.get("apply_path") != path or data["apply_switches"].split("\t") != switches.split(","):
            bad.append("%s: apply path %s with pipeline,accumulate,native %s, expected %s with %s" % (
                f.relative_to(dest), data.get("apply_path"), data["apply_switches"].replace("\t", ","), path, switches))
if want and n and not seen:
    bad.append("no summary records the apply switches of the target")
print("%d\t%d\t%s" % (checks, n, "; ".join(bad).replace("\t", " ").replace("\n", " ")))
PY
}

run_case() {
  local name=$1 pair=$2 limit=$3 expect=""
  shift 3
  case $pair in
    product) expect=legacy=0,0,0 ;;
    product-defaults) expect=defaults=1,1,1 ;;
  esac
  local before after d dest start rc secs killed=0 stuck=0 pid pids="" status detail checks nsum bad sum sumfail=0 note=""
  before=$(fixture_dirs)
  dest=$RES/fixtures/$name
  mkdir -p "$dest" "$RES/logs"
  start=$(date +%s)
  log "run $name ($pair, limit ${limit}s)"
  set +e
  (cd "$WORK/src/plugin" && timeout -k 60 "$limit" "$@") > "$RES/logs/$name.log" 2>&1
  rc=$?
  set -e
  secs=$(( $(date +%s) - start ))
  after=$(fixture_dirs)
  for d in $(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after")); do
    mkdir -p "$dest/$(basename "$d")"
    for pidfile in "$d"/*.pid; do
      [ -f "$pidfile" ] || continue
      pid=$(cat "$pidfile" 2> /dev/null || true)
      case $pid in '' | *[!0-9]*) continue ;; esac
      if kill -0 "$pid" 2> /dev/null; then kill -9 "$pid" 2> /dev/null || true; killed=$((killed + 1)); pids="$pids $pid"; fi
    done
    find "$d" -maxdepth 1 -type f \( -name '*summary*.json' -o -name 'gdb-mi.log' \) -exec cp {} "$dest/$(basename "$d")/" \;
    for f in "$d"/*.err "$d"/*-console.log "$d"/*-bootstrap.log; do
      [ -f "$f" ] || continue
      tail -c 262144 "$f" > "$dest/$(basename "$d")/$(basename "$f")"
    done
    if [ "$rc" -ne 0 ]; then
      for f in "$d"/*-sql.log; do
        [ -f "$f" ] || continue
        tail -c 262144 "$f" > "$dest/$(basename "$d")/$(basename "$f")"
      done
    fi
    rm -rf "$d"
  done
  for pid in $pids; do
    timeout 30 tail --pid="$pid" -f /dev/null || stuck=$((stuck + 1))
  done
  if sum=$(summarize "$dest" "$expect"); then
    IFS=$'\t' read -r checks nsum bad <<< "$sum"
  else
    checks=- nsum=0 sumfail=1 bad="checking the summary JSON files failed, see run.log"
  fi
  find "$dest" -name '*summary*.json' -size +1024k -exec gzip -f {} + || note="compressing the large summaries failed"
  status=pass
  detail=
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then status="timeout"; detail="no exit within ${limit}s"
  elif [ "$rc" -ne 0 ]; then status=fail; detail="exit $rc"
  fi
  if [ -n "$bad" ]; then status=${status/pass/fail}; detail="${detail:+$detail; }$bad"; fi
  if [ "$pair" != none ] && [ "$sumfail" -eq 0 ] && [ "$nsum" -eq 0 ]; then status=${status/pass/fail}; detail="${detail:+$detail; }no summary JSON written"; fi
  if [ "$killed" -gt 0 ]; then status=${status/pass/fail}; detail="${detail:+$detail; }$killed server process(es) left running and killed"; fi
  if [ "$stuck" -gt 0 ]; then status=${status/pass/fail}; detail="${detail:+$detail; }$stuck killed process(es) still there after 30 s"; fi
  if ports_busy; then status=${status/pass/fail}; detail="${detail:+$detail; }ports 24491/24492 still in use after the run"; fi
  [ "$pair" = none ] && checks=-
  if [ -n "$note" ]; then detail="${detail:+$detail; }$note"; fi
  [ "$status" = pass ] || FAILED=$((FAILED + 1))
  row "$name" "$pair" "$checks" "$status" "$secs" "${detail:--}"
  if ports_busy; then die "ports 24491/24492 are still in use: the next fixture cannot start"; fi
}

staged_names() {
  CDC_TEST_PLUGIN=$WORK/engine-hooks/ha_duckdb.so python3 -I - "$WORK/src/plugin/mysql-test/duckdb" <<'PY'
import ast, shutil, sys
sys.path.insert(0, sys.argv[1])
sys.argv = [sys.argv[0]]
import cdc_staged_apply_integration as m
shutil.rmtree(str(m.c.ROOT), ignore_errors=True)
tree = ast.parse(open(m.__file__).read())
main = [n for n in tree.body if isinstance(n, ast.If) and "__main__" in ast.dump(n.test)][0]
tuples = [n for n in ast.walk(main) if isinstance(n, ast.Tuple) and n.elts
          and all(isinstance(e, ast.Constant) and isinstance(e.value, str) for e in n.elts)]
print(" ".join(list(ast.literal_eval(tuples[0])) + list(m.ONLINE_NAMES)))
PY
}

product_env() {
  export CDC_TEST_SOURCE_BINARY=/usr/sbin/mariadbd CDC_TEST_TARGET_BINARY=/usr/sbin/mariadbd
  export CDC_TEST_PLUGIN=$WORK/$1/ha_duckdb.so CDC_TEST_CDC_PLUGIN=$WORK/$2/duckdb_cdc.so
  export CDC_TEST_API_PROBE=$WORK/cdc/cdc_api_probe.so CDC_TEST_API_LEGACY_ENGINE=$WORK/cdc/cdc_api_legacy_engine.so
  export CDC_TEST_API_BAD_ENGINE=$WORK/cdc/cdc_api_bad_engine.so
}

do_run() {
  while [ $# -gt 0 ]; do
    case $1 in
      --only) ONLY=${2:?--only needs a list}; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done
  [ -f "$IN/engine.tar.gz" ] && [ -f "$IN/plugin.tar.gz" ] || die "no $IN/engine.tar.gz or $IN/plugin.tar.gz"
  mkdir -p "$RES" "$WORK"
  find "$RES" -mindepth 1 -maxdepth 1 ! -name run.log -exec rm -rf {} +
  mkdir -p "$RES/build" "$RES/logs" "$RES/fixtures"
  rm -f "$RES/node.rc"
  printf 'name\tpair\tchecks\tstatus\tseconds\tdetail\n' > "$RES/results.tsv"
  trap 'printf "%s\n" "$?" > "$RES/node.rc"; chmod -R a+rX "$RES"' EXIT
  [ -z "$(fixture_dirs)" ] || die "fixture directories from an earlier run are still in /tmp: $(fixture_dirs | tr '\n' ' ')"
  ! ports_busy || die "ports 24491/24492 are in use before the first test"

  local want_unit=0 want_product=0 want_staged=0 t name limit staged names
  for t in $UNIT_TESTS; do selected "$t" unit && want_unit=1; done
  for t in $PRODUCT_TESTS; do
    if selected "${t%%:*}" product || selected "${t%%:*}" product-defaults || selected "defaults:${t%%:*}" product-defaults; then want_product=1; fi
  done
  if [ -z "$ONLY" ] || [[ ",$ONLY," == *,staged,* || ",$ONLY," == *,staged:* ]]; then want_staged=1; fi

  stage deps install_deps || { build_info; exit 1; }
  stage unpack unpack || { build_info; exit 1; }
  local product_ok=0 hooks_ok=0
  if [ "$want_product" -eq 1 ]; then stage build-product build_product && product_ok=1; fi
  if [ "$want_staged" -eq 1 ]; then stage build-hooks build_hooks && hooks_ok=1; fi
  build_info

  if [ "$want_unit" -eq 1 ]; then
    for t in $UNIT_TESTS; do
      selected "$t" unit || continue
      run_case "$t" none "$UNIT_TIMEOUT" python3 -B "mysql-test/duckdb/$t.py"
    done
  fi

  if [ "$want_product" -eq 1 ]; then
    product_env engine cdc
    for t in $PRODUCT_TESTS; do
      name=${t%%:*}
      limit=$(( ${t#*:} * TIMEOUT_SCALE ))
      selected "$name" product || continue
      if [ "$product_ok" -ne 1 ]; then row "$name" product - skip 0 "build-product failed"; FAILED=$((FAILED + 1)); continue; fi
      run_case "$name" product "$limit" env CDC_IT_APPLY_PATH=legacy python3 -B "mysql-test/duckdb/$name.py"
    done
    for t in $PRODUCT_TESTS; do
      name=${t%%:*}
      limit=$(( ${t#*:} * TIMEOUT_SCALE ))
      selected "$name" product-defaults || selected "defaults:$name" product-defaults || continue
      if [ "$product_ok" -ne 1 ]; then row "defaults:$name" product-defaults - skip 0 "build-product failed"; FAILED=$((FAILED + 1)); continue; fi
      run_case "defaults:$name" product-defaults "$limit" env CDC_IT_APPLY_PATH=defaults python3 -B "mysql-test/duckdb/$name.py"
    done
  fi

  if [ "$want_staged" -eq 1 ]; then
    product_env engine-hooks cdc-hooks
    if [ "$hooks_ok" -ne 1 ]; then
      row staged hooks - skip 0 "build-hooks failed"
      FAILED=$((FAILED + 1))
    else
      names=()
      if ! staged=$(staged_names); then
        staged=""
        row staged-list hooks - fail 0 "listing the staged scenarios failed, see run.log"
        FAILED=$((FAILED + 1))
      else
        read -r -a names <<< "$staged"
      fi
      if [ -n "$staged" ] && [ "${#names[@]}" -ne "$STAGED_EXPECT" ]; then
        row staged-list hooks "${#names[@]}" fail 0 "the staged script lists ${#names[@]} scenarios, expected $STAGED_EXPECT"
        FAILED=$((FAILED + 1))
      fi
      for name in ${names[@]+"${names[@]}"}; do
        if [ -n "$ONLY" ] && [[ ",$ONLY," != *,staged,* ]] && [[ ",$ONLY," != *,staged:$name,* ]]; then continue; fi
        run_case "staged:$name" hooks "$SCENARIO_TIMEOUT" python3 -B mysql-test/duckdb/cdc_staged_apply_integration.py "$name"
      done
      for t in ${ONLY//,/ }; do
        case $t in
          staged:*) [[ " $staged " == *" ${t#staged:} "* ]] || run_case "$t" hooks "$SCENARIO_TIMEOUT" python3 -B mysql-test/duckdb/cdc_staged_apply_integration.py "${t#staged:}" ;;
        esac
      done
    fi
  fi

  log "done: $FAILED failed"
  [ "$FAILED" -eq 0 ]
}

do_start() {
  mkdir -p "$RES"
  local pid
  pid=$(cat "$BASE/run.pid" 2> /dev/null || true)
  if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then die "a run is already going (pid $pid)"; fi
  rm -f "$RES/node.rc"
  : > "$RES/run.log"
  setsid nohup bash "$SELF" run "$@" >> "$RES/run.log" 2>&1 < /dev/null &
  echo "$!" > "$BASE/run.pid"
  chmod -R a+rX "$RES"
  echo "started pid $! ; log $RES/run.log"
}

do_wait() {
  local limit=${1:-0} lines=${2:-+1} pid rc=0
  case $lines in +1 | [0-9] | [0-9][0-9] | [0-9][0-9][0-9]) ;; *) die "wait: LINES must be +1 or a number below 1000" ;; esac
  echo "$WAIT_MARK"
  pid=$(cat "$BASE/run.pid" 2> /dev/null || true)
  case $pid in '' | *[!0-9]*) die "no run was started" ;; esac
  if [ "$limit" -gt 0 ]; then
    timeout "$limit" tail -n "$lines" --pid="$pid" -f "$RES/run.log" || rc=$?
    if [ "$rc" -eq 124 ]; then echo "itest_node: the run (pid $pid) is still going after ${limit}s" >&2; exit 124; fi
  else
    tail -n "$lines" --pid="$pid" -f "$RES/run.log"
  fi
  [ -f "$RES/node.rc" ] || die "the run ended without writing node.rc"
  exit "$(cat "$RES/node.rc")"
}

do_status() {
  local pid
  pid=$(cat "$BASE/run.pid" 2> /dev/null || true)
  if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then echo "running (pid $pid)"; elif [ -f "$RES/node.rc" ]; then echo "finished, rc=$(cat "$RES/node.rc")"; else echo "not running"; fi
  if [ -f "$RES/results.tsv" ]; then cat "$RES/results.tsv"; fi
  return 0
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
cmd=$1
shift
case $cmd in
  run) as_root run "$@"; do_run "$@" ;;
  start) as_root start "$@"; do_start "$@" ;;
  wait) do_wait "$@" ;;
  status) do_status ;;
  _fn) "$@" ;;
  -h | --help | help) usage ;;
  *) usage >&2; exit 2 ;;
esac
