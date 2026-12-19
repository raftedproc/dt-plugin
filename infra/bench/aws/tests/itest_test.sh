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
mark() { echo "==> itest_node wait attached"; }
case $1 in
  up) exit "${FAKE_UP_RC:-0}" ;;
  credcheck) exit "${FAKE_CRED_RC:-0}" ;;
  count) echo "${FAKE_COUNT:-instances=0 volumes=0}" ;;
  ssh)
    case $3 in
      *run.pid*) echo "${FAKE_NODE_STATE:-idle}" ;;
      *" wait "*)
        echo "tries=${BENCH_SSH_CONNECT_TRIES:-}" >> "$FAKE_LOG"
        if [ -n "${FAKE_WAIT_SLEEP:-}" ]; then mark; sleep "$FAKE_WAIT_SLEEP"; fi
        if [ -n "${FAKE_WAIT_SEQ:-}" ] && [ -s "$FAKE_WAIT_SEQ" ]; then
          e=$(head -1 "$FAKE_WAIT_SEQ")
          tail -n +2 "$FAKE_WAIT_SEQ" > "$FAKE_WAIT_SEQ.n"
          mv "$FAKE_WAIT_SEQ.n" "$FAKE_WAIT_SEQ"
          case $e in *m) mark; echo "node log line"; e=${e%m} ;; esac
          exit "$e"
        fi
        rc=${FAKE_NODE_RC:-0}
        [ "$rc" -eq 255 ] || { mark; echo "node log line"; }
        exit "$rc"
        ;;
    esac
    ;;
  rsync)
    shift 2
    for a in "$@"; do last=$a; done
    case $* in
      *":cdc-itest/results/"*) [ "${FAKE_PULL_RC:-0}" -eq 0 ] || exit "$FAKE_PULL_RC"; printf 'name\tpair\tchecks\tstatus\tseconds\tdetail\nx\tproduct\t3\tfail\t1\texit 1\n' > "$last/results.tsv" ;;
      *) [ "${FAKE_PUSH_RC:-0}" -eq 0 ] || exit "$FAKE_PUSH_RC"; cp -R "${@: -2:1}" "$FAKE_PUSHED" ;;
    esac
    ;;
  down)
    if [ -n "${FAKE_PGID_LOG:-}" ]; then awk '{print $5}' "/proc/$$/stat" >> "$FAKE_PGID_LOG"; fi
    exit "${FAKE_DOWN_RC:-0}"
    ;;
esac
exit 0
X
chmod +x "$tmp/stand"
export CDC_ITEST_STAND=$tmp/stand FAKE_LOG=$tmp/log FAKE_PUSHED=$tmp/pushed CDC_BENCH_STATE_ROOT=$tmp/state CDC_ITEST_SSH_RETRY_SEC=0
dest=$tmp/state/htap-cdcbuild/itest

: > "$tmp/log"
out=$(FAKE_NODE_RC=1 bash "$AWS_DIR/itest.sh" run --engine-tar "$tmp/engine.tar.gz" --only unit,staged:plans 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && [ -f "$dest/results.tsv" ] && grep -q "fail=1" <<< "$out"; then pass "run exits non-zero when the node run fails and still pulls the results"; else fail "run exits non-zero when the node run fails and still pulls the results (rc=$rc): $out $(cat "$tmp/log")"; fi
if grep -q "itest_node.sh start --only unit,staged:plans" "$tmp/log"; then pass "run passes --only to the node"; else fail "run passes --only to the node (rc=$rc): $out $(cat "$tmp/log")"; fi
if ! grep -q "itest_node wait attached" <<< "$out" && grep -q "node log line" <<< "$out"; then pass "the wait marker line is not shown and the node log is"; else fail "the wait marker line is not shown and the node log is (rc=$rc): $out $(cat "$tmp/log")"; fi
if grep -qx "tries=1" "$tmp/log"; then pass "wait runs its ssh with a single connection try"; else fail "wait runs its ssh with a single connection try (rc=$rc): $out $(cat "$tmp/log")"; fi
listing=$(tar -tzf "$tmp/pushed/plugin.tar.gz" 2> /dev/null)
head_sha=$(git -C "$AWS_DIR" rev-parse HEAD)
if [ -f "$tmp/pushed/engine.tar.gz" ] && [ -f "$tmp/pushed/itest_node.sh" ] && grep -q "^plugin_commit=$head_sha" "$tmp/pushed/meta.env" && grep -q "^engine_commit=$engsha" "$tmp/pushed/meta.env" && grep -q "^node_script_sha256=[0-9a-f]\{64\}$" "$tmp/pushed/meta.env" && grep -q "^plugin/infra/bench/aws/stand.sh$" <<< "$listing" && grep -q "^plugin/ITEST_MANIFEST$" <<< "$listing" && ! grep -Eq "/secrets\.yml$|/bench\.env$|\.auto\.tfvars$" <<< "$listing"; then pass "push ships the plugin at a commit with its manifest, the engine tarball, the node script and meta.env, without secrets"; else fail "push ships the plugin at a commit with its manifest, the engine tarball, the node script and meta.env, without secrets (rc=$rc): $out $(cat "$tmp/log")"; fi
if awk "/run.pid/ {s = s ? s : NR} /^rsync build -rt --delete .*\/in\// {u = NR} /^ssh build .*wait/ {w = NR} /^rsync build .*cdc-itest\/results/ {p = NR} END {exit !(s && u > s && w > u && p > w)}" "$tmp/log"; then pass "the node state is checked before the push, and results are pulled after the wait"; else fail "the node state is checked before the push, and results are pulled after the wait (rc=$rc): $out $(cat "$tmp/log")"; fi
if awk '/^rsync/ && !/^rsync build -rt --delete [^ ]+ [^ ]+$/ {bad = 1} END {exit bad}' "$tmp/log"; then pass "no rsync call asks for compression or other flags openrsync may lack"; else fail "no rsync call asks for compression or other flags openrsync may lack (rc=$rc): $out $(cat "$tmp/log")"; fi

: > "$tmp/log"
out=$(FAKE_NODE_STATE="running 4242" bash "$AWS_DIR/itest.sh" run --engine-tar "$tmp/engine.tar.gz" 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q "^rsync" "$tmp/log" && ! grep -q "itest_node.sh start" "$tmp/log" && grep -q "still going" <<< "$out"; then pass "run refuses to push while a node run is going"; else fail "run refuses to push while a node run is going (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_PUSH_RC=12 bash "$AWS_DIR/itest.sh" run --engine-tar "$tmp/engine.tar.gz" 2>&1)
rc=$?
if [ "$rc" -eq 12 ] && ! grep -q "itest_node.sh start" "$tmp/log"; then pass "a failed push stops run before start"; else fail "a failed push stops run before start (rc=$rc): $out $(cat "$tmp/log")"; fi

rm -rf "$tmp/pushed"
: > "$tmp/log"
out=$(FAKE_NODE_RC=0 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(sed -n 1p "$tmp/log")" = "credcheck 540" ] && [ "$(sed -n 2p "$tmp/log")" = count ] && [ "$(sed -n 3p "$tmp/log")" = "up --yes" ] && grep -q "^down --yes" <<< "$(tail -1 "$tmp/log")" && grep -q "itest.sh all: rc=0, stand destroyed; log .*itest-all.log" <<< "$out" && grep -q "pushed plugin" "$tmp/state/htap-cdcbuild/itest-all.log"; then pass "all checks credentials and existing instances, brings the stand up, runs, destroys it and logs to itest-all.log"; else fail "all brings the stand up, runs and destroys it (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_NODE_RC=3 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -eq 3 ] && grep -q "^down --yes" <<< "$(tail -1 "$tmp/log")"; then pass "all destroys the stand after a failed run as well and keeps the failure"; else fail "all destroys the stand after a failed run as well and keeps the failure (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_PUSH_RC=12 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -eq 12 ] && grep -q "^down --yes" <<< "$(tail -1 "$tmp/log")"; then pass "all destroys the stand when the push fails after up"; else fail "all destroys the stand when the push fails after up (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_NODE_STATE=garbage bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && grep -q "^down --yes" <<< "$(tail -1 "$tmp/log")"; then pass "all destroys the stand when a step after up errors out"; else fail "all destroys the stand when a step after up errors out (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_UP_RC=255 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -eq 255 ] && grep -q "^down --yes" "$tmp/log" && ! grep -q "^grace" "$tmp/log"; then pass "a 255 from up destroys the stand: grace only applies after the run started"; else fail "a 255 from up destroys the stand: grace only applies after the run started (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_NODE_RC=0 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes --keep 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && ! grep -q "^down" "$tmp/log"; then pass "all --keep leaves the stand up"; else fail "all --keep leaves the stand up (rc=$rc): $out $(cat "$tmp/log")"; fi

: > "$tmp/log"
FAKE_WAIT_SLEEP=30 setsid bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes > "$tmp/sig.out" 2>&1 &
sigpid=$!
n=0
until grep -q "tries=" "$tmp/log" || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
kill -TERM -- "-$sigpid" 2> /dev/null
wait "$sigpid"
rc=$?
out=$(cat "$tmp/sig.out")
if [ "$rc" -eq 143 ] && grep -q "^down --yes" "$tmp/log"; then pass "a TERM during the run destroys the stand"; else fail "a TERM during the run destroys the stand (rc=$rc): $out $(cat "$tmp/log")"; fi

mkdir -p "$tmp/nm/engine" && echo x > "$tmp/nm/engine/build.sh" && tar -czf "$tmp/nomanifest.tar.gz" -C "$tmp/nm" engine
: > "$tmp/log"
out=$(bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/nomanifest.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q "^up" "$tmp/log" && grep -q MANIFEST <<< "$out"; then pass "all checks the engine tarball before up"; else fail "all checks the engine tarball before up (rc=$rc): $out $(cat "$tmp/log")"; fi
mkdir -p "$tmp/plain/infra/bench/aws"
cp "$AWS_DIR/itest.sh" "$AWS_DIR/itest_node.sh" "$AWS_DIR/login_env.sh" "$tmp/plain/infra/bench/aws/"
: > "$tmp/log"
out=$(bash "$tmp/plain/infra/bench/aws/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q "^up" "$tmp/log" && grep -q "pack-plugin" <<< "$out"; then pass "on a plain copy without git, all refuses before up and points to pack-plugin"; else fail "on a plain copy without git, all refuses before up and points to pack-plugin (rc=$rc): $out $(cat "$tmp/log")"; fi
out=$(bash "$AWS_DIR/itest.sh" pack-plugin "$tmp/plugin.tar.gz" HEAD 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -q "^plugin_commit=$head_sha" <<< "$(tar -xzOf "$tmp/plugin.tar.gz" plugin/ITEST_MANIFEST)"; then pass "pack-plugin packs a commit with ITEST_MANIFEST"; else fail "pack-plugin packs a commit with ITEST_MANIFEST (rc=$rc): $out $(cat "$tmp/log")"; fi
rm -rf "$tmp/pushed"
: > "$tmp/log"
out=$(bash "$tmp/plain/infra/bench/aws/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --plugin-tar "$tmp/plugin.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -q "^plugin_commit=$head_sha" "$tmp/pushed/meta.env" && grep -q "^down --yes" "$tmp/log"; then pass "on a plain copy, all runs with --plugin-tar and ships that commit"; else fail "on a plain copy, all runs with --plugin-tar and ships that commit (rc=$rc): $out $(cat "$tmp/log")"; fi
out=$(bash "$AWS_DIR/itest.sh" run --engine-tar "$tmp/engine.tar.gz" --plugin-tar "$tmp/plugin.tar.gz" --ref HEAD 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && grep -q "exclude each other" <<< "$out"; then pass "--plugin-tar and --ref are refused together"; else fail "--plugin-tar and --ref are refused together (rc=$rc): $out $(cat "$tmp/log")"; fi

: > "$tmp/log"
out=$(bash "$AWS_DIR/itest.sh" run --engine-tar "$tmp/engine.tar.gz" --only 'unit;rm -rf /' 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q "start" "$tmp/log"; then pass "an --only list with shell characters is refused before it reaches the node"; else fail "an --only list with shell characters is refused before it reaches the node (rc=$rc): $out $(cat "$tmp/log")"; fi

: > "$tmp/log"
printf '255m\n1m\n' > "$tmp/seq"
out=$(FAKE_WAIT_SEQ=$tmp/seq bash "$AWS_DIR/itest.sh" run --engine-tar "$tmp/engine.tar.gz" 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && [ "$(grep -c "itest_node.sh wait " "$tmp/log")" -eq 2 ] && grep -q "itest_node.sh wait [0-9]* 20$" "$tmp/log" && grep -q "attaching again" <<< "$out"; then pass "a dropped ssh session during wait is attached again and the node's own status decides"; else fail "a dropped ssh session during wait is attached again and the node's own status decides (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
printf '255m\n255m\n255m\n0m\n' > "$tmp/seq"
out=$(FAKE_WAIT_SEQ=$tmp/seq CDC_ITEST_SSH_LOST_MIN=0 bash "$AWS_DIR/itest.sh" wait 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c "itest_node.sh wait " "$tmp/log")" -eq 4 ]; then pass "attempts that reached a session never count as lost"; else fail "attempts that reached a session never count as lost (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
printf '255\n255\n0m\n' > "$tmp/seq"
out=$(FAKE_WAIT_SEQ=$tmp/seq CDC_ITEST_SSH_LOST_MIN=1 bash "$AWS_DIR/itest.sh" wait 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c "itest_node.sh wait " "$tmp/log")" -eq 3 ] && grep -q "trying again in 0s" <<< "$out"; then pass "attempts without a session are paced and retried within the lost limit"; else fail "attempts without a session are paced and retried within the lost limit (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
printf '255\n255\n0m\n' > "$tmp/seq"
out=$(FAKE_WAIT_SEQ=$tmp/seq CDC_ITEST_SSH_LOST_MIN=0 bash "$AWS_DIR/itest.sh" wait 2>&1)
rc=$?
if [ "$rc" -eq 255 ] && [ "$(grep -c "itest_node.sh wait " "$tmp/log")" -eq 1 ]; then pass "wait gives up on a node that gives no session for the lost limit"; else fail "wait gives up on a node that gives no session for the lost limit (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_NODE_RC=255 CDC_ITEST_SSH_LOST_MIN=0 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -eq 255 ] && ! grep -q "^down" "$tmp/log" && grep -q "^grace 120$" "$tmp/log"; then pass "all keeps an unreachable stand for the grace period instead of destroying it under a running node"; else fail "all keeps an unreachable stand for the grace period instead of destroying it under a running node (rc=$rc): $out $(cat "$tmp/log")"; fi

: > "$tmp/log"
out=$(FAKE_NODE_RC=1 FAKE_PULL_RC=23 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -eq 255 ] && grep -q "^grace 120$" "$tmp/log" && ! grep -q "^down" "$tmp/log"; then pass "a failed pull after the run started keeps the stand for the grace period"; else fail "pull failure in all (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_COUNT="instances=1 volumes=2" bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && ! grep -Eq "^(up|down)" "$tmp/log" && grep -q "already exists" <<< "$out"; then pass "all refuses an existing stand and destroys nothing"; else fail "all on an existing stand (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_CRED_RC=1 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && ! grep -Eq "^(up|down)" "$tmp/log"; then pass "all checks the account pin and credentials before up"; else fail "all with bad credentials (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_NODE_RC=0 FAKE_DOWN_RC=1 bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && [ "$(grep -c "^down --yes" "$tmp/log")" -eq 2 ] && grep -q "^sweep --yes$" <<< "$(tail -1 "$tmp/log")" && grep -q "DOWN FAILED" <<< "$out"; then pass "a failed down is run once more, then the cluster tag is swept"; else fail "down failure (rc=$rc): $out $(cat "$tmp/log")"; fi

: > "$tmp/log"
: > "$tmp/pgid"
cat > "$tmp/sig.py" <<'PY'
import os, signal, subprocess, sys, time
itest, tmp = sys.argv[1], sys.argv[2]
def pre():
    os.setpgrp()
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
p = subprocess.Popen(["bash", itest, "all", "--engine-tar", tmp + "/engine.tar.gz", "--yes"],
                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, preexec_fn=pre)
deadline = time.time() + 60
while time.time() < deadline and "tries=" not in open(tmp + "/log").read():
    time.sleep(0.1)
p.stdout.close()
time.sleep(0.5)
os.killpg(p.pid, signal.SIGINT)
print(p.wait(timeout=120), p.pid)
PY
sig=$(FAKE_WAIT_SLEEP=30 FAKE_PGID_LOG=$tmp/pgid python3 "$tmp/sig.py" "$AWS_DIR/itest.sh" "$tmp")
read -r sigrc sigpgid <<< "$sig"
if [ "$sigrc" = 130 ] && grep -q "^down --yes" "$tmp/log" && [ -s "$tmp/pgid" ] && ! grep -qx "$sigpgid" "$tmp/pgid"; then pass "with its output reader gone, Ctrl-C still destroys the stand, and down runs in its own process group"; else fail "reader killed then INT ($sig): $(cat "$tmp/log") pgid=$(cat "$tmp/pgid")"; fi

mkdir -p "$tmp/outer/x/infra/bench/aws"
cp "$AWS_DIR/itest.sh" "$AWS_DIR/login_env.sh" "$tmp/outer/x/infra/bench/aws/"
( cd "$tmp/outer" && g init -q && echo '#!/bin/sh' > build.sh && g add -A && g commit -qm outer ) > /dev/null 2>&1
out=$(bash "$tmp/outer/x/infra/bench/aws/itest.sh" pack-plugin "$tmp/outer.tar.gz" 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && [ ! -f "$tmp/outer.tar.gz" ] && grep -q "not the top of a git checkout" <<< "$out"; then pass "pack-plugin refuses a copy that only sits inside another git checkout"; else fail "pack-plugin inside another repo (rc=$rc): $out"; fi

: > "$tmp/log"
out=$(bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$tmp/log" ] && grep -q "all needs --yes" <<< "$out"; then pass "all without --yes stops before any stand call"; else fail "all without --yes (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
out=$(FAKE_COUNT="instances=0 volumes=3" bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && ! grep -Eq "^(up|down)" "$tmp/log"; then pass "tagged volumes alone also count as an existing stand"; else fail "all with leftover volumes (rc=$rc): $out $(cat "$tmp/log")"; fi
: > "$tmp/log"
mkdir -p "$tmp/rostate/htap-cdcbuild/itest-all.log"
out=$(CDC_BENCH_STATE_ROOT=$tmp/rostate bash "$AWS_DIR/itest.sh" all --engine-tar "$tmp/engine.tar.gz" --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q "Bad file descriptor" <<< "$out" && ! grep -Eq "^(up|down)" "$tmp/log"; then pass "a log that cannot be created stops all before up without a bad descriptor message"; else fail "unwritable log (rc=$rc): $out $(cat "$tmp/log")"; fi
mkdir -p "$tmp/sum/a" "$tmp/sum/b"
printf '{"status": "pass", "checks": [1, 2], "apply_path": "defaults", "apply_switches": "1\\t1\\t1"}' > "$tmp/sum/a/x-summary.json"
out=$(bash "$AWS_DIR/itest_node.sh" _fn summarize "$tmp/sum/a" defaults=1,1,1)
if [ "$out" = "$(printf '2\t1\t')" ]; then pass "a product-defaults summary with the switches on passes"; else fail "summarize defaults: '$out'"; fi
out=$(bash "$AWS_DIR/itest_node.sh" _fn summarize "$tmp/sum/a" legacy=0,0,0)
if grep -q 'expected legacy' <<< "$out"; then pass "a summary whose target ran another apply path than its pair fails"; else fail "summarize mismatch: '$out'"; fi
printf '{"status": "pass", "checks": [1]}' > "$tmp/sum/b/y-summary.json"
out=$(bash "$AWS_DIR/itest_node.sh" _fn summarize "$tmp/sum/b" defaults=1,1,1)
if grep -q 'no summary records the apply switches' <<< "$out"; then pass "a product run whose summaries do not show the apply switches fails"; else fail "summarize without switches: '$out'"; fi

printf '[1, 2]' > "$tmp/sum/b/z-summary.json"
out=$(bash "$AWS_DIR/itest_node.sh" _fn summarize "$tmp/sum/b" defaults=1,1,1)
if grep -q 'not a JSON object' <<< "$out"; then pass "a summary that is not a JSON object fails the test instead of the run"; else fail "summarize non-object: '$out'"; fi

out=$(bash "$AWS_DIR/itest_node.sh" status 2>&1)
if grep -q 'not running' <<< "$out"; then pass "itest_node.sh status works without a run"; else fail "itest_node.sh status: $out"; fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: itest.sh checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
