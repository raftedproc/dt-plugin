#!/usr/bin/env bash
set -uo pipefail

AWS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ROOT=$(cd "$AWS_DIR/../.." && pwd)
STAND=${STAND_SCRIPT:-$AWS_DIR/stand.sh}
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

SHAPE=demo
WS=htap-demo
PLAN=$ROOT/terraform/envs/$SHAPE/$WS.tfplan
if [ -e "$PLAN" ]; then
  echo "FAIL  $PLAN exists: a real terraform plan of $WS is pending, the checks would overwrite it; apply or remove it first"
  exit 1
fi

tmp=$(mktemp -d)
ST=$tmp/state/$WS
SF=$ST/stand.env
LOG=$tmp/calls.log
started=()
cleanup() {
  local p
  p=$(cat "$ST/watchdog.pid" 2> /dev/null)
  case $p in
    '' | *[!0-9]*) ;;
    *) case $(ps -ww -o command= -p "$p" 2> /dev/null) in *" $SHAPE $WS watchdog"*) started+=("$p") ;; esac ;;
  esac
  for p in ${started[@]+"${started[@]}"}; do
    pkill -P "$p" 2> /dev/null
    kill "$p" 2> /dev/null
  done
  if [ -f "$PLAN" ] && [ "$(cat "$PLAN")" = "fake plan" ]; then rm -f "${PLAN:?}"; fi
  rm -rf "${tmp:?}"
}
trap cleanup EXIT

mkdir -p "$tmp/bin" "$tmp/inv" "$ST"

cat > "$tmp/bin/terraform" <<'X'
#!/usr/bin/env bash
sub=
for a in "$@"; do
  case $a in -chdir=*) ;; *) sub=$a; break ;; esac
done
case $sub in
  output)
    python3 -I -c 'import json, sys; print(json.dumps({"ansible_hosts_yml": {"value": open(sys.argv[1]).read()}}))' "$FAKE_INVENTORY"
    exit 0
    ;;
  init | workspace) exit 0 ;;
esac
printf 'terraform %s cidrs=%s profile=%s accounts=%s\n' "$sub" "${TF_VAR_grafana_cidrs:-}" "${TF_VAR_iam_instance_profile:-}" "${TF_VAR_allowed_account_ids:-}" >> "$FAKE_LOG"
case ",${FAKE_TF_FAIL:-}," in *",$sub,"*) echo "fake terraform: $sub fails on request" >&2; exit 1 ;; esac
if [ "$sub" = plan ]; then
  for a in "$@"; do case $a in -out=*) printf 'fake plan\n' > "${a#-out=}" ;; esac; done
fi
exit 0
X

cat > "$tmp/bin/aws" <<'X'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >> "$FAKE_LOG"
case " $* " in
  *" get-caller-identity "*) echo "${FAKE_ACCOUNT:-000000000000}" ;;
  *" get-service-quota "*) echo 1000.0 ;;
  *" get-metric-statistics "*) echo 8 ;;
  *"length("*) echo 3 ;;
esac
exit 0
X

cat > "$tmp/bin/ansible" <<'X'
#!/usr/bin/env bash
printf 'ansible %s\n' "$*" >> "$FAKE_LOG"
exit "${FAKE_ANSIBLE_RC:-0}"
X

cat > "$tmp/bin/ansible-playbook" <<'X'
#!/usr/bin/env bash
printf 'playbook %s\n' "$*" >> "$FAKE_LOG"
exit 0
X

cat > "$tmp/bin/ansible-inventory" <<'X'
#!/usr/bin/env bash
if [ -n "${FAKE_INVENTORY_JSON:-}" ]; then cat "$FAKE_INVENTORY_JSON"; exit 0; fi
cat <<'J'
{"_meta": {"hostvars": {
  "src": {"cluster": "htap-demo", "ansible_host": "198.51.100.11", "ansible_user": "ubuntu"},
  "rep": {"cluster": "htap-demo", "ansible_host": "198.51.100.12", "ansible_user": "ubuntu"},
  "cli": {"cluster": "htap-demo", "ansible_host": "198.51.100.13", "ansible_user": "ubuntu"}}},
 "source": {"hosts": ["src"]}, "replica": {"hosts": ["rep"]}, "client": {"hosts": ["cli"]}}
J
X

cat > "$tmp/bin/ssh" <<'X'
#!/usr/bin/env bash
printf 'ssh %s\n' "$*" >> "$FAKE_LOG"
exit "${FAKE_SSH_RC:-0}"
X

cat > "$tmp/bin/rsync" <<'X'
#!/usr/bin/env bash
printf 'rsync' >> "$FAKE_LOG"
printf ' [%s]' "$@" >> "$FAKE_LOG"
printf '\n' >> "$FAKE_LOG"
exit 0
X
chmod +x "$tmp/bin"/*

cat > "$tmp/hosts.yml" <<'X'
all:
  children:
    source:
      hosts:
        src:
          ansible_host: 198.51.100.11
          instance_id: i-fake0001
          cluster: htap-demo
    replica:
      hosts:
        rep:
          ansible_host: 198.51.100.12
          instance_id: i-fake0002
          cluster: htap-demo
    client:
      hosts:
        cli:
          ansible_host: 198.51.100.13
          instance_id: i-fake0003
          cluster: htap-demo
X
printf 'bench_password: "dummy-bench-password-123"\n' > "$tmp/secrets.yml"

export PATH="$tmp/bin:$PATH" FAKE_LOG=$LOG FAKE_INVENTORY=$tmp/hosts.yml
export CDC_BENCH_STATE_ROOT=$tmp/state CDC_BENCH_INVENTORY_DIR=$tmp/inv CDC_BENCH_SECRETS=$tmp/secrets.yml
export CDC_BENCH_LOGIN_SHELL=none CDC_BENCH_AWS_ACCOUNT=000000000000 TF_VAR_key_name=fake-key
export BENCH_SSH_CONNECT_TRIES=1 BENCH_SSH_CONNECT_DELAY=0
unset CDC_BENCH_LOGIN_DONE CDC_BENCH_MAX_HOURS CDC_BENCH_BACKSTOP_HOURS TF_VAR_grafana_cidrs TF_VAR_iam_instance_profile TF_VAR_enable_proxy
unset FAKE_TF_FAIL FAKE_ANSIBLE_RC FAKE_SSH_RC FAKE_ACCOUNT

stand() { "$STAND" "$SHAPE" "$WS" "$@"; }
sv() { sed -n "s/^$1=//p" "$SF" 2> /dev/null | head -1; }

NOW=$(date +%s)
WANT=$((NOW + 12 * 3600))
NODE_WANT=$((WANT + 7200))

bash -c "exec -a 'stand.sh $SHAPE $WS watchdog --until $WANT' sleep 900" &
WD=$!
started+=("$WD")
sleep 900 &
OTHER=$!
started+=("$OTHER")

seed() {
  : > "$LOG"
  rm -f "${ST:?}/unarmed-alarm" "${ST:?}/overrides.tfvars.json" "${ST:?}/known_hosts"
  printf 'SHAPE=%s\nWORKSPACE=%s\nCLUSTER=%s\nREGION=us-east-1\nUP_AT=%s\nPLACEMENT=client\nPLACEMENT_OK=1\nPROXY=false\nWATCHDOG_DEADLINE=%s\nARMED_UNTIL=%s\n' \
    "$SHAPE" "$WS" "$WS" "$NOW" "$WANT" "$NODE_WANT" > "$SF"
  cp "$tmp/hosts.yml" "$tmp/inv/$WS.yml"
  echo "$WD" > "$ST/watchdog.pid"
}
armed_now() {
  local a
  a=$(sv ARMED_UNTIL)
  [ -n "$a" ] && [ "$a" -ge $((NODE_WANT - 900)) ] && [ "$a" -le $((NODE_WANT + 900)) ]
}

seed
out=$(stand resize src=m7g.large 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && armed_now && [ "$(grep -c 'shutdown -P' "$LOG")" -eq 3 ] && grep -q '^playbook .*site.yml.*--tags mariadb,engine' "$LOG"; then
  pass "resize: after the apply every node gets its power-off timer again, then the engine is provisioned"
else
  fail "resize, plain run (rc=$rc): $out $(cat "$LOG")"
fi
if awk '/^terraform apply/ {applied = NR} /shutdown -P/ && !first {first = NR} END {exit !(applied && first > applied)}' "$LOG"; then pass "resize: the timers are armed after terraform has restarted the instances, not before"; else fail "resize order: $(cat "$LOG")"; fi

seed
out=$(FAKE_TF_FAIL=apply stand resize src=m7g.large 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && armed_now && [ "$(grep -c 'shutdown -P' "$LOG")" -eq 3 ] && grep -q 'in place again' <<< "$out" && [ ! -f "$ST/unarmed-alarm" ]; then
  pass "resize: a failed apply still ends with the power-off timer armed on every node, and says so"
else
  fail "resize with a failing apply (rc=$rc, ARMED_UNTIL=$(sv ARMED_UNTIL)): $out $(cat "$LOG")"
fi
if grep -q '^playbook' "$LOG"; then fail "resize went on to provision after a failed apply"; else pass "resize: nothing is provisioned after a failed apply"; fi

seed
out=$(FAKE_ANSIBLE_RC=4 stand resize src=m7g.large 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && armed_now && [ "$(grep -c 'shutdown -P' "$LOG")" -eq 3 ]; then
  pass "resize: nodes that did not finish booting in time are armed again as well"
else
  fail "resize with a failing wait (rc=$rc, ARMED_UNTIL=$(sv ARMED_UNTIL)): $out"
fi

seed
out=$(FAKE_TF_FAIL=apply FAKE_SSH_RC=255 stand resize src=m7g.large 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && [ -z "$(sv ARMED_UNTIL)" ] && grep -q 'MAY HAVE NO POWER-OFF TIMER' <<< "$out" && [ -s "$ST/unarmed-alarm" ]; then
  pass "resize: when the nodes cannot be armed again it says so loudly, leaves an alarm file and records them as not armed"
else
  fail "resize with unreachable nodes (rc=$rc, ARMED_UNTIL=$(sv ARMED_UNTIL)): $out"
fi
out=$(env -u CDC_BENCH_AWS_ACCOUNT "$STAND" "$SHAPE" "$WS" status 2>&1)
if grep -q '^WARNING: .*power-off timer' <<< "$out"; then pass "status shows the missing power-off timers until they are armed"; else fail "status after the failed re-arm: $out"; fi
: > "$LOG"
out=$(stand rearm 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && armed_now && [ ! -f "$ST/unarmed-alarm" ] && [ "$(grep -c 'shutdown -P' "$LOG")" -eq 3 ]; then
  pass "rearm arms the nodes that a failed resize left without a timer and clears the alarm"
else
  fail "rearm after the failed re-arm (rc=$rc): $out"
fi

seed
SHORT=$((NOW + 3600))
sed -i.bak "s/^WATCHDOG_DEADLINE=.*/WATCHDOG_DEADLINE=$SHORT/" "$SF"
out=$(stand resize src=m7g.large 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(sv WATCHDOG_DEADLINE)" = "$SHORT" ] && [ "$(cat "$ST/watchdog.pid")" = "$WD" ] && [ "$(sv ARMED_UNTIL)" = "$((SHORT + 7200))" ] && ! grep -q 'watchdog restarted' <<< "$out"; then
  pass "resize during a shortened lifetime (grace period, demo hours) keeps the watchdog deadline and arms the nodes for it"
else
  fail "resize with a short deadline (rc=$rc, deadline=$(sv WATCHDOG_DEADLINE), armed=$(sv ARMED_UNTIL)): $out"
fi

seed
echo "$OTHER" > "$ST/watchdog.pid"
out=$(stand resize src=m7g.large 2>&1)
rc=$?
fresh=
for _ in $(seq 1 100); do
  fresh=$(cat "$ST/watchdog.pid" 2> /dev/null)
  if [ -n "$fresh" ] && [ "$fresh" != "$OTHER" ]; then break; fi
  fresh=
  sleep 0.1
done
if [ -n "$fresh" ]; then started+=("$fresh"); fi
if [ "$rc" -eq 0 ] && [ -n "$fresh" ] && armed_now && grep -q 'watchdog restarted' <<< "$out"; then
  pass "resize on a stand whose watchdog is gone starts one for the full lifetime and arms the nodes"
else
  fail "resize without a watchdog (rc=$rc, pid='$fresh'): $out"
fi

seed
out=$(TF_VAR_grafana_cidrs='["203.0.113.7/32"]' TF_VAR_iam_instance_profile=htap-demo-data-node stand resize src=m7g.large 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c '^terraform \(plan\|apply\) cidrs=\["203.0.113.7/32"\] profile=htap-demo-data-node ' "$LOG")" -eq 2 ]; then
  pass "terraform gets the Grafana addresses and the node role given in the environment"
else
  fail "resize with the variables in the environment (rc=$rc): $out $(grep '^terraform' "$LOG")"
fi
: > "$LOG"
out=$(stand resize --reset 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c '^terraform \(plan\|apply\) cidrs=\["203.0.113.7/32"\] profile=htap-demo-data-node ' "$LOG")" -eq 2 ]; then
  pass "a later resize without them in the environment passes the same Grafana addresses and node role (kept with the stand)"
else
  fail "resize without the variables (rc=$rc): $out $(grep '^terraform' "$LOG")"
fi
: > "$LOG"
out=$(TF_VAR_grafana_cidrs='["198.51.100.99/32"]' stand resize --reset 2>&1)
if [ "$(grep -c '^terraform \(plan\|apply\) cidrs=\["198.51.100.99/32"\] profile=htap-demo-data-node ' "$LOG")" -eq 2 ] && [ "$(sv TF_VAR_grafana_cidrs)" = '["198.51.100.99/32"]' ]; then
  pass "a new value in the environment wins and replaces the kept one"
else
  fail "resize with a changed variable: $out $(grep '^terraform' "$LOG")"
fi

seed
echo "$OTHER" > "$ST/watchdog.pid"
out=$(stand ensure 12 2>&1)
rc=$?
new=
if [ "$rc" -eq 0 ] && grep -q 'watchdog restarted' <<< "$out"; then
  for _ in $(seq 1 100); do
    new=$(cat "$ST/watchdog.pid" 2> /dev/null)
    if [ -n "$new" ] && [ "$new" != "$OTHER" ]; then break; fi
    new=
    sleep 0.1
  done
fi
if [ -n "$new" ]; then started+=("$new"); fi
if [ -n "$new" ] && kill -0 "$OTHER" 2> /dev/null; then
  pass "a pid file that points at an unrelated live process does not count as a watchdog: a new one is started and the other process is left alone"
else
  fail "ensure with a foreign pid in watchdog.pid (rc=$rc, new='$new'): $out"
fi
if [ -n "$new" ]; then
  out=$(stand ensure 12 2>&1)
  if [ "$?" -eq 0 ] && ! grep -q 'watchdog restarted' <<< "$out" && [ "$(cat "$ST/watchdog.pid")" = "$new" ]; then pass "the watchdog that stand.sh started itself is recognised by its command line and kept"; else fail "ensure restarted its own watchdog: $out"; fi
  out=$(stand grace 60 2>&1)
  rc=$?
  for _ in $(seq 1 100); do
    newer=$(cat "$ST/watchdog.pid" 2> /dev/null)
    if [ -n "$newer" ] && [ "$newer" != "$new" ]; then break; fi
    newer=
    sleep 0.1
  done
  if [ -n "$newer" ]; then started+=("$newer"); fi
  if [ "$rc" -eq 0 ] && [ -n "$newer" ] && ! kill -0 "$new" 2> /dev/null && kill -0 "$OTHER" 2> /dev/null; then pass "grace replaces the real watchdog and stops only that process"; else fail "grace (rc=$rc, old=$new, new='$newer'): $out"; fi
  if [ -n "$newer" ]; then
    out=$(bash -c 'trap "" INT TERM PIPE HUP; exec "$@"' _ "$STAND" "$SHAPE" "$WS" grace 50 2>&1)
    rc=$?
    ign=
    for _ in $(seq 1 100); do
      ign=$(cat "$ST/watchdog.pid" 2> /dev/null)
      if [ -n "$ign" ] && [ "$ign" != "$newer" ]; then break; fi
      ign=
      sleep 0.1
    done
    if [ -n "$ign" ]; then started+=("$ign"); fi
    mask=$(awk '/^SigIgn:/ {print $2}' "/proc/$ign/status" 2> /dev/null)
    pgrp=$(awk '{print $5}' "/proc/$ign/stat" 2> /dev/null)
    if [ "$rc" -eq 0 ] && [ -n "$ign" ] && [ "$pgrp" = "$ign" ] && [ -n "$mask" ] && [ $(( 0x$mask & ((1 << 1) | (1 << 14)) )) -eq 0 ]; then
      out=$(stand grace 40 2>&1)
      for _ in $(seq 1 50); do kill -0 "$ign" 2> /dev/null || break; sleep 0.1; done
      if ! kill -0 "$ign" 2> /dev/null; then pass "a watchdog started from a shell that ignores INT and TERM runs in its own process group with default signals and is stopped by the next grace"; else fail "watchdog started under ignored signals survived grace: $out"; fi
    else
      fail "watchdog started under ignored signals (rc=$rc, pid='$ign', pgrp='$pgrp', SigIgn='$mask'): $out"
    fi
  fi
fi

seed
before=$(cat "$SF")
refused=0
for c in "up --yes" inventory "resize src=m7g.large" instances leftovers quota awscheck count "credcheck 30" "ensure 12" "grace 30" rearm "sweep --yes" "down --yes"; do
  # shellcheck disable=SC2086
  out=$(env -u CDC_BENCH_AWS_ACCOUNT "$STAND" "$SHAPE" "$WS" $c 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && grep -q 'CDC_BENCH_AWS_ACCOUNT' <<< "$out" && [ ! -s "$LOG" ] && [ "$(cat "$SF")" = "$before" ]; then refused=$((refused + 1)); else fail "'$c' without CDC_BENCH_AWS_ACCOUNT (rc=$rc): $out $(cat "$LOG")"; : > "$LOG"; fi
done
if [ "$refused" -eq 14 ]; then pass "without CDC_BENCH_AWS_ACCOUNT every command that reaches AWS refuses before calling aws, terraform or ssh"; fi
mv "$SF" "$SF.aside"
out=$(env -u CDC_BENCH_AWS_ACCOUNT "$STAND" "$SHAPE" "$WS" watchdog 12 2>&1)
rc=$?
mv "$SF.aside" "$SF"
if [ "$rc" -ne 0 ] && grep -q 'CDC_BENCH_AWS_ACCOUNT' <<< "$out"; then pass "the watchdog, which destroys by itself later, does not start without the account either"; else fail "watchdog without CDC_BENCH_AWS_ACCOUNT (rc=$rc): $out"; fi
out=$(CDC_BENCH_AWS_ACCOUNT=12345 "$STAND" "$SHAPE" "$WS" count 2>&1)
if [ "$?" -ne 0 ] && [ ! -s "$LOG" ]; then pass "an account id that is not 12 digits is refused"; else fail "malformed account id: $out"; fi
out=$(env -u CDC_BENCH_AWS_ACCOUNT "$STAND" "$SHAPE" "$WS" status 2>&1)
rc=$?
types=$(env -u CDC_BENCH_AWS_ACCOUNT "$STAND" "$SHAPE" "$WS" types 2>&1)
if [ "$rc" -eq 0 ] && grep -q '^AGE_HOURS=' <<< "$out" && grep -q '^src ' <<< "$types" && [ ! -s "$LOG" ]; then pass "status and the planned instance types still work from local files without the account"; else fail "local commands without the account (rc=$rc): $out / $types"; fi

: > "$LOG"
out=$(FAKE_ACCOUNT=999999999999 stand count 2>&1)
rc=$?
if [ "$rc" -eq 3 ] && grep -q '999999999999' <<< "$out" && ! grep -q 'describe' "$LOG"; then pass "count asks nothing when the credentials belong to another account"; else fail "count in a foreign account (rc=$rc): $out"; fi
out=$(FAKE_ACCOUNT=999999999999 stand leftovers 2>&1)
if [ "$?" -eq 3 ] && ! grep -q 'describe' "$LOG"; then pass "leftovers reports 'cannot verify' in a foreign account instead of 'nothing left'"; else fail "leftovers in a foreign account: $out"; fi
out=$(FAKE_ACCOUNT=999999999999 stand sweep --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -Eq 'describe|terminate|delete' "$LOG"; then pass "sweep terminates nothing in a foreign account"; else fail "sweep in a foreign account: $out $(cat "$LOG")"; fi
out=$(FAKE_ACCOUNT=999999999999 stand resize src=m7g.large 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^terraform' "$LOG" && armed_now; then pass "resize stops at the quota check in a foreign account, before terraform and with the timers untouched"; else fail "resize in a foreign account: $out $(cat "$LOG")"; fi

BST=$tmp/state/htap-cdcbuild
mkdir -p "$BST"
printf 'SHAPE=build\nWORKSPACE=htap-cdcbuild\nCLUSTER=htap-cdcbuild\nREGION=us-east-1\nUP_AT=%s\nPLACEMENT=client\nPLACEMENT_OK=0\nPROXY=false\n' "$NOW" > "$BST/stand.env"
: > "$tmp/inv/htap-cdcbuild.yml"
cat > "$tmp/build-inv.json" <<'J'
{"_meta": {"hostvars": {"build": {"cluster": "htap-cdcbuild", "ansible_host": "198.51.100.21", "ansible_user": "ubuntu"}}},
 "build": {"hosts": ["build"]}}
J
: > "$LOG"
out=$(FAKE_INVENTORY_JSON=$tmp/build-inv.json "$STAND" build htap-cdcbuild arm 3 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c 'shutdown -P' "$LOG")" -eq 1 ] && grep 'shutdown -P' "$LOG" | grep -q 'ubuntu@198.51.100.21'; then pass "the build shape arms the power-off timer on its build node"; else fail "build shape arm (rc=$rc): $out $(cat "$LOG")"; fi
: > "$LOG"
out=$(FAKE_INVENTORY_JSON=$tmp/build-inv.json "$STAND" build htap-cdcbuild rsync build -rt /local/dir/ :remote/dir/ 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -qF '[/local/dir/] [ubuntu@198.51.100.21:remote/dir/]' "$LOG" && grep '^rsync' "$LOG" | grep -qF "[-e] [ssh -F $BST/ssh_config]" && grep -qx "  UserKnownHostsFile $BST/known_hosts" "$BST/ssh_config" && grep -qx "  BatchMode yes" "$BST/ssh_config"; then pass "rsync puts the build host in front of ':' paths and reaches it through an ssh config with the stand's known_hosts"; else fail "build shape rsync (rc=$rc): $out $(cat "$LOG")"; fi
: > "$LOG"
out=$("$STAND" build htap-cdcbuild leftovers 2>&1)
if grep -q 'describe-instances' "$LOG" && ! grep -E 'describe-(instances|volumes|security-groups)' "$LOG" | grep -vq 'Name=tag:cluster,Values=htap-cdcbuild'; then pass "leftovers of the build shape query the cluster tag htap-cdcbuild only"; else fail "build shape leftovers: $out $(cat "$LOG")"; fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: stand.sh checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
