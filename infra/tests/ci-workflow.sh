#!/usr/bin/env bash
# Structural checks for the repository's .github/workflows/infra.yml.
#
# The workflow is YAML (tests/yaml.sh and scripts/check-repo.sh parse it); this
# suite covers what a parse cannot see:
#   * the top-level keys and triggers GitHub needs;
#   * every local script a run: step calls exists, and is executable when it is
#     executed directly;
#   * the gate really runs the checks it claims to run: the secret scan, the
#     repository checks, the repo smoke suite, the bench harness smoke, the
#     bench statistics unit tests, the strict terraform suite and shellcheck
#     over scripts/, local/ and bench/;
#   * terraform is pinned to a version the repository accepts and every action
#     is pinned by commit SHA;
#   * every job pins runs-on and timeout-minutes.
#
# No network, no docker: it only reads the workflow file and the work tree.
set -uo pipefail

SMOKE_SUITE=ci-workflow
# shellcheck source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"

WORKFLOW=$(cd "$SMOKE_ROOT/.." && pwd)/.github/workflows/infra.yml
REL=.github/workflows/infra.yml
PATHS_RE='(\./)?(\.github|scripts|tests|bench|local|ansible)/[A-Za-z0-9_./-]+\.(sh|py)'
EXEC_RE='\./(\.github|scripts|tests|bench|local|ansible)/[A-Za-z0-9_./-]+\.(sh|py)'

banner "ci-workflow: .github/workflows/infra.yml"

if [ ! -f "$WORKFLOW" ]; then
  report FAIL ci-workflow:file "$REL is missing"
  finish
  exit $?
fi
lines=$(wc -l < "$WORKFLOW" | tr -d " ")
if [ "$lines" -gt 0 ]; then
  report PASS ci-workflow:file "$REL ($lines lines)"
else
  report FAIL ci-workflow:file "$REL is empty"
  finish
  exit $?
fi

# --- GitHub needs these keys at the top level --------------------------------
for key in name on jobs permissions; do
  if grep -qE "^${key}:" "$WORKFLOW"; then
    report PASS "ci-workflow:key:$key" "top-level ${key}:"
  else
    report FAIL "ci-workflow:key:$key" "top-level ${key}: is missing"
  fi
done

# --- triggers ----------------------------------------------------------------
for trigger in push pull_request workflow_dispatch; do
  if grep -qE "^[[:space:]]+${trigger}:" "$WORKFLOW"; then
    report PASS "ci-workflow:trigger:$trigger" "the pipeline runs on ${trigger}"
  else
    report FAIL "ci-workflow:trigger:$trigger" "the pipeline never runs on ${trigger}"
  fi
done

# --- every job pins its runner and a timeout ---------------------------------
jobs=$(awk '
  /^jobs:[[:space:]]*$/ { inside = 1; next }
  inside && /^[^[:space:]#]/ { inside = 0 }
  inside && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { count++ }
  END { print count + 0 }
' "$WORKFLOW")
runs_on=$(grep -cE "^[[:space:]]*runs-on:" "$WORKFLOW")
timeouts=$(grep -cE "^[[:space:]]*timeout-minutes:" "$WORKFLOW")
if [ "$jobs" -ge 1 ] && [ "$runs_on" -ge "$jobs" ] && [ "$timeouts" -ge "$jobs" ]; then
  report PASS ci-workflow:jobs "${jobs} job(s), each with runs-on and timeout-minutes"
elif [ "$jobs" -lt 1 ]; then
  report FAIL ci-workflow:jobs "no job is defined under jobs:"
else
  report FAIL ci-workflow:jobs \
    "${jobs} job(s) but ${runs_on} runs-on and ${timeouts} timeout-minutes"
fi

# --- every local script the workflow calls exists ----------------------------
# Extracted from the whole file (run: blocks and comments alike): a path the
# workflow mentions must be real, otherwise a renamed script silently stops
# being tested.
paths=$(grep -oE "$PATHS_RE" "$WORKFLOW" | sed "s|^\./||" | sort -u)
if [ -z "$paths" ]; then
  report FAIL ci-workflow:exists "the workflow calls no local script at all"
else
  missing=
  count=0
  for path in $paths; do
    count=$((count + 1))
    [ -f "$SMOKE_ROOT/$path" ] || missing="$missing $path"
  done
  if [ -n "$missing" ]; then
    report FAIL ci-workflow:exists "the workflow calls missing scripts:$missing"
  else
    report PASS ci-workflow:exists "$count local script(s) exist"
  fi
fi

# --- a script invoked as ./path must be executable ---------------------------
executed=$(grep -oE "$EXEC_RE" "$WORKFLOW" | sed "s|^\./||" | sort -u)
notexec=
for path in $executed; do
  [ -f "$SMOKE_ROOT/$path" ] || continue
  [ -x "$SMOKE_ROOT/$path" ] || notexec="$notexec $path"
done
if [ -n "$notexec" ]; then
  report FAIL ci-workflow:modes "executed directly but not executable:$notexec"
elif [ -z "$executed" ]; then
  report SKIP ci-workflow:modes "no script is invoked as ./path"
else
  count=$(printf "%s\n" "$executed" | wc -l | tr -d " ")
  report PASS ci-workflow:modes "$count script(s) run directly and are executable"
fi

# --- the gate runs the checks it claims to run -------------------------------
# Each pattern allows the ./ prefix and rejects the bench/tests/ spelling of a
# bare tests/ path.
require_invocation() { # pattern id label
  if grep -qE "$1" "$WORKFLOW"; then
    report PASS "ci-workflow:runs:$2" "the gate runs $3"
  else
    report FAIL "ci-workflow:runs:$2" "the gate never runs $3"
  fi
}

require_invocation 'scripts/check-secrets[.]sh' 'secrets' \
  'the secret scan (scripts/check-secrets.sh)'
require_invocation 'scripts/check-repo[.]sh' 'repo' \
  'the repository checks (scripts/check-repo.sh)'
require_invocation '(^|[[:space:]])([.]/)?tests/smoke[.]sh' 'smoke' \
  'the repo smoke suite (tests/smoke.sh)'
require_invocation 'bench/tests/smoke[.]sh' 'bench-harness' \
  'the bench harness smoke (bench/tests/smoke.sh)'
require_invocation '(^|[[:space:]])([.]/)?tests/bench_python[.]sh' 'bench-stats' \
  'the bench statistics tests (tests/bench_python.sh)'
require_invocation '(^|[[:space:]])([.]/)?tests/ci-workflow[.]sh' 'self' \
  'this workflow check (tests/ci-workflow.sh)'
require_invocation '^[[:space:]]+run:[[:space:]]+bash tests/tf[.]sh[[:space:]]*$' 'terraform' \
  'terraform validate and the mocked terraform tests (tests/tf.sh)'
require_invocation 'shellcheck .*"[$][{]every_finding\[@\][}]"' 'shellcheck' \
  'shellcheck over scripts/*.sh'
require_invocation 'shellcheck .*--severity=error "[$][{]errors_only\[@\][}]"' 'shellcheck-errors' \
  'shellcheck for errors over local/*.sh and bench/**/*.sh'

if awk '
  /^      - name:/ { strict = 0; skip = 0; runs = 0 }
  /^[[:space:]]+SMOKE_TF_STRICT:[[:space:]]*"1"[[:space:]]*$/ { strict = 1 }
  /SMOKE_TF_SKIP_INIT/ { skip = 1 }
  /^[[:space:]]+run:[[:space:]]+bash tests\/tf[.]sh[[:space:]]*$/ { runs = 1 }
  strict && runs && !skip { found = 1 }
  END { exit found ? 0 : 1 }
' "$WORKFLOW"; then
  report PASS ci-workflow:terraform-strict "tests/tf.sh runs with SMOKE_TF_STRICT=1: a skipped terraform check fails the gate"
else
  report FAIL ci-workflow:terraform-strict "no step runs tests/tf.sh with SMOKE_TF_STRICT=1 and without SMOKE_TF_SKIP_INIT"
fi

if grep -qE 'every_finding=[(]scripts/[*][.]sh[)]' "$WORKFLOW" &&
   grep -qE 'errors_only=[(]local/[*][.]sh bench/[*][*]/[*][.]sh[)]' "$WORKFLOW"; then
  report PASS ci-workflow:shellcheck-scope "shellcheck covers scripts/*.sh, local/*.sh and bench/**/*.sh"
else
  report FAIL ci-workflow:shellcheck-scope "shellcheck must cover scripts/*.sh, local/*.sh and bench/**/*.sh"
fi

# --- terraform and the actions are pinned ------------------------------------
version_ge() {
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = "$2" ]
}

ci_terraform=$(sed -n 's/^[[:space:]]*terraform_version:[[:space:]]*"\{0,1\}\([0-9][0-9]*[.][0-9][0-9]*[.][0-9][0-9]*\)"\{0,1\}[[:space:]]*$/\1/p' "$WORKFLOW" | head -1)
required_terraform=$(grep -hoE 'required_version[[:space:]]*=[[:space:]]*">= *[0-9]+[.][0-9]+[.][0-9]+"' \
  "$SMOKE_ROOT"/terraform/modules/*/*.tf "$SMOKE_ROOT"/terraform/envs/*/*.tf 2>/dev/null |
  grep -oE '[0-9]+[.][0-9]+[.][0-9]+' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)
if [ -z "$ci_terraform" ]; then
  report FAIL ci-workflow:terraform-version "setup-terraform has no exact terraform_version (x.y.z)"
elif [ -z "$required_terraform" ]; then
  report FAIL ci-workflow:terraform-version "no required_version = \">= x.y.z\" found under terraform/"
elif version_ge "$ci_terraform" "$required_terraform"; then
  report PASS ci-workflow:terraform-version "terraform $ci_terraform is pinned (required_version >= $required_terraform)"
else
  report FAIL ci-workflow:terraform-version "terraform $ci_terraform is older than required_version >= $required_terraform"
fi

uses_total=$(grep -cE '^[[:space:]]*(-[[:space:]]+)?uses:' "$WORKFLOW")
unpinned=$(grep -E '^[[:space:]]*(-[[:space:]]+)?uses:' "$WORKFLOW" | grep -vE '@[0-9a-f]{40}[[:space:]]*$' | sed 's/^[[:space:]]*//' | tr '\n' ' ')
if [ "$uses_total" -eq 0 ]; then
  report FAIL ci-workflow:actions-pinned "the workflow uses no action at all"
elif [ -n "$unpinned" ]; then
  report FAIL ci-workflow:actions-pinned "not pinned by commit SHA: $unpinned"
else
  report PASS ci-workflow:actions-pinned "$uses_total action reference(s) pinned by commit SHA"
fi

# --- the file parses, when PyYAML is around ----------------------------------
pick_yaml_python() {
  local candidate path
  for candidate in ${SMOKE_PYTHON:-} python3 python3.14 python3.13 python3.12 \
                   python3.11 python3.10 python; do
    [ -n "$candidate" ] || continue
    # Every interpreter a PATH entry resolves to is probed: the first python3
    # on PATH often has no PyYAML while /usr/bin/python3 does (tests/yaml.sh
    # picks an interpreter the same way).
    for path in $( { which -a "$candidate" 2>/dev/null || command -v "$candidate" 2>/dev/null; } \
                   | awk '!seen[$0]++'); do
      [ -x "$path" ] || continue
      if "$path" -c 'import yaml' >/dev/null 2>&1; then
        printf "%s" "$path"
        return 0
      fi
    done
  done
  return 1
}

work=$(make_tmpdir) || {
  report FAIL ci-workflow:tmp "cannot create a temporary directory"
  finish
  exit $?
}
cleanup() { rm -rf "$work"; }
trap cleanup EXIT INT TERM

# The parse also writes every run: block out as a shell script, so a typo in a
# CI command is caught here instead of on the next push.
if py=$(pick_yaml_python); then
  if "$py" - "$WORKFLOW" "$work" >"$work/yaml.log" 2>&1 <<'PY'
import os
import sys

import yaml

workflow, out_dir = sys.argv[1], sys.argv[2]
with open(workflow, encoding='utf-8') as handle:
    document = yaml.safe_load(handle)

if not isinstance(document, dict):
    raise SystemExit('the workflow is not a YAML mapping')
jobs = document.get('jobs')
if not jobs:
    raise SystemExit('the workflow defines no jobs')
count = 0
for job_name, job in jobs.items():
    if not isinstance(job, dict):
        raise SystemExit('job %s is not a mapping' % job_name)
    steps = job.get('steps')
    if steps is None:
        if 'uses' in job:
            continue
        raise SystemExit('job %s has neither steps nor uses' % job_name)
    for index, step in enumerate(steps):
        if not isinstance(step, dict):
            raise SystemExit('job %s step %d is not a mapping' % (job_name, index))
        run = step.get('run')
        if run is None:
            continue
        if step.get('shell') not in (None, 'bash'):
            continue  # a non-bash shell needs its own parser
        if '${{' in run:
            continue  # GitHub expressions are expanded before the shell sees them
        count += 1
        with open(os.path.join(out_dir, 'step-%02d.sh' % count), 'w',
                  encoding='utf-8') as handle:
            handle.write(run if run.endswith('\n') else run + '\n')
print('run blocks: %d' % count)
PY
  then
    report PASS ci-workflow:yaml "parses with PyYAML ($py)"
    shell_error=
    blocks=0
    for block in "$work"/step-*.sh; do
      [ -e "$block" ] || continue
      blocks=$((blocks + 1))
      if ! bash -n "$block" 2>"$work/shell.err"; then
        [ -n "$shell_error" ] || shell_error="$(basename "$block"): $(error_line "$work/shell.err")"
      fi
    done
    if [ -n "$shell_error" ]; then
      report FAIL ci-workflow:shell "$shell_error"
    elif [ "$blocks" -eq 0 ]; then
      report SKIP ci-workflow:shell "the workflow has no run: block to parse"
    else
      report PASS ci-workflow:shell "$blocks run block(s) parse with bash -n"
    fi
  else
    report FAIL ci-workflow:yaml "$(error_line "$work/yaml.log")"
    report SKIP ci-workflow:shell "no run: block could be extracted"
    show_log "$work/yaml.log"
  fi
else
  report SKIP ci-workflow:yaml "no python3 with PyYAML; the yaml suite covers the parse"
  report SKIP ci-workflow:shell "no python3 with PyYAML; the run: blocks are not parsed"
fi

finish
exit $?
