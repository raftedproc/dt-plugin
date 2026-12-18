#!/usr/bin/env bash
set -uo pipefail

AWS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

cat > "$tmp/stand" <<'X'
#!/usr/bin/env bash
shift 2
cmd=$1
shift
if [ -n "${FAKE_REFUSE_FIRST:-}" ]; then
  seen=$(cat "$FAKE_DIR/seen" 2>/dev/null || echo 0)
  seen=$((seen + 1))
  echo "$seen" > "$FAKE_DIR/seen"
  if [ "$seen" -le "$FAKE_REFUSE_FIRST" ]; then echo "ssh: connect to host port 22: Connection refused" >&2; exit 255; fi
fi
if [ "$cmd" = ssh ]; then
  calls=$(cat "$FAKE_DIR/heads" 2>/dev/null || echo 0)
  calls=$((calls + 1))
  echo "$calls" > "$FAKE_DIR/heads"
  position=4096
  if [ -n "${FAKE_MOVE_AFTER:-}" ] && [ "$calls" -gt "$FAKE_MOVE_AFTER" ]; then position=8192; fi
  if [ -n "${FAKE_MOVING:-}" ]; then position=$((4096 + calls)); fi
  printf 'mariadb-bin.000007\t%s\t\t\n' "$position"
  exit 0
fi
[ "$cmd" = script ] || exit 0
role=$1
case $(head -c 4096 "$2") in
  *CONTENT_JOBS*)
    [ "${FAKE_HASH_FAIL:-}" != "$role" ] || exit 1
    cat "$FAKE_DIR/content.$role"
    ;;
  *)
    [ "${FAKE_PROBE_EMPTY:-}" = "$role" ] || echo "sysbench=${FAKE_SYSBENCH:-0}"
    if [ "$role" = replica ]; then
      echo "status_duckdb_cdc_state=${FAKE_STATE:-RUNNING}"
      if [ -n "${FAKE_CATCHING_UP:-}" ]; then
        polls=$(cat "$FAKE_DIR/polls" 2>/dev/null || echo 0)
        polls=$((polls + 1))
        echo "$polls" > "$FAKE_DIR/polls"
        echo "status_duckdb_cdc_received=$((500 + polls))"
        echo "status_duckdb_cdc_applied=$((500 + polls))"
      else
        echo "status_duckdb_cdc_received=500"
        echo "status_duckdb_cdc_applied=${FAKE_APPLIED:-500}"
      fi
      echo "status_duckdb_cdc_backlog_records=0"
      echo "status_duckdb_cdc_buffered_records=0"
      echo "status_duckdb_cdc_source_connected=1"
    fi
    ;;
esac
X
chmod +x "$tmp/stand"

content() {
  local role=$1 tables=$2 odd=${3:-} n
  for n in $(seq 1 "$tables"); do
    if [ "$n" = "$odd" ]; then echo "sha_sbtest$n=ffff$n"; else echo "sha_sbtest$n=abcd$n"; fi
  done > "$tmp/fake/content.$role"
}

run() {
  rm -rf "$tmp/fake" "$tmp/out" "$tmp/mismatch"
  mkdir -p "$tmp/fake"
  content source 8
  content replica "${REPLICA_TABLES:-8}" "${REPLICA_ODD:-}"
  FAKE_DIR=$tmp/fake OUT=$tmp/out MISMATCH_FILE=$tmp/mismatch STAND_CMD=$tmp/stand POLL_S=0 WAIT_S=${WAIT_S:-2} \
    bash "$AWS_DIR/content_check.sh" arm-article htap-cdc4 > "$tmp/log" 2>&1
}

run
rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c 'yes$' "$tmp/out/content.tsv")" -eq 8 ] && [ ! -e "$tmp/mismatch" ]; then pass "equal tables pass"; else fail "equal tables: rc=$rc"; cat "$tmp/log"; fi

REPLICA_ODD=5 run
rc=$?
if [ "$rc" -eq 1 ] && grep -q "^sbtest5.*no$" "$tmp/out/content.tsv" && [ "$(grep -c 'yes$' "$tmp/out/content.tsv")" -eq 7 ] && grep -q "1 of 8 tables differ" "$tmp/mismatch"; then pass "a different table fails and is named"; else fail "different table: rc=$rc"; cat "$tmp/log"; fi

REPLICA_TABLES=7 run
rc=$?
if [ "$rc" -eq 1 ] && grep -q "^sbtest8.*missing.*no$" "$tmp/out/content.tsv"; then pass "a table missing on the replica fails"; else fail "missing table: rc=$rc"; cat "$tmp/log"; fi

FAKE_APPLIED=499 run
rc=$?
if [ "$rc" -eq 3 ] && [ ! -f "$tmp/out/content.tsv" ]; then pass "an unapplied backlog stops the check before hashing"; else fail "backlog: rc=$rc"; cat "$tmp/log"; fi

FAKE_SYSBENCH=1 run
rc=$?
if [ "$rc" -eq 3 ]; then pass "a running sysbench stops the check"; else fail "sysbench: rc=$rc"; cat "$tmp/log"; fi

FAKE_STATE=ERROR run
rc=$?
if [ "$rc" -eq 4 ] && grep -q "CDC state" "$tmp/log" && [ ! -e "$tmp/mismatch" ]; then pass "a CDC error is a failed check, not a mismatch"; else fail "state: rc=$rc"; cat "$tmp/log"; fi

FAKE_STATE=BACKPRESSURE run
rc=$?
if [ "$rc" -eq 3 ] && grep -q "state=BACKPRESSURE" "$tmp/log"; then pass "a replica under backpressure is waited for"; else fail "backpressure: rc=$rc"; cat "$tmp/log"; fi

FAKE_CATCHING_UP=1 run
rc=$?
if [ "$rc" -eq 3 ] && [ ! -f "$tmp/out/content.tsv" ]; then pass "a replica that still receives is not quiet"; else fail "catching up: rc=$rc"; cat "$tmp/log"; fi

rm -f "$tmp/fake/seen" 2>/dev/null
FAKE_REFUSE_FIRST=2 run
rc=$?
if [ "$rc" -eq 0 ] && grep -q "asking again" "$tmp/log" && [ -f "$tmp/out/content.tsv" ]; then pass "a node that refuses a probe is asked again"; else fail "refused probe: rc=$rc"; cat "$tmp/log"; fi

FAKE_PROBE_EMPTY=client run
rc=$?
if [ "$rc" -eq 4 ]; then pass "an empty probe is a failed check"; else fail "empty probe: rc=$rc"; cat "$tmp/log"; fi

FAKE_MOVING=1 run
rc=$?
if [ "$rc" -eq 3 ] && [ ! -f "$tmp/out/content.tsv" ]; then pass "a moving binlog head is not quiet"; else fail "moving head: rc=$rc"; cat "$tmp/log"; fi

FAKE_MOVE_AFTER=4 run
rc=$?
if [ "$rc" -eq 3 ] && grep -q "written to during the check" "$tmp/log"; then pass "a write during hashing fails the check"; else fail "write during hashing: rc=$rc"; cat "$tmp/log"; fi

FAKE_HASH_FAIL=replica run
rc=$?
if [ "$rc" -eq 4 ] && grep -q "hashing on the replica failed" "$tmp/log" && [ ! -e "$tmp/mismatch" ]; then pass "a failed hash job is a failed check, not a mismatch"; else fail "hash failure: rc=$rc"; cat "$tmp/log"; fi

mkdir -p "$tmp/bin"
cat > "$tmp/bin/sudo" <<'X'
#!/usr/bin/env bash
case "$*" in
  *information_schema*) printf 'sbtest1\nsbtest2\nsbtest3\n' ;;
  *sbtest2*) [ -z "${FAKE_BAD_TABLE:-}" ] || exit 1; printf '1\t5\tx\ty\n' ;;
  *) printf '1\t5\tx\ty\n2\t6\tz\tw\n' ;;
esac
X
chmod +x "$tmp/bin/sudo"
out=$(PATH=$tmp/bin:$PATH bash "$AWS_DIR/node_content.sh" 2>"$tmp/err")
rc=$?
want1=$(printf '1\t5\tx\ty\n2\t6\tz\tw\n' | sha256sum | cut -d' ' -f1)
want2=$(printf '1\t5\tx\ty\n' | sha256sum | cut -d' ' -f1)
if [ "$rc" -eq 0 ] && [ "$out" = "$(printf 'sha_sbtest1=%s\nsha_sbtest2=%s\nsha_sbtest3=%s' "$want1" "$want2" "$want1")" ]; then pass "node_content.sh hashes every table in order"; else fail "node_content.sh: rc=$rc out=$out"; cat "$tmp/err"; fi
out=$(FAKE_BAD_TABLE=1 PATH=$tmp/bin:$PATH bash "$AWS_DIR/node_content.sh" 2>"$tmp/err")
rc=$?
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q "hashing sbtest2 failed" "$tmp/err"; then pass "node_content.sh fails when one table cannot be read"; else fail "node_content.sh failure: rc=$rc out=$out"; cat "$tmp/err"; fi

[ "$FAILED" -eq 0 ] || { echo "$FAILED failed"; exit 1; }
echo "all passed"
