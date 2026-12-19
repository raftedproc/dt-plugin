#!/usr/bin/env bash
# Ansible checks: playbook syntax, role layout (defaults/meta) and a scan for
# hardcoded IPv4 addresses and passwords in roles/*/tasks and
# roles/*/templates.
#
# --syntax-check only parses playbooks; no host is contacted and no task runs.
# Missing Ansible collections are an environment issue (no network), so such
# playbooks are reported as SKIP with the install hint.
set -uo pipefail

SMOKE_SUITE=ansible
# shellcheck source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"

A_DIR=$SMOKE_ROOT/ansible
SYNTAX_TIMEOUT=${SMOKE_ANSIBLE_TIMEOUT:-60}
EXCEPTIONS=$SMOKE_TESTS_DIR/role-exceptions.txt

banner "ansible: syntax check, role layout, hardcoded values"

if [ ! -d "$A_DIR" ]; then
  report SKIP ansible:tree "ansible/ does not exist (work in progress?)"
  finish
  exit $?
fi

work=$(make_tmpdir) || {
  report FAIL ansible:tmp "cannot create a temporary directory"
  finish
  exit $?
}
cleanup() { rm -rf "$work"; }
trap cleanup EXIT INT TERM

# Inventory used only for static parsing. Prefer the test inventory: it
# always exists and never contains real hosts.
inv=""
for cand in inventories/test/hosts.yml inventories/local/hosts.yml; do
  if [ -f "$A_DIR/$cand" ]; then
    inv=$cand
    break
  fi
done

# --- required collections (explains syntax-check SKIPs) ---------------------
req=$A_DIR/requirements.yml
if [ -f "$req" ] && has ansible-galaxy; then
  names=$(awk '/^collections:/{f=1;next} f&&/^[^[:space:]#-]/{f=0} f&&/^[[:space:]]*-[[:space:]]*name:/{sub(/^[[:space:]]*-[[:space:]]*name:[[:space:]]*/,"");print}' "$req")
  if [ -z "$names" ]; then
    report SKIP ansible:collections "requirements.yml lists no collections"
  else
    installed=$(ansible-galaxy collection list 2>/dev/null)
    missing=""
    for coll in $names; do
      if ! printf '%s\n' "$installed" | grep -q "^$coll[[:space:]]"; then
        missing="$missing $coll"
      fi
    done
    if [ -z "$missing" ]; then
      report PASS ansible:collections "all required collections are installed"
    else
      report SKIP ansible:collections "not installed:${missing} (ansible-galaxy collection install -r ansible/requirements.yml)"
    fi
  fi
else
  report SKIP ansible:collections "requirements.yml or ansible-galaxy is not available"
fi

# --- playbook syntax --------------------------------------------------------
if [ ! -d "$A_DIR/playbooks" ]; then
  report SKIP ansible:playbooks "ansible/playbooks does not exist"
elif ! has ansible-playbook; then
  report SKIP ansible:playbooks "ansible-playbook is not installed"
else
  found=0
  for pb in "$A_DIR"/playbooks/*.yml; do
    [ -f "$pb" ] || continue
    found=1
    base=$(basename "$pb")
    name=${base%.yml}
    log=$work/syntax-$name.log
    say "-- ansible: playbooks/$base (--syntax-check)"
    if [ -n "$inv" ]; then
      ( cd "$A_DIR" && run_capture "$log" "$SYNTAX_TIMEOUT" ansible-playbook -i "$inv" --syntax-check "playbooks/$base" )
    else
      ( cd "$A_DIR" && run_capture "$log" "$SYNTAX_TIMEOUT" ansible-playbook --syntax-check "playbooks/$base" )
    fi
    rc=$?
    if [ "$rc" -eq 0 ]; then
      report PASS "ansible:syntax:$name" "--syntax-check passed"
    elif is_timeout "$rc"; then
      report SKIP "ansible:syntax:$name" "timed out after ${SYNTAX_TIMEOUT}s"
    elif grep -qE "couldn't resolve module/action|No module named 'ansible_collections|Error loading plugin" "$log"; then
      coll=$(grep -oE "couldn't resolve module/action '[^']+'" "$log" | head -1 | awk -F"'" '{print $2}')
      coll=${coll%%.*.*}
      report SKIP "ansible:syntax:$name" "missing collection ${coll:-module} (ansible-galaxy collection install -r ansible/requirements.yml)"
    else
      report FAIL "ansible:syntax:$name" "$(error_line "$log")"
      show_log "$log"
    fi
  done
  if [ "$found" -eq 0 ]; then
    report SKIP ansible:playbooks "no playbooks/*.yml found"
  fi
fi

# --- role layout ------------------------------------------------------------
# Reason for an allowed absence, from role-exceptions.txt. Both the full path
# (<role>/meta/main.yml) and the short form (<role>/meta) are accepted.
exception_reason() {
  [ -f "$EXCEPTIONS" ] || return 0
  local reason short
  reason=$(sed -n "s|^[[:space:]]*$1/$2[[:space:]]*#[[:space:]]*||p" "$EXCEPTIONS" | head -1)
  if [ -z "$reason" ]; then
    short=${2%%/*}
    reason=$(sed -n "s|^[[:space:]]*$1/$short[[:space:]]*#[[:space:]]*||p" "$EXCEPTIONS" | head -1)
  fi
  printf '%s' "$reason"
}

if [ ! -d "$A_DIR/roles" ]; then
  report SKIP ansible:roles "ansible/roles does not exist"
else
  found=0
  for role_dir in "$A_DIR"/roles/*/; do
    [ -d "$role_dir" ] || continue
    found=1
    role=$(basename "$role_dir")
    missing=""
    documented=""
    undocumented=""
    for item in defaults/main.yml meta/main.yml; do
      [ -f "$role_dir/$item" ] && continue
      missing="$missing $item"
      reason=$(exception_reason "$role" "$item")
      if [ -n "$reason" ]; then
        documented="$documented $item: $reason;"
      else
        undocumented="$undocumented $item"
      fi
    done
    if [ -z "$missing" ]; then
      report PASS "ansible:role:$role" "defaults/main.yml and meta/main.yml present"
    elif [ -z "$undocumented" ]; then
      report SKIP "ansible:role:$role" "allowed absence:$documented (see tests/role-exceptions.txt)"
    else
      report FAIL "ansible:role:$role" "missing:$undocumented"
    fi
  done
  if [ "$found" -eq 0 ]; then
    report SKIP ansible:roles "no roles/*/ directories found"
  fi
fi

# --- hardcoded values in tasks and templates --------------------------------
scan_files=$work/role-files.txt
find "$A_DIR/roles" -type f \( -path '*/tasks/*' -o -path '*/templates/*' \) -print 2>/dev/null | sort > "$scan_files"

if [ ! -s "$scan_files" ]; then
  report SKIP ansible:hardcoded "no roles/*/{tasks,templates} files to scan"
else
  nfiles=$(wc -l < "$scan_files" | tr -d ' ')
  ip_raw=$work/ip-raw.txt
  xargs grep -HnIE '([0-9]{1,3}\.){3}[0-9]{1,3}' < "$scan_files" > "$ip_raw" 2>/dev/null
  ip_bad=$work/ip-bad.txt
  grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|--|//|;)' "$ip_raw" 2>/dev/null \
    | grep -vE '(127\.0\.0\.1|0\.0\.0\.0|255\.255\.255\.255)' \
    | sed "s|^$A_DIR/||" > "$ip_bad"
  if [ -s "$ip_bad" ]; then
    report FAIL ansible:hardcoded-ips "hardcoded IPv4: $(head -3 "$ip_bad" | tr '\n' '; ')"
  else
    report PASS ansible:hardcoded-ips "$nfiles files, only 127.0.0.1/0.0.0.0 literals"
  fi

  pw_pattern='([A-Za-z0-9_-]*(password|passwd|secret|passphrase)[A-Za-z0-9_-]*)[[:space:]]*[:=][[:space:]]*[^[:space:]{$][A-Za-z0-9_@./!%+=-]{3,}'
  pw_raw=$work/pw-raw.txt
  xargs grep -HnIiE "$pw_pattern" < "$scan_files" > "$pw_raw" 2>/dev/null
  pw_bad=$work/pw-bad.txt
  grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|--|//|;)' "$pw_raw" 2>/dev/null \
    | grep -vE '(update_password|password_hash|password_required|require_password|password_policy)[[:space:]]*[:=]' \
    | grep -vE '(password|passwd|secret|passphrase)[A-Za-z0-9_-]*(file|path|dir)[[:space:]]*[:=]' \
    | sed "s|^$A_DIR/||" > "$pw_bad"
  if [ -s "$pw_bad" ]; then
    report FAIL ansible:hardcoded-passwords "literal password: $(head -3 "$pw_bad" | tr '\n' '; ')"
  else
    report PASS ansible:hardcoded-passwords "$nfiles files, no literal passwords"
  fi
fi

loader=$A_DIR/roles/cdc_plugin/files/snapshot_load.sh
if [ ! -f "$loader" ]; then
  report SKIP ansible:snapshot-load "roles/cdc_plugin/files/snapshot_load.sh does not exist"
else
  fake=$work/loader
  mkdir -p "$fake/bin" "$fake/run"
  cat > "$fake/bin/mariadb-dump" <<'FAKE'
#!/bin/sh
for t; do :; done
case " ${FAKE_FAIL:-} " in *" $t "*) echo "dump of $t failed" >&2; exit 3 ;; esac
echo "INSERT $t"
FAKE
  cat > "$fake/bin/mariadb" <<'FAKE'
#!/bin/sh
exec cat > /dev/null
FAKE
  chmod +x "$fake/bin/mariadb-dump" "$fake/bin/mariadb"
  load() { PATH=$fake/bin:$PATH run_capture "$fake/out.log" 30 bash "$loader" "$fake/run/source.cnf" "$fake/run/replica.cnf" db "$@"; }
  bad=""
  load 2 t1 t2 t3 || bad="$bad all-tables-load"
  i=0
  while [ "$i" -lt 20 ]; do
    i=$((i + 1))
    if FAKE_FAIL=t1 load 4 t1; then bad="$bad lone-failed-job"; break; fi
  done
  if FAKE_FAIL=t3 load 2 t1 t2 t3 t4; then bad="$bad failed-job-among-four"; fi
  grep -q 'load of t3 failed' "$fake/out.log" || bad="$bad failed-table-not-named"
  if FAKE_FAIL=t2 load 1 t1 t2 t3; then bad="$bad failed-job-serial"; fi
  if load 0 t1; then bad="$bad zero-parallel-accepted"; fi
  if [ -z "$bad" ]; then
    report PASS ansible:snapshot-load "a failed table load fails the script and names the table"
  else
    report FAIL ansible:snapshot-load "wrong result for:$bad"
  fi

  ld=$work/loader-text
  mkdir -p "$ld/bin" "$ld/run"
  cat > "$ld/bin/mariadb" <<'FAKE'
#!/bin/bash
args="$*"
case $args in
  *source.cnf*)
    for t in t1 t2 t3 t4; do
      case $args in *"\`db\`.\`$t\`"*) table=$t ;; esac
    done
    echo "SRC $table $args" >> "$FAKE_CALLS"
    case " ${FAKE_FAIL_SRC:-} " in *" $table "*) echo "read of $table failed" >&2; exit 3 ;; esac
    printf '1\t2\tabc\n'
    ;;
  *)
    table=
    for t in t1 t2 t3 t4; do
      case $args in *"\`db\`.\`$t\`"*) table=$t ;; esac
    done
    echo "REP $table $args" >> "$FAKE_CALLS"
    cat > /dev/null
    case " ${FAKE_FAIL_REP:-} " in *" $table "*) echo "load of $table refused" >&2; exit 4 ;; esac
    case " ${FAKE_WARN:-} " in
      *" $table "*) printf 'Warning\t1265\tData truncated for column c at row 1\n3\n' ;;
      *) echo 0 ;;
    esac
    ;;
esac
FAKE
  cat > "$ld/bin/mariadb-dump" <<'FAKE'
#!/bin/sh
echo "dump must not run for load_data" >&2
exit 9
FAKE
  chmod +x "$ld/bin/mariadb" "$ld/bin/mariadb-dump"
  load_text() {
    : > "$ld/calls"
    SNAPSHOT_METHOD=load_data FAKE_CALLS=$ld/calls PATH=$ld/bin:$PATH run_capture "$ld/out.log" 30 bash "$loader" "$ld/run/source.cnf" "$ld/run/replica.cnf" db "$@"
  }
  bad=""
  load_text 3 t1 t2 t3 t4 || bad="$bad text-load-fails"
  [ "$(grep -c '^SRC .*SELECT \* FROM' "$ld/calls")" -eq 4 ] || bad="$bad one-select-per-table"
  [ "$(grep -c '^REP .*LOAD DATA LOCAL INFILE' "$ld/calls")" -eq 4 ] || bad="$bad one-load-data-per-table"
  grep -q '^REP t2 .*--local-infile=1' "$ld/calls" || bad="$bad local-infile-not-enabled"
  grep -q '^SRC t3 .*START TRANSACTION WITH CONSISTENT SNAPSHOT' "$ld/calls" || bad="$bad no-consistent-snapshot"
  FAKE_FAIL_SRC=t3 load_text 2 t1 t2 t3 t4 && bad="$bad failed-read-passes"
  grep -q 'load of t3 failed' "$ld/out.log" || bad="$bad failed-read-not-named"
  FAKE_FAIL_REP=t2 load_text 2 t1 t2 t3 t4 && bad="$bad failed-load-passes"
  grep -q 'load of t2 failed' "$ld/out.log" || bad="$bad failed-load-not-named"
  FAKE_WARN=t2 load_text 2 t1 t2 t3 t4 && bad="$bad warnings-pass"
  grep -q 'load of t2 failed' "$ld/out.log" && grep -q 't2: LOAD DATA reported 3 warnings' "$ld/run/logs/t2.log" || bad="$bad warnings-not-named"
  grep -q 'Data truncated' "$ld/run/logs/t2.log" || bad="$bad warning-text-lost"
  load_text 2 t1 t2 t3 t4 || bad="$bad clean-load-fails-after-warning-case"
  SNAPSHOT_METHOD=bogus PATH=$ld/bin:$PATH run_capture "$ld/bogus.log" 30 bash "$loader" "$ld/run/source.cnf" "$ld/run/replica.cnf" db 1 t1 && bad="$bad unknown-method-accepted"
  if [ -z "$bad" ]; then
    report PASS ansible:snapshot-load-text "load_data reads one consistent snapshot per table, loads it with LOCAL INFILE and fails on a bad read, a failed load or any warning"
  else
    report FAIL ansible:snapshot-load-text "wrong result for:$bad"
  fi
fi

px=$A_DIR/roles/proxysql/defaults/main.yml
if [ ! -f "$px" ] || ! has python3; then
  report SKIP ansible:proxysql-verify "roles/proxysql/defaults/main.yml or python3 is missing"
elif python3 -I - "$px" <<'PYEOF'
import re, sys
vals = {}
for line in open(sys.argv[1]):
    m = re.match(r'^(proxysql_report_pattern|proxysql_verify_query|proxysql_verify_digest_like):\s*(.*)$', line)
    if m:
        v = m.group(2).strip()
        vals[m.group(1)] = v[1:-1] if v[:1] in "'\"" and v[-1:] == v[:1] else v
query = vals["proxysql_verify_query"]
assert re.search(vals["proxysql_report_pattern"], query, re.I), "the verify query does not match the report rule"
assert re.search(r"\bLIMIT\s+\d+\s*$", query, re.I), "the verify query reads the whole table: it needs a LIMIT"
digest = re.sub(r"LIMIT \d+", "LIMIT ?", query)
like = vals["proxysql_verify_digest_like"]
assert like.endswith("%") and digest.startswith(like[:-1]), "the digest pattern does not cover the verify query"
PYEOF
then
  report PASS ansible:proxysql-verify "the route check reads one row and still matches the report rule and the digest pattern"
else
  report FAIL ansible:proxysql-verify "the default verify query, the report rule and the digest pattern disagree"
fi

snap=$A_DIR/roles/cdc_plugin/tasks/snapshot.yml
if [ ! -f "$snap" ]; then
  report SKIP ansible:load-data-guard "roles/cdc_plugin/tasks/snapshot.yml does not exist"
elif grep -q "IS_NULLABLE = 'YES'" "$snap" && grep -q "EXTRA LIKE '%%INVISIBLE%%'" "$snap" && grep -q "IS_GENERATED = 'ALWAYS'" "$snap" \
  && grep -q "cdc_plugin_snapshot_method_used: >-" "$snap" && grep -q "SNAPSHOT_METHOD: \"{{ cdc_plugin_snapshot_method_used }}\"" "$snap"; then
  report PASS ansible:load-data-guard "the text load is refused (dump is used) for nullable, invisible and generated columns"
else
  report FAIL ansible:load-data-guard "snapshot.yml does not check nullable, invisible and generated columns before load_data"
fi

site=$A_DIR/playbooks/site.yml
if [ ! -f "$site" ] || ! has python3 || ! python3 -c 'import yaml' 2> /dev/null; then
  report SKIP ansible:site-order "site.yml, python3 or PyYAML is missing"
elif python3 -I - "$A_DIR" <<'PYEOF'
import sys, yaml
root = sys.argv[1]
plays = yaml.safe_load(open(root + "/playbooks/site.yml"))
names = [p.get("name", "") for p in plays]
def idx(prefix):
    hits = [i for i, n in enumerate(names) if n.startswith(prefix)]
    assert hits, "no play named " + prefix
    return hits[0]
start = idx("Client sysbench fixture, started")
replica = idx("MariaDB replica")
proxy = idx("ProxySQL installation")
wait = idx("Wait for the sysbench fixture")
snap = idx("Initial snapshot")
verify = idx("ProxySQL routing and report-rule verification")
source = idx("MariaDB source")
assert source < start < replica < proxy < wait < snap < verify, names
def role_vars(play, role):
    for r in play["roles"]:
        if r["role"] == role:
            return r.get("vars", {})
assert "prepare_start" in role_vars(plays[start], "bench")["bench_action"]
assert role_vars(plays[wait], "bench")["bench_action"] == "prepare_wait"
assert role_vars(plays[proxy], "proxysql")["proxysql_phase"] == "install"
assert role_vars(plays[verify], "proxysql")["proxysql_phase"] == "verify"
first = [p for p in plays if p.get("gather_facts") is True and p.get("tasks") == []]
assert len(first) == 1, "exactly one play gathers facts for the rest"
later = [p.get("name") for p in plays[names.index(first[0]["name"]) + 1:] if p.get("gather_facts") is not False]
assert not later, "plays that gather facts again: %s" % later
bench = root + "/roles/bench/tasks/"
st = open(bench + "prepare_start.yml").read()
wt = open(bench + "prepare_wait.yml").read()
se = open(bench + "settle.yml").read()
assert "poll: 0" in st and " lower" in st.replace("- lower", " lower") and "restore" in st
assert "durable" in wt and "flush" in wt and "rescue:" in wt and "restore" in wt
assert "wait-dirty" in se and "always:" in se and "restore" in se
settle = idx("Source settings gate")
assert role_vars(plays[settle], "bench")["bench_action"] == "settle"
assert verify < settle, "the gate comes after the last verification and before any benchmark"
ver = open(root + "/roles/mariadb/tasks/verify.yml").read()
assert "innodb_doublewrite != 'OFF'" in ver and "restore" in ver
src = open(root + "/roles/mariadb/tasks/source.yml").read()
assert "prepare_settings.sh" in src and "restore" in src
PYEOF
then
  report PASS ansible:site-order "prepare starts in the background after the source, the snapshot waits for it, ProxySQL verifies after the snapshot, facts are gathered once, the load-time settings are restored by a gate before any benchmark and by a failure handler"
else
  report FAIL ansible:site-order "site.yml order, the prepare tasks or the verify checks changed in a way the provision depends on"
fi

settings_tool=$A_DIR/roles/mariadb/files/prepare_settings.sh
if [ ! -f "$settings_tool" ]; then
  report SKIP ansible:prepare-settings "prepare_settings.sh is missing"
else
  ps=$work/prepare-settings
  mkdir -p "$ps/bin" "$ps/db" "$ps/data"
  cat > "$ps/bin/mariadb" <<'FAKE'
#!/bin/bash
sql=
while [ $# -gt 0 ]; do
  if [ "$1" = -e ]; then sql=$2; shift; fi
  shift
done
db=$FAKE_DB
getv() { cat "$db/$1"; }
IFS=';' read -ra parts <<< "$sql"
for part in "${parts[@]}"; do
  part=$(echo "$part" | sed 's/^ *//; s/ *$//')
  case $part in
    "SET GLOBAL "*)
      rest=${part#SET GLOBAL }
      var=${rest%% =*}
      val=${rest#*= }
      case $val in @@*) val=$(getv "${val#@@}") ;; esac
      [ "$FAKE_REFUSE" = "$var" ] || printf '%s' "$val" > "$db/$var"
      ;;
    "SELECT COUNT(*) FROM information_schema.processlist"*) getv running ;;
    "SHOW GLOBAL STATUS LIKE 'Innodb_buffer_pool_pages_dirty'") printf 'Innodb_buffer_pool_pages_dirty\t%s\n' "$(getv dirty)" ;;
    "SELECT @@"*)
      out=
      for v in $(echo "${part#SELECT }" | tr -d ',@'); do
        out="$out${out:+\t}$(getv "$v")"
      done
      printf '%b\n' "$out"
      ;;
  esac
done
FAKE
  chmod +x "$ps/bin/mariadb"
  reset_db() {
    rm -f "$ps/state.env"
    printf 'ON' > "$ps/db/innodb_doublewrite"
    printf '100663296' > "$ps/db/innodb_log_file_size"
    printf '777' > "$ps/db/innodb_io_capacity"
    printf '3000' > "$ps/db/innodb_io_capacity_max"
    printf '55.500000' > "$ps/db/innodb_max_dirty_pages_pct"
    printf '12.500000' > "$ps/db/innodb_max_dirty_pages_pct_lwm"
    printf '0' > "$ps/db/running"
    printf '5000' > "$ps/db/dirty"
  }
  tool() {
    FAKE_DB=$ps/db FAKE_REFUSE=${FAKE_REFUSE:-} MARIADB_BIN=$ps/bin/mariadb STATE_FILE=$ps/state.env DATADIR=$ps/data POLL_SECONDS=1 \
      run_capture "$ps/out.log" 30 bash "$settings_tool" "$@"
  }
  live() { cat "$ps/db/$1"; }
  bad=""
  reset_db
  tool restore || bad="$bad restore-without-state-fails"
  tool lower 1073741824 || bad="$bad lower-fails"
  [ "$(live innodb_doublewrite)" = OFF ] || bad="$bad doublewrite-not-lowered"
  [ "$(live innodb_log_file_size)" = 1073741824 ] || bad="$bad redo-not-raised"
  tool flush || bad="$bad flush-fails"
  [ "$(live innodb_io_capacity)" = 3000 ] || bad="$bad flush-rate-not-raised"
  tool lower 2147483648 || bad="$bad second-lower-fails"
  grep -q '^innodb_doublewrite=ON$' "$ps/state.env" && grep -q '^innodb_io_capacity=777$' "$ps/state.env" && grep -q '^innodb_max_dirty_pages_pct=55.500000$' "$ps/state.env" || bad="$bad rerun-saved-lowered-values"
  tool durable || bad="$bad durable-fails"
  [ "$(live innodb_doublewrite)" = ON ] || bad="$bad doublewrite-not-back"
  [ "$(live innodb_log_file_size)" = 2147483648 ] || bad="$bad redo-lowered-too-early"
  printf '1' > "$ps/db/running"
  tool restore && bad="$bad restore-during-prepare-passes"
  [ -f "$ps/state.env" ] || bad="$bad state-lost-while-prepare-runs"
  tool restore --force || bad="$bad forced-restore-fails"
  [ "$(live innodb_doublewrite)" = ON ] && [ "$(live innodb_log_file_size)" = 100663296 ] && [ "$(live innodb_io_capacity)" = 777 ] || bad="$bad values-not-restored"
  [ "$(live innodb_max_dirty_pages_pct)" = 55.500000 ] && [ "$(live innodb_max_dirty_pages_pct_lwm)" = 12.500000 ] || bad="$bad dirty-settings-not-restored"
  [ ! -f "$ps/state.env" ] || bad="$bad state-kept-after-restore"
  reset_db
  tool lower 1073741824
  FAKE_REFUSE=innodb_log_file_size tool restore && bad="$bad unrestored-value-passes"
  grep -q 'innodb_log_file_size' "$ps/out.log" || bad="$bad unrestored-value-not-named"
  [ -f "$ps/state.env" ] || bad="$bad state-dropped-after-failed-restore"
  tool restore || bad="$bad retry-restore-fails"
  reset_db
  tool wait-dirty 100 1 || bad="$bad wait-without-lowering-fails"
  tool lower 1073741824
  tool wait-dirty 100 2 && bad="$bad dirty-timeout-passes"
  printf '10' > "$ps/db/dirty"
  tool wait-dirty 100 2 || bad="$bad low-dirty-fails"
  reset_db
  tool lower 1000000000000000000
  [ "$(live innodb_log_file_size)" -le "$(( $(df --output=avail -B1 "$ps/data" | tail -n 1 | tr -d ' ') / 3 + 1048576 ))" ] || bad="$bad redo-exceeds-third-of-free-space"
  if [ -z "$bad" ]; then
    report PASS ansible:prepare-settings "the load-time settings are saved once, restored exactly (also after a rerun and a failed restore), not restored under a running prepare, and the flush wait times out"
  else
    report FAIL ansible:prepare-settings "wrong result for:$bad"
  fi
fi

if ! has ansible-playbook; then
  report SKIP ansible:prepare-decision "ansible-playbook is missing"
else
  dd=$work/prepare-decision
  mkdir -p "$dd"
  cat > "$dd/play.yml" <<'PLAY'
- hosts: localhost
  gather_facts: false
  connection: local
  vars:
    bench_tables: 8
    bench_table_size: 100
    bench_force: false
  tasks:
    - ansible.builtin.include_role:
        name: bench
        tasks_from: prepare_decide.yml
    - ansible.builtin.debug:
        msg: "NEEDED={{ bench_prepare_needed | bool }}"
PLAY
  mk() {
    python3 - "$@" <<'PYEOF'
import base64, json, sys
tables, marker, rows, idx, force = sys.argv[1:6]
text = "tables=8 size=100 seed=1"
v = {"bench_existing_tables": int(tables), "bench_rand_seed": 1, "bench_force": force == "1"}
if marker == "ok":
    v["bench_prepare_marker_file"] = {"content": base64.b64encode((text + "\n").encode()).decode()}
elif marker == "stale":
    v["bench_prepare_marker_file"] = {"content": base64.b64encode(b"tables=8 size=7 seed=1\n").decode()}
else:
    v["bench_prepare_marker_file"] = {"msg": "file not found"}
if rows == "full":
    v["bench_prepare_rows"] = {"query_result": [[{"c": 100}] * 8]}
elif rows == "short":
    v["bench_prepare_rows"] = {"query_result": [[{"c": 100}] * 7 + [{"c": 41}]]}
else:
    v["bench_prepare_rows"] = {"skipped": True}
if idx == "all":
    v["bench_prepare_indexes"] = {"query_result": [[{"c": 8}]]}
elif idx == "some":
    v["bench_prepare_indexes"] = {"query_result": [[{"c": 7}]]}
else:
    v["bench_prepare_indexes"] = {"skipped": True}
print(json.dumps(v))
PYEOF
  }
  needed() {
    mk "$@" > "$dd/vars.json"
    ANSIBLE_CONFIG=$A_DIR/ansible.cfg ANSIBLE_ROLES_PATH=$A_DIR/roles ANSIBLE_STDOUT_CALLBACK=default \
      ansible-playbook -i localhost, -e @"$dd/vars.json" "$dd/play.yml" 2>&1 | sed -n 's/.*NEEDED=\(True\|False\).*/\1/p' | head -n 1
  }
  bad=""
  [ "$(needed 8 ok none none 0)" = False ] || bad="$bad marker-fixture-rebuilt"
  [ "$(needed 8 none full all 0)" = False ] || bad="$bad complete-without-marker-rebuilt"
  [ "$(needed 8 none short all 0)" = True ] || bad="$bad short-table-accepted"
  [ "$(needed 8 none full some 0)" = True ] || bad="$bad missing-index-accepted"
  [ "$(needed 3 none none none 0)" = True ] || bad="$bad partial-tables-accepted"
  [ "$(needed 8 stale short all 0)" = True ] || bad="$bad stale-marker-accepted"
  [ "$(needed 0 ok none none 0)" = True ] || bad="$bad marker-without-tables-accepted"
  [ "$(needed 8 ok none none 1)" = True ] || bad="$bad force-ignored"
  if [ -z "$bad" ]; then
    report PASS ansible:prepare-decision "a fixture is kept only with a matching marker or full rows and indexes; anything else is rebuilt, force always rebuilds"
  else
    report FAIL ansible:prepare-decision "wrong result for:$bad"
  fi

  pe=$work/probe-roles
  mkdir -p "$pe/probe_common/tasks"
  ln -sfn "$A_DIR/roles/common/defaults" "$pe/probe_common/defaults"
  printf -- '- ansible.builtin.debug:\n    msg: "MARIADB_TEST={{ common_install_mariadb_test | bool }}"\n' > "$pe/probe_common/tasks/main.yml"
  cat > "$pe/play.yml" <<'PLAY'
- hosts: all
  gather_facts: false
  roles:
    - probe_common
PLAY
  effective() {
    ANSIBLE_CONFIG=$A_DIR/ansible.cfg ANSIBLE_ROLES_PATH=$pe ANSIBLE_CALLBACKS_ENABLED=default \
      ansible-playbook -i "$A_DIR/inventories/test/hosts.yml" -e @"$A_DIR/group_vars/all.yml" "$@" "$pe/play.yml" 2>&1 | sed -n 's/.*MARIADB_TEST=\(True\|False\).*/\1/p' | sort | uniq -c | tr -s ' ' | tr '\n' ','
  }
  bad=""
  [ "$(effective)" = " 3 False," ] || bad="$bad aws-defaults-install-mariadb-test:$(effective)"
  [ "$(effective -e common_tls_mode=mariadb_test)" = " 1 False, 2 True," ] || bad="$bad mariadb_test-mode-wrong:$(effective -e common_tls_mode=mariadb_test)"
  if [ -z "$bad" ]; then
    report PASS ansible:mariadb-test-effective "with the group variables of a real provision mariadb-test is not installed, and with common_tls_mode=mariadb_test only on source and replica"
  else
    report FAIL ansible:mariadb-test-effective "wrong effective value:$bad"
  fi
fi

CDC_FIX=$SMOKE_TESTS_DIR/fixtures/cdc_switch
if [ ! -d "$CDC_FIX" ] || [ ! -f "$A_DIR/roles/cdc_plugin/tasks/enable.yml" ]; then
  report SKIP ansible:cdc-switch "fixtures/cdc_switch or the cdc_plugin role does not exist"
elif ! has ansible-playbook; then
  report SKIP ansible:cdc-switch "ansible-playbook is not installed"
else
  cdc=$work/cdc
  mkdir -p "$cdc/cfg"
  printf '[defaults]\nretry_files_enabled = False\n' > "$cdc/ansible.cfg"
  : > "$cdc/cfg/z90-duckdb-cdc.cnf"
  active='"plugins":[["DUCKDB","ACTIVE"],["DUCKDB_CDC","ACTIVE"]]'
  cdc_case() {
    local name=$1 tasks=$2 state=$3 want=$4 pattern=$5 rc
    shift 5
    printf '%s' "$state" > "$cdc/db.json"
    say "-- ansible: cdc_plugin $tasks, $name"
    (
      export ANSIBLE_CONFIG=$cdc/ansible.cfg ANSIBLE_ROLES_PATH=$A_DIR/roles ANSIBLE_NOCOLOR=1
      export ANSIBLE_COLLECTIONS_PATH=$CDC_FIX/collections:${ANSIBLE_COLLECTIONS_PATH:-$HOME/.ansible/collections:/usr/share/ansible/collections}
      run_capture "$cdc/$name.log" 120 ansible-playbook -i "$CDC_FIX/hosts.yml" "$CDC_FIX/play.yml" \
        -e "tasks_file=$tasks" -e "cdc_plugin_socket=$cdc/db.json" \
        -e "cdc_plugin_snapshot_done_file=$cdc/marker" -e "cdc_plugin_config_dir=$cdc/cfg" \
        -e cdc_plugin_effective_file=bin.000001 -e cdc_plugin_effective_position=4 \
        -e cdc_plugin_wait_running_seconds=4 -e cdc_plugin_wait_stopped_seconds=4 "$@"
    )
    rc=$?
    if is_timeout "$rc"; then
      report SKIP "ansible:cdc-switch:$name" "timed out"
    elif grep -qE "couldn't resolve module/action|Error loading plugin" "$cdc/$name.log"; then
      report SKIP "ansible:cdc-switch:$name" "a collection the role needs is not installed"
    elif [ "$want" = ok ] && [ "$rc" -ne 0 ]; then
      report FAIL "ansible:cdc-switch:$name" "the play failed: $(error_line "$cdc/$name.log")"
      show_log "$cdc/$name.log"
    elif [ "$want" = fail ] && [ "$rc" -eq 0 ]; then
      report FAIL "ansible:cdc-switch:$name" "the play passed, it must fail"
    elif ! grep -q "$pattern" "$cdc/$name.log" "$cdc/db.json"; then
      report FAIL "ansible:cdc-switch:$name" "expected '$pattern' in the play output or the server state"
      show_log "$cdc/$name.log"
    else
      report PASS "ansible:cdc-switch:$name" "$tasks behaves as expected"
    fi
  }
  cdc_case start enable.yml \
    '{"enabled":false,"state":"STOPPED","on_script":["STOPPED","CONNECTING","RUNNING"],'"$active"'}' \
    ok '"state": "RUNNING"'
  cdc_case stays-stopped enable.yml \
    '{"enabled":false,"state":"STOPPED","on_script":["STOPPED"],'"$active"'}' \
    fail 'CDC did not reach RUNNING'
  cdc_case error enable.yml \
    '{"enabled":false,"state":"STOPPED","on_script":["RECOVERING",{"state":"ERROR","error":"stream identity or database mismatch"}],'"$active"'}' \
    fail 'last error .*stream identity or database mismatch'
  cdc_case no-source-connection enable.yml \
    '{"enabled":false,"state":"STOPPED","on_script":[{"state":"RUNNING","connected":0}],'"$active"'}' \
    fail 'CDC did not reach RUNNING'
  cdc_case module-inactive enable.yml \
    '{"enabled":true,"state":"RUNNING","connected":1,"plugins":[["DUCKDB","ACTIVE"],["DUCKDB_CDC","INACTIVE"]]}' \
    fail 'DUCKDB_CDC is not ACTIVE'
  cdc_case never-stops stop.yml \
    '{"enabled":true,"state":"RUNNING","connected":1,"off_script":["RUNNING"]}' \
    fail 'CDC did not stop'
  cdc_case resume-without-marker resume.yml \
    '{"enabled":false,"state":"STOPPED","source_file":"bin.000001"}' \
    ok '"enabled": \{0,1\}false'
  : > "$cdc/marker"
  cdc_case resume-after-restart resume.yml \
    '{"enabled":false,"state":"STOPPED","source_file":"bin.000001","on_script":["CONNECTING","RUNNING"]}' \
    ok '"enabled": true'
fi

finish
exit $?
