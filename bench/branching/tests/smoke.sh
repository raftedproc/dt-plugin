#!/usr/bin/env bash
# smoke.sh - static and offline checks for bench/branching.
#
# Nothing here needs root, loop devices, MariaDB or branchctl: the checks cover
# syntax, --help, the dry-run plan, the CSV/JSON contract of measure.py and
# summarize.py, and the path guards of lib/common.sh. A green run means "the
# code is consistent", not "the scenario works on this host" - the live
# checklist is in README.md, section 9.
#
# Usage: bash bench/branching/tests/smoke.sh [-q]
# Exit codes: 0 ok, 1 a check failed.

set -euo pipefail

MDB_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/common.sh
. "$MDB_SCRIPT_DIR/lib/common.sh"

QUIET=0
if [ "${1:-}" = "-q" ]; then QUIET=1; fi
CHECKS=0
FAILURES=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/mdb-branching-smoke.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

ok() {
  CHECKS=$((CHECKS + 1))
  if [ "$QUIET" -eq 0 ]; then printf "ok   %s\n" "$*"; fi
}

fail() {
  CHECKS=$((CHECKS + 1))
  FAILURES=$((FAILURES + 1))
  printf "FAIL %s\n" "$*" >&2
}

check() { # description command...
  local description=$1
  shift
  if "$@" >"$TMP/out" 2>"$TMP/err"; then ok "$description"; else
    fail "$description"; sed "s/^/     /" "$TMP/err" >&2 || true
  fi
}

contains() { # description file pattern
  local description=$1 file=$2 pattern=$3
  if grep -q -- "$pattern" "$file"; then ok "$description"; else
    fail "$description (no /$pattern/ in $file)"
  fi
}

echo "== syntax"
for script in "$MDB_SCRIPT_DIR"/*.sh "$MDB_SCRIPT_DIR"/lib/*.sh "$MDB_SCRIPT_DIR"/tests/*.sh; do
  if [ -f "$script" ]; then check "bash -n ${script##*/}" bash -n "$script"; fi
done
for module in "$MDB_SCRIPT_DIR"/measure.py "$MDB_SCRIPT_DIR"/summarize.py; do
  if [ -f "$module" ]; then
    check "py_compile ${module##*/}" env PYTHONDONTWRITEBYTECODE=1 python3 -m py_compile "$module"
  fi
done

echo "== help and dry-run"
for script in prepare_fs.sh run_branch_bench.sh check_env.sh dry_run.sh; do
  check "--help $script" bash "$MDB_SCRIPT_DIR/$script" --help
done
check "prepare_fs --dry-run" bash "$MDB_SCRIPT_DIR/prepare_fs.sh" --fs btrfs --size 10 --dry-run
check "run_branch_bench --dry-run" bash "$MDB_SCRIPT_DIR/run_branch_bench.sh" --fs btrfs --size 10 --runs 1 --dry-run
check "dry_run default" bash "$MDB_SCRIPT_DIR/dry_run.sh"
check "dry_run full" bash "$MDB_SCRIPT_DIR/dry_run.sh" --fs xfs --size 10 --full
bash "$MDB_SCRIPT_DIR/dry_run.sh" --fs btrfs --size 10 >"$TMP/dry.txt"
contains "dry-run prints prepare_fs" "$TMP/dry.txt" "prepare_fs.sh --fs btrfs --size 10"
contains "dry-run prints run_branch_bench" "$TMP/dry.txt" "run_branch_bench.sh --fs btrfs --size 10"
contains "dry-run prints summarize" "$TMP/dry.txt" "summarize.py"
bash "$MDB_SCRIPT_DIR/dry_run.sh" --fs btrfs --size 10 --commands-only >"$TMP/cmd.txt"
if grep -q "^#" "$TMP/cmd.txt"; then fail "--commands-only leaked comments"; else ok "--commands-only has no comments"; fi

echo "== usage errors"
rc=0
bash "$MDB_SCRIPT_DIR/run_branch_bench.sh" --fs btrfs >"$TMP/out" 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok "missing --size exits 2"; else fail "missing --size must exit 2 (rc=$rc)"; fi
if bash "$MDB_SCRIPT_DIR/prepare_fs.sh" --fs ext4 --size 10 >"$TMP/out" 2>&1; then
  fail "unknown --fs must fail"
else
  ok "unknown --fs is rejected"
fi

echo "== measure.py"
check "measure.py selfcheck" python3 "$MDB_SCRIPT_DIR/measure.py" selfcheck
check "measure.py probe" python3 "$MDB_SCRIPT_DIR/measure.py" probe \
  --phase after-fill --mount "$TMP" --tree "tree=$TMP" --csv "$TMP/metrics.csv"
contains "probe wrote a header" "$TMP/metrics.csv" "^timestamp,label,run,phase,metric,value,unit,fs,size_gib,note$"
contains "probe wrote df metrics" "$TMP/metrics.csv" "space_df_total_bytes"

cat >"$TMP/sysbench.txt" <<'EOF'
SQL statistics:
    transactions:                        1403   (140.21 per sec.)
    queries:                             4211   (420.63 per sec.)
    ignored errors:                      2      (0.20 per sec.)
    reconnects:                          0      (0.00 per sec.)

General statistics:
    total time:                          10.0032s

Latency (ms):
         min:                                    2.31
         avg:                                   28.44
         max:                                  391.20
         95th percentile:                       70.11
         sum:                                39899.14
EOF
check "measure.py sysbench" python3 "$MDB_SCRIPT_DIR/measure.py" sysbench \
  --file "$TMP/sysbench.txt" --phase write --metric-prefix write_branch --csv "$TMP/metrics.csv"
contains "sysbench tps parsed" "$TMP/metrics.csv" "write_branch_tps,140.210000"

cat >"$TMP/branchctl" <<'EOF'
#!/bin/sh
cat <<JSON
{"root":"/var/tmp/x","phase":"ready","storage_error":null,"mariadb_version":"13.2.1",
 "instances":{"main":{"phase":"ready","running":true,"pid":4242,
   "socket":"/var/tmp/x/run/main/server.sock","datadir":"/var/tmp/x/fs/instances/main"}},
 "snapshots":{"s1":{"source":"main","marker":"m","phase":"ready","online":false}}}
JSON
EOF
chmod +x "$TMP/branchctl"
field=$(python3 "$MDB_SCRIPT_DIR/measure.py" lab --branchctl "$TMP/branchctl" \
  --lab-root /var/tmp/x --instance main --field socket)
if [ "$field" = "/var/tmp/x/run/main/server.sock" ]; then ok "lab field lookup"; else fail "lab field lookup: $field"; fi

echo "== summarize.py"
python3 - "$TMP/runs" <<'EOF'
import csv, datetime, os, sys
root = sys.argv[1]
os.makedirs(root, exist_ok=True)
header = ["timestamp", "label", "run", "phase", "metric", "value", "unit", "fs", "size_gib", "note"]
stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
rows = []
def add(fs, run, phase, metric, value, unit):
    rows.append([stamp, "smoke", run, phase, metric, value, unit, fs, 10, ""])
for fs, bias in (("btrfs", 1.0), ("xfs", 1.4)):
    add(fs, 0, "after-fill", "space_main_total_bytes", 4 * 1024 ** 3, "bytes")
    add(fs, 0, "baseline", "write_baseline_tps", 900.0 / bias, "tps")
    for run in (1, 2, 3):
        add(fs, run, "snapshot", "snapshot_cmd_ms", 2000.0 * bias + run, "ms")
        add(fs, run, "snapshot", "snapshot_downtime_ms", 1900.0 * bias, "ms")
        add(fs, run, "branch", "branch_cmd_ms", 3000.0 * bias + run, "ms")
        add(fs, run, "after-branch", "space_branch_exclusive_bytes", 300 * 1024 ** 2 * bias, "bytes")
        add(fs, run, "write", "write_branch_tps", 880.0 / bias, "tps")
with open(os.path.join(root, "metrics.csv"), "w", newline="") as handle:
    writer = csv.writer(handle)
    writer.writerow(header)
    writer.writerows(rows)
EOF
check "summarize.py runs" python3 "$MDB_SCRIPT_DIR/summarize.py" "$TMP/runs" --quiet
contains "summary has the size x fs columns" "$TMP/runs/summary.md" "btrfs 10G"
contains "summary has an IQR cell" "$TMP/runs/summary.md" "\[.*-.*\]"
contains "summary has derived metrics" "$TMP/runs/summary.md" "write_slowdown_pct"
contains "summary csv has medians" "$TMP/runs/summary.csv" "median"
if [ -s "$TMP/runs/summary.json" ] && python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$TMP/runs/summary.json"; then
  ok "summary.json parses"
else
  fail "summary.json is not valid JSON"
fi
rc=0
python3 "$MDB_SCRIPT_DIR/summarize.py" "$TMP/empty" >"$TMP/out" 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok "summarize without data exits 2"; else fail "summarize without data must exit 2 (rc=$rc)"; fi

echo "== guards"
export MDB_ROOT=$TMP/guardroot
export MDB_DRY_RUN=1
mkdir -p "$MDB_ROOT"
printf "%s\n" "$MDB_MARKER_TEXT" >"$MDB_ROOT/$MDB_ROOT_MARKER"
set +e
( mb_safe_rm_rf /etc ) >"$TMP/out" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -q "refusing" "$TMP/out"; then ok "refuses to remove /etc"; else fail "refuses to remove /etc (rc=$rc)"; fi
( mb_safe_rm_rf /var/tmp ) >"$TMP/out" 2>&1; rc=$?
if [ "$rc" -ne 0 ]; then ok "refuses to remove /var/tmp"; else fail "refuses to remove /var/tmp"; fi
( mb_safe_rm_rf "$MDB_ROOT" ) >"$TMP/out" 2>&1; rc=$?
if [ "$rc" -ne 0 ]; then ok "refuses to remove the root itself"; else fail "refuses to remove the root itself"; fi
( mb_safe_rm_rf /var/tmp/definitely-not-our-root/child ) >"$TMP/out" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -q "outside" "$TMP/out"; then ok "refuses a path outside the root"; else fail "refuses a path outside the root (rc=$rc)"; fi
( mb_safe_rm_rf "$MDB_ROOT/images" ) >"$TMP/out" 2>&1; rc=$?
if [ "$rc" -eq 0 ] && grep -q "DRY: rm -rf" "$TMP/out"; then ok "allows a path under the root (dry run)"; else fail "allows a path under the root (rc=$rc)"; fi
( mb_require_label ../escape ) >"$TMP/out" 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "rejects a label with a path"; else fail "rejects a label with a path (rc=$rc)"; fi
set -e
unset MDB_ROOT MDB_DRY_RUN

echo "== check_env.sh"
bash "$MDB_SCRIPT_DIR/check_env.sh" --fs btrfs --json >"$TMP/env.json" 2>"$TMP/env.err" || true
if python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d['checks']" "$TMP/env.json"; then
  ok "check_env --json is valid JSON"
else
  fail "check_env --json is not valid JSON"
fi

if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck" shellcheck --shell=bash --external-sources --severity=style \
    "$MDB_SCRIPT_DIR"/lib/common.sh "$MDB_SCRIPT_DIR"/*.sh "$MDB_SCRIPT_DIR"/tests/*.sh
else
  ok "shellcheck skipped (not installed)"
fi

echo
if [ "$FAILURES" -eq 0 ]; then
  printf "OK: %s checks passed\n" "$CHECKS"
  exit 0
fi
printf "FAILED: %s of %s checks\n" "$FAILURES" "$CHECKS" >&2
exit 1