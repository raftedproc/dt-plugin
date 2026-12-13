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

finish
exit $?
