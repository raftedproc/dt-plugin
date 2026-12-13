#!/usr/bin/env bash
# Secret hygiene checks for the repository.
#
# Preferred mode: when scripts/check-secrets.sh exists (maintained with the
# deploy tooling) it is executed and its exit status is the result
# (0 = clean, anything else = FAIL).
#
# Fallback while that script does not exist yet:
#   * .gitignore still covers the secret file masks;
#   * no secret-mask file is tracked or untracked-and-not-ignored;
#   * no private key block and no AWS access key id in the working tree.
set -uo pipefail

SMOKE_SUITE=secrets
# shellcheck source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"

WRAPPER=$SMOKE_ROOT/scripts/check-secrets.sh
TIMEOUT=${SMOKE_SECRETS_TIMEOUT:-120}

banner "secrets: repository hygiene"

if ! has git || ! git -C "$SMOKE_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  report SKIP secrets:git "not a git repository"
  finish
  exit $?
fi
cd "$SMOKE_ROOT" || exit 1

work=$(make_tmpdir) || {
  report FAIL secrets:tmp "cannot create a temporary directory"
  finish
  exit $?
}
cleanup() { rm -rf "$work"; }
trap cleanup EXIT INT TERM

# --- preferred: the shared scripts/check-secrets.sh -------------------------
if [ -f "$WRAPPER" ]; then
  log=$work/check-secrets.log
  say "-- secrets: scripts/check-secrets.sh"
  run_capture "$log" "$TIMEOUT" bash "$WRAPPER"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    report PASS secrets:check-secrets "scripts/check-secrets.sh: clean"
  elif is_timeout "$rc"; then
    report FAIL secrets:check-secrets "scripts/check-secrets.sh timed out after ${TIMEOUT}s"
  else
    report FAIL secrets:check-secrets "scripts/check-secrets.sh exited $rc: $(error_line "$log")"
    show_log "$log"
  fi
  finish
  exit $?
fi

# --- fallback: minimal file masks and content probes ------------------------

# 1. The ignore rules that keep generated secrets out of git.
required="secrets.env .env *.env *.cnf *.pem *.key *.p12 id_rsa* id_ed25519* hosts*.json inventory.ini inventory.yml *.tfstate"
missing=""
for pat in $required; do
  grep -qxF -- "$pat" .gitignore 2>/dev/null || missing="$missing $pat"
done
if [ ! -f .gitignore ]; then
  report FAIL secrets:gitignore ".gitignore is missing"
elif [ -z "$missing" ]; then
  report PASS secrets:gitignore "secret file masks are in .gitignore"
else
  report FAIL secrets:gitignore "missing masks:$missing"
fi

# 2. Secret-mask files that git already tracks.
risky='(^|/)(\.env|\.env\..*|secrets\.env|secrets?\.ya?ml|secrets?\.vault\.ya?ml|id_rsa.*|id_ed25519.*|inventory\.(ini|yml)|hosts[^/]*\.json)$|\.(pem|key|p12|pfx|jks|tfstate)$|\.tfstate\.[a-z]+$'
git ls-files > "$work/tracked.txt" 2>/dev/null
grep -E "$risky" "$work/tracked.txt" 2>/dev/null \
  | grep -vE '\.(example|tmpl|sample|dist|pub)($|\.)' > "$work/tracked-risky.txt"
if [ -s "$work/tracked-risky.txt" ]; then
  report FAIL secrets:tracked "tracked secret-mask files: $(tr '\n' ' ' < "$work/tracked-risky.txt")"
else
  report PASS secrets:tracked "no tracked secret-mask files"
fi

# 3. Secret-mask files present in the working tree but not ignored by git.
find "$SMOKE_ROOT" \
  \( -type d \( -name .git -o -name .terraform -o -name node_modules -o -name __pycache__ \) -prune \) \
  -o -type f \( -name '.env' -o -name 'secrets.env' -o -name 'secrets.yml' -o -name 'secrets.yaml' \
    -o -name '*.pem' -o -name '*.key' -o -name '*.p12' -o -name '*.pfx' \
    -o -name 'id_rsa*' -o -name 'id_ed25519*' -o -name 'inventory.ini' -o -name 'inventory.yml' \
    -o -name 'hosts*.json' -o -name '*.tfstate' -o -name '*.tfstate.*' \) -print \
  > "$work/mask-files.txt" 2>/dev/null
unignored=""
ignored=0
while IFS= read -r f; do
  rel=${f#"$SMOKE_ROOT"/}
  base=$(basename "$f")
  case "$base" in
    *.example|*.example.*|*.tmpl|*.sample|*.dist|*.pub) continue ;;
  esac
  if git ls-files --error-unmatch -- "$rel" >/dev/null 2>&1; then
    continue
  fi
  if git check-ignore -q -- "$rel"; then
    ignored=$((ignored + 1))
  else
    unignored="$unignored $rel"
  fi
done < "$work/mask-files.txt"
if [ -n "$unignored" ]; then
  report FAIL secrets:untracked "not git-ignored:$unignored"
elif [ "$ignored" -gt 0 ]; then
  report PASS secrets:untracked "$ignored secret-mask file(s) present, all git-ignored"
else
  report PASS secrets:untracked "no secret-mask files in the working tree"
fi

# 4. Content probes: private key blocks and AWS access key ids.
find "$SMOKE_ROOT" \
  \( -type d \( -name .git -o -name .terraform -o -name node_modules -o -name __pycache__ \) -prune \) \
  -o -type f -size -2M -print \
  > "$work/text-files.txt" 2>/dev/null
nfiles=0
key_hits=""
aws_hits=""
if [ -s "$work/text-files.txt" ]; then
  nfiles=$(wc -l < "$work/text-files.txt" | tr -d ' ')
  key_hits=$(xargs grep -lI 'BEGIN [A-Z ]*PRIVATE KEY' < "$work/text-files.txt" 2>/dev/null | sed "s|^$SMOKE_ROOT/||" | head -5 | tr '\n' ' ')
  aws_hits=$(xargs grep -lIE 'AKIA[0-9A-Z]{16}' < "$work/text-files.txt" 2>/dev/null | sed "s|^$SMOKE_ROOT/||" | head -5 | tr '\n' ' ')
fi
if [ -n "$key_hits" ]; then
  report FAIL secrets:private-keys "private key block in: $key_hits"
else
  report PASS secrets:private-keys "no private key blocks in $nfiles text files"
fi
if [ -n "$aws_hits" ]; then
  report FAIL secrets:aws-keys "AWS access key id in: $aws_hits"
else
  report PASS secrets:aws-keys "no AWS access key ids in $nfiles text files"
fi

finish
exit $?
