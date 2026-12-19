#!/usr/bin/env bash
set -uo pipefail

AWS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

g() { git -c user.name=t -c user.email=t@t -c protocol.file.allow=always "$@"; }
mkdir -p "$tmp/sub" "$tmp/eng"
( cd "$tmp/sub" && g init -q && echo sub > lib.txt && g add lib.txt && g commit -qm sub ) || fail "submodule fixture"
( cd "$tmp/eng" && g init -q && echo '#!/bin/sh' > build.sh && echo 'SET(V "1")' > VERSIONS && g add build.sh VERSIONS \
  && g submodule -q add "$tmp/sub" third_parties/sub && g commit -qm eng ) > /dev/null 2>&1 || fail "engine fixture"
subsha=$(git -C "$tmp/sub" rev-parse HEAD)
engsha=$(git -C "$tmp/eng" rev-parse HEAD)
echo dirty >> "$tmp/eng/build.sh"
out=$(bash "$AWS_DIR/itest.sh" pack-engine "$tmp/eng" "$tmp/engine.tar.gz" 2>&1)
rc=$?
mkdir -p "$tmp/x"
tar -xzf "$tmp/engine.tar.gz" -C "$tmp/x" 2> /dev/null
if [ "$rc" -eq 0 ] && [ "$(cat "$tmp/x/engine/third_parties/sub/lib.txt" 2> /dev/null)" = sub ] && grep -q "^engine_commit=$engsha" "$tmp/x/engine/MANIFEST" \
  && grep -q "^submodule third_parties/sub=$subsha" "$tmp/x/engine/MANIFEST" && ! grep -q dirty "$tmp/x/engine/build.sh"; then
  pass "pack-engine packs the commit and its submodule at the pinned commit, not the working tree"
else
  fail "pack-engine (rc=$rc): $out"
fi
out=$(bash "$AWS_DIR/itest.sh" pack-engine "$tmp/eng" "$tmp/bad.tar.gz" no-such-commit 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && [ ! -f "$tmp/bad.tar.gz" ]; then pass "pack-engine refuses an unknown commit"; else fail "pack-engine with a bad commit: $out"; fi

cat > "$tmp/stand" <<'X'
#!/usr/bin/env bash
shift 2
printf '%s\n' "$*" >> "$FAKE_LOG"
case $1 in
  ssh)
    case $3 in
      *" wait "*)
        if [ -n "${FAKE_WAIT_SEQ:-}" ] && [ -s "$FAKE_WAIT_SEQ" ]; then
          rc=$(head -1 "$FAKE_WAIT_SEQ")
          tail -n +2 "$FAKE_WAIT_SEQ" > "$FAKE_WAIT_SEQ.n"
          mv "$FAKE_WAIT_SEQ.n" "$FAKE_WAIT_SEQ"
          exit "$rc"
        fi
        exit "${FAKE_NODE_RC:-0}"
        ;;
    esac
    ;;
  rsync)
    shift 2
    for a in "$@"; do last=$a; done
    case $* in
      *":cdc-itest/results/"*) printf 'name\tpair\tchecks\tstatus\tseconds\tdetail\nx\tproduct\t3\tfail\t1\texit 1\n' > "$last/results.tsv" ;;
      *) cp -R "${@: -2:1}" "$FAKE_PUSHED" ;;
    esac
    ;;
  down) exit "${FAKE_DOWN_RC:-0}" ;;
esac
exit 0
X
chmod +x "$tmp/stand"
export CDC_ITEST_STAND=$tmp/stand FAKE_LOG=$tmp/log FAKE_PUSHED=$tmp/pushed CDC_BENCH_STATE_ROOT=$tmp/state
dest=$tmp/state/htap-cdcbuild/itest

: > "$tmp/log"
out=$(FAKE_NODE_RC=1 bash "$AWS_DIR/itest.sh" run --engine-tar "$tmp/engine.tar.gz" --only unit,staged:plans 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && [ -f "$dest/results.tsv" ] && grep -q 'fail=1' <<< "$out"; then pass "run exits non-zero when the node run fails and still pulls the results"; else fail "run with a failing node (rc=$rc): $out"; fi
if grep -q 'itest_node.sh start --only unit,staged:plans' "$tmp/log"; then pass "run passes --only to the node"; else fail "start command: $(cat "$tmp/log")"; fi
listing=$(tar -tzf "$tmp/pushed/plugin.tar.gz" 2> /dev/null)
if [ -f "$tmp/pushed/engine.tar.gz" ] && [ -f "$tmp/pushed/itest_node.sh" ] && grep -q '^plugin_commit=' "$tmp/pushed/meta.env" \
  && grep -q '^plugin/infra/bench/aws/stand.sh$' <<< "$listing" && ! grep -Eq '/secrets\.yml$|/bench\.env$|\.auto\.tfvars$' <<< "$listing"; then
  pass "push ships git archive of the plugin, the engine tarball, the node script and meta.env, without secrets or stand state"
else
  fail "pushed files: $(ls "$tmp/pushed" 2>&1)"
fi
if awk '/^ssh build .*wait/ {w = NR} /^rsync build .*cdc-itest\/results/ {p = NR} END {exit !(w && p > w)}' "$tmp/log"; then pass "results are pulled after the wait"; else fail "order: $(cat "$tmp/log")"; fi

rm -rf "$tmp/pushed"
: > "$tmp/log"
out=$(FAKE_NODE_RC=0 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^up --yes' <<< "$(head -1 "$tmp/log")" && grep -q '^down --yes' <<< "$(tail -1 "$tmp/log")"; then pass "all brings the stand up, runs and destroys it"; else fail "all (rc=$rc): $out $(cat "$tmp/log")"; fi

: > "$tmp/log"
out=$(FAKE_NODE_RC=3 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && grep -q '^down --yes' <<< "$(tail -1 "$tmp/log")"; then pass "all destroys the stand after a failed run as well and keeps the failure"; else fail "all with a failing node (rc=$rc): $(cat "$tmp/log")"; fi

: > "$tmp/log"
out=$(bash "$AWS_DIR/itest.sh" run --engine-tar "$tmp/engine.tar.gz" --only 'unit;rm -rf /' 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q 'start' "$tmp/log"; then pass "an --only list with shell characters is refused before it reaches the node"; else fail "--only with shell characters: $out $(cat "$tmp/log")"; fi

: > "$tmp/log"
printf '255\n1\n' > "$tmp/seq"
out=$(FAKE_WAIT_SEQ=$tmp/seq bash "$AWS_DIR/itest.sh" run --engine-tar "$tmp/engine.tar.gz" 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && [ "$(grep -c 'itest_node.sh wait ' "$tmp/log")" -eq 2 ] && grep -q 'itest_node.sh wait [0-9]* 20$' "$tmp/log" && grep -q 'attaching again' <<< "$out"; then
  pass "a dropped ssh session during wait is attached again and the node's own status decides"
else
  fail "re-attach after an ssh drop (rc=$rc): $out $(cat "$tmp/log")"
fi
: > "$tmp/log"
out=$(FAKE_NODE_RC=255 CDC_ITEST_SSH_LOST_MIN=0 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -eq 255 ] && ! grep -q '^down' "$tmp/log" && grep -q '^grace 120$' "$tmp/log"; then
  pass "all keeps an unreachable stand for the grace period instead of destroying it under a running node"
else
  fail "all with an unreachable node (rc=$rc): $out $(cat "$tmp/log")"
fi

mkdir -p "$tmp/sum/a" "$tmp/sum/b"
printf '{"status": "pass", "checks": [1, 2], "apply_path": "defaults", "apply_switches": "1\\t1\\t1"}' > "$tmp/sum/a/x-summary.json"
out=$(bash "$AWS_DIR/itest_node.sh" _fn summarize "$tmp/sum/a" defaults=1,1,1)
if [ "$out" = "$(printf '2\t1\t')" ]; then pass "a product-defaults summary with the switches on passes"; else fail "summarize defaults: '$out'"; fi
out=$(bash "$AWS_DIR/itest_node.sh" _fn summarize "$tmp/sum/a" legacy=0,0,0)
if grep -q 'expected legacy' <<< "$out"; then pass "a summary whose target ran another apply path than its pair fails"; else fail "summarize mismatch: '$out'"; fi
printf '{"status": "pass", "checks": [1]}' > "$tmp/sum/b/y-summary.json"
out=$(bash "$AWS_DIR/itest_node.sh" _fn summarize "$tmp/sum/b" defaults=1,1,1)
if grep -q 'no summary records the apply switches' <<< "$out"; then pass "a product run whose summaries do not show the apply switches fails"; else fail "summarize without switches: '$out'"; fi

out=$(bash "$AWS_DIR/itest_node.sh" status 2>&1)
if grep -q 'not running' <<< "$out"; then pass "itest_node.sh status works without a run"; else fail "itest_node.sh status: $out"; fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: itest.sh checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
