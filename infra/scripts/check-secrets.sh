#!/usr/bin/env bash
#
# check-secrets.sh - scan the repository for leaked secrets and key material.
#
# What is scanned:
#   * the working tree: every file tracked by git plus every untracked file that
#     .gitignore does not exclude;
#   * the git index: the staged blob content.
# Files that .gitignore excludes are reported as warnings only: they are expected
# to hold local credentials.
#
# The patterns are regex heuristics, not a proof. A clean run does not mean the
# git history is clean; use gitleaks or trufflehog for history and entropy scans.
#
# Exit codes: 0 clean, 1 findings, 2 usage or environment error.
# Inline allow marker: put "secret-scan: allow" on a line to skip that line.

set -uo pipefail

PROG=${0##*/}
SCAN_TREE=1
SCAN_INDEX=1
STRICT=0
QUIET=0
FIX_HINT=0
INCLUDE_IGNORED=0
MAX_BYTES=2097152
ROOT_ARG=

usage() {
  cat <<USAGE
Usage: $PROG [options]

Scan the working tree and the git index for secret material.

Options:
  --fix-hint         print remediation hints even when nothing was found
  --strict           treat warnings as findings
  --quiet            print findings and the summary only
  --tree-only        skip the git index scan
  --index-only       skip the working tree scan
  --include-ignored  also scan files excluded by .gitignore
  --max-bytes N      skip files larger than N bytes (default 2097152)
  --path DIR         scan DIR instead of the current git work tree
  -h, --help         show this help

Exit codes: 0 clean, 1 findings, 2 usage or environment error.
USAGE
}

while [ $# -gt 0 ]; do
  case $1 in
    --fix-hint) FIX_HINT=1 ;;
    --strict) STRICT=1 ;;
    --quiet|-q) QUIET=1 ;;
    --tree-only) SCAN_INDEX=0 ;;
    --index-only) SCAN_TREE=0 ;;
    --include-ignored) INCLUDE_IGNORED=1 ;;
    --max-bytes)
      shift
      MAX_BYTES=${1:-}
      case $MAX_BYTES in
        ''|*[!0-9]*)
          echo "$PROG: --max-bytes needs a number" >&2
          exit 2
          ;;
      esac
      ;;
    --path)
      shift
      ROOT_ARG=${1:-}
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "$PROG: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

# Resolve the repository root: --path wins, then the git work tree, then the
# parent of this script.
if [ -n "$ROOT_ARG" ]; then
  if ! ROOT=$(cd "$ROOT_ARG" 2>/dev/null && pwd); then
    echo "$PROG: cannot enter directory: $ROOT_ARG" >&2
    exit 2
  fi
else
  ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || ROOT=
  if [ -z "$ROOT" ]; then
    ROOT=$(cd "$(dirname "$0")/.." && pwd) || exit 2
  fi
fi

HAVE_GIT=0
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  HAVE_GIT=1
else
  SCAN_INDEX=0
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/check-secrets.XXXXXX") || {
  echo "$PROG: cannot create a temporary directory" >&2
  exit 2
}
trap 'rm -rf "$WORK"' EXIT HUP INT TERM

LIST=$WORK/list
SCANLIST=$WORK/scanlist
FINDINGS=$WORK/findings
: > "$LIST"
: > "$SCANLIST"
: > "$FINDINGS"
FILE_COUNT=0
BIG_COUNT=0

# Pattern table: id|severity|extra grep flags|extended regular expression.
# The regex is the last field, so it may contain "|" freely.
PATFILE=$WORK/patterns
cat > "$PATFILE" <<'PATTERNS'
pem_private_key|critical||-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----
ssh_private_key|critical||-----BEGIN (OPENSSH|RSA|DSA|ECDSA|EC) PRIVATE KEY-----
putty_private_key|critical||^PuTTY-User-Key-File-[0-9]+:
key_phrase|warn||BEGIN ([A-Z]+ ){0,3}PRIVATE KEY
aws_access_key_id|critical||(AKIA|ASIA|AGPA|AIDA|AROA|ANPA|ANVA|AIPA)[0-9A-Z]{16}
aws_secret_access_key_value|critical|-i|aws_secret_access_key[[:space:]]*[:=][[:space:]]*["']?[A-Za-z0-9/+=]{8,}
password_literal|critical||[A-Za-z0-9_]*(PASSWORD|PASSWD|PWD|SECRET|TOKEN)=["']?[A-Za-z0-9]
identified_by_literal|critical|-i|IDENTIFIED[[:space:]]+(WITH[[:space:]]+[A-Za-z0-9_]+[[:space:]]+)?BY[[:space:]]+['"][^'"$%{]
yaml_password_literal|warn|-i|^[[:space:]]*(-[[:space:]]+)?[A-Za-z0-9_]*(password|passwd|secret|token|api_key|apikey|access_key)[[:space:]]*:[[:space:]]*["']?[A-Za-z0-9_./+-]
PATTERNS

# ---------------------------------------------------------------- helpers
emit() { # rank severity id path line text
  echo "$1|$2|$3|$4|$5|$6" >> "$FINDINGS"
}

# Long runs of base64-ish characters are masked so a leak never lands in a
# CI log in full.
redact() {
  echo "$1" | cut -c1-200 | sed -E 's#[A-Za-z0-9+/]{24,}#<redacted>#g'
}

line_allowed() {
  case $1 in
    *'secret-scan: allow'*|*'pragma: allowlist secret'*|*'gitleaks:allow'*) return 0 ;;
  esac
  return 1
}

# Obvious placeholders: they document a value, they do not leak one.
is_placeholder() {
  case $1 in
    *REPLACE*|*replace_me*|*CHANGEME*|*CHANGE_ME*|*changeme*) return 0 ;;
    *placeholder*|*PLACEHOLDER*|*redacted*|*REDACTED*|*dummy*|*DUMMY*) return 0 ;;
    *your_*|*YOUR_*|*xxx*|*XXX*) return 0 ;;
    *"'__"*|*'"__'*|*=__*) return 0 ;;
  esac
  return 1
}

label_of() {
  case $1 in
    pem_private_key) echo "PEM private key header" ;;
    ssh_private_key) echo "SSH private key header" ;;
    putty_private_key) echo "PuTTY private key file" ;;
    key_phrase) echo "private key header without dashes" ;;
    aws_access_key_id) echo "AWS access key ID" ;;
    aws_secret_access_key_value) echo "AWS secret access key value" ;;
    password_literal) echo "password literal in code or template" ;;
    identified_by_literal) echo "MySQL IDENTIFIED BY with a literal password" ;;
    yaml_password_literal) echo "password-like YAML value" ;;
    secret_file_committed) echo "secret file in the git index" ;;
    secret_file_untracked) echo "secret file present and not ignored" ;;
    secret_file_ignored) echo "secret file present but ignored" ;;
    *) echo "$1" ;;
  esac
}

keep_finding() { # id line-text; returns 1 to drop the finding
  local val
  case $1 in
    key_phrase)
      case $2 in *'-----BEGIN'*) return 1 ;; esac
      ;;
    pem_private_key)
      # SSH armored keys are reported once, under ssh_private_key.
      case $2 in
        *'-----BEGIN OPENSSH PRIVATE KEY'*|*'-----BEGIN RSA PRIVATE KEY'*) return 1 ;;
        *'-----BEGIN DSA PRIVATE KEY'*|*'-----BEGIN EC PRIVATE KEY'*) return 1 ;;
        *'-----BEGIN ECDSA PRIVATE KEY'*) return 1 ;;
      esac
      ;;
    aws_secret_access_key_value)
      is_placeholder "$2" && return 1
      ;;
    password_literal|identified_by_literal)
      is_placeholder "$2" && return 1
      ;;
    yaml_password_literal)
      # "update_password: always" and friends carry no secret: look at the value.
      val=${2#*:}
      val=$(echo "$val" | sed -E 's/^[[:space:]]*//')
      case $val in
        always|never|yes|no|true|false|on|off|prompt|required|optional|manual|auto|"") return 1 ;;
      esac
      is_placeholder "$2" && return 1
      ;;
  esac
  return 0
}

handle_hit() { # id severity "path:line:text"
  local id=$1 sev=$2 out=$3 rel num text rank
  rel=${out%%:*}
  out=${out#*:}
  num=${out%%:*}
  text=${out#*:}
  case $num in
    ''|*[!0-9]*) return 0 ;;
  esac
  line_allowed "$text" && return 0
  keep_finding "$id" "$text" || return 0
  if [ "$sev" = critical ]; then rank=0; else rank=1; fi
  emit "$rank" "$sev" "$id" "$rel" "$num" "$(redact "$text")"
}

# ------------------------------------------------------------ file listing
build_file_list() {
  : > "$LIST"
  if [ "$HAVE_GIT" = 1 ]; then
    git -C "$ROOT" ls-files -z --cached --others --exclude-standard >> "$LIST" 2>/dev/null || true
    if [ "$INCLUDE_IGNORED" = 1 ]; then
      git -C "$ROOT" ls-files -z --others --ignored --exclude-standard >> "$LIST" 2>/dev/null || true
    fi
  else
    ( cd "$ROOT" && find . -type f -not -path './.git/*' -print0 ) >> "$LIST" 2>/dev/null || true
  fi
}

prepare_scan_list() {
  local f size
  while IFS= read -r -d '' f; do
    f=${f#./}
    [ -n "$f" ] || continue
    [ -f "$ROOT/$f" ] || continue
    size=$(wc -c < "$ROOT/$f" 2>/dev/null)
    size=${size// /}
    case ${size:-0} in
      ''|*[!0-9]*) size=0 ;;
    esac
    if [ "$size" -gt "$MAX_BYTES" ]; then
      BIG_COUNT=$((BIG_COUNT + 1))
      continue
    fi
    printf '%s\0' "$f" >> "$SCANLIST"
    FILE_COUNT=$((FILE_COUNT + 1))
  done < "$LIST"
}

# ------------------------------------------------------------- pattern scan
scan_pattern() { # id severity flags regex
  local id=$1 sev=$2 flags=$3 re=$4 out
  if [ "$SCAN_TREE" = 1 ] && [ -s "$SCANLIST" ]; then
    (
      # The file list is relative to $ROOT, so search from there.
      cd "$ROOT" || exit 0
      # shellcheck disable=SC2086
      xargs -0 grep -HnI $flags -E -e "$re" -- < "$SCANLIST" 2>/dev/null |
        while IFS= read -r out; do
          handle_hit "$id" "$sev" "$out"
        done
    )
  fi
  if [ "$SCAN_INDEX" = 1 ] && [ "$HAVE_GIT" = 1 ]; then
    # shellcheck disable=SC2086
    git -C "$ROOT" grep --cached -I -n $flags -E -e "$re" 2>/dev/null |
      while IFS= read -r out; do
        handle_hit "$id" "$sev" "$out"
      done
  fi
}

# ---------------------------------------------------------------- file masks
classify_path() { # path -> "severity|reason", or nothing
  local base=${1##*/}
  case $base in
    *.pem) echo 'critical|PEM bundle, usually a private key' ;;
    *.key) echo 'critical|private key file (*.key)' ;;
    *.p12|*.pfx) echo 'critical|PKCS#12 keystore' ;;
    *.jks|*.keystore) echo 'critical|Java keystore' ;;
    *.ppk) echo 'critical|PuTTY private key' ;;
    *.tfstate|*.tfstate.*) echo 'critical|Terraform state with plaintext secrets' ;;
    *.env) echo 'critical|dotenv file' ;;
    client_env.sh) echo 'critical|client env file with credentials' ;;
    secrets.yml|secrets.yaml|secrets.local.yml|secrets.vault.yml) echo 'critical|secrets file' ;;
    id_rsa|id_rsa.*|id_dsa|id_dsa.*|id_ecdsa|id_ecdsa.*|id_ed25519|id_ed25519.*)
      case $base in
        *.pub) echo 'warn|public SSH key' ;;
        *) echo 'critical|SSH private key file' ;;
      esac
      ;;
  esac
}

scan_secret_files() {
  local f out sev reason
  if [ "$HAVE_GIT" = 1 ]; then
    if [ "$SCAN_INDEX" = 1 ]; then
      git -C "$ROOT" ls-files -z --cached 2>/dev/null |
        while IFS= read -r -d '' f; do
          out=$(classify_path "$f")
          [ -n "$out" ] || continue
          sev=${out%%|*}
          reason=${out#*|}
          emit 0 "$sev" secret_file_committed "$f" 0 "$reason (in the git index)"
        done
    fi
    if [ "$SCAN_TREE" = 1 ]; then
      git -C "$ROOT" ls-files -z --others --exclude-standard 2>/dev/null |
        while IFS= read -r -d '' f; do
          out=$(classify_path "$f")
          [ -n "$out" ] || continue
          sev=${out%%|*}
          reason=${out#*|}
          emit 0 "$sev" secret_file_untracked "$f" 0 "$reason (untracked and not ignored)"
        done
      git -C "$ROOT" ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null |
        while IFS= read -r -d '' f; do
          f=${f%/}
          out=$(classify_path "$f")
          [ -n "$out" ] || continue
          emit 1 warn secret_file_ignored "$f" 0 "secret file present but ignored by git"
        done
    fi
  else
    while IFS= read -r -d '' f; do
      out=$(classify_path "$f")
      [ -n "$out" ] || continue
      sev=${out%%|*}
      reason=${out#*|}
      emit 0 "$sev" secret_file_untracked "$f" 0 "$reason (no git metadata)"
    done < "$SCANLIST"
  fi
}

# ------------------------------------------------------------------- report
print_hints() {
  cat <<HINTS
What to do:
  1. Treat every finding as burned: rotate the credential first, delete second.
     Git history keeps the old blobs even after the file is gone.
  2. Remove the file or line from the index: git rm --cached <path>, then add
     the pattern to .gitignore (*.pem, *.key, *.tfstate, secrets.env, ...).
  3. Move the value out of the template: Ansible Vault, an ignored file passed
     with -e @..., or an environment variable read by the playbook.
  4. Purge the history once the secret is rotated:
     git filter-repo --path <path> --invert-paths, then force-push and tell
     every clone to re-fetch.
  5. False positive? Add the marker "secret-scan: allow" to that line and say
     why in the commit message.
HINTS
}

report() {
  local crit warn rank sev id path num text loc tag
  local uniq=$WORK/findings.unique
  : > "$uniq"
  if [ -s "$FINDINGS" ]; then
    # The same line can be seen in the work tree and in the index: keep one.
    LC_ALL=C sort -u "$FINDINGS" > "$uniq"
  fi
  crit=$(grep -c '^0|' "$uniq" 2>/dev/null) || true
  warn=$(grep -c '^1|' "$uniq" 2>/dev/null) || true
  crit=${crit:-0}
  warn=${warn:-0}

  if [ -s "$uniq" ]; then
    LC_ALL=C sort -t '|' -k1,1n -k4,4 -k5,5n "$uniq" |
      while IFS='|' read -r rank sev id path num text; do
        if [ "$sev" = critical ]; then tag=CRIT; else tag=WARN; fi
        if [ "$num" = 0 ]; then loc=$path; else loc=$path:$num; fi
        echo "$tag  $loc  [$id] $(label_of "$id"): $text"
      done
  fi

  echo
  echo "== check-secrets: $FILE_COUNT file(s) scanned, $crit critical, $warn warning(s) =="
  if [ "$BIG_COUNT" -gt 0 ]; then
    echo "   NOTE: $BIG_COUNT file(s) skipped as larger than $MAX_BYTES bytes"
  fi
  if [ "$HAVE_GIT" = 0 ]; then
    echo "   NOTE: not a git repository, the index scan was skipped"
  fi
  if [ "$SCAN_TREE" = 0 ]; then
    echo "   NOTE: working tree scan disabled (--index-only)"
  fi

  if [ "$FIX_HINT" = 1 ]; then
    print_hints
    echo
  elif [ "$crit" -gt 0 ]; then
    print_hints
    echo
  elif [ "$warn" -gt 0 ] && [ "$QUIET" = 0 ]; then
    echo "   run with --fix-hint for remediation steps"
    echo
  fi

  if [ "$crit" -gt 0 ]; then
    echo "FAIL: $crit critical finding(s)"
    exit 1
  fi
  if [ "$STRICT" = 1 ] && [ "$warn" -gt 0 ]; then
    echo "FAIL (--strict): $warn warning(s)"
    exit 1
  fi
  echo "OK: no critical findings"
  exit 0
}

# --------------------------------------------------------------------- main
build_file_list
prepare_scan_list

if [ "$QUIET" = 0 ]; then
  echo "== check-secrets: $ROOT =="
  if [ "$SCAN_TREE" = 1 ]; then
    echo "   working tree: tracked files plus untracked files that are not ignored"
  fi
  if [ "$SCAN_INDEX" = 1 ]; then
    echo "   git index: staged content"
  fi
  if [ "$INCLUDE_IGNORED" = 1 ]; then
    echo "   ignored files are scanned too"
  fi
fi

while IFS='|' read -r pat_id pat_sev pat_flags pat_re; do
  [ -n "$pat_id" ] || continue
  case $pat_id in
    #*) continue ;;
  esac
  scan_pattern "$pat_id" "$pat_sev" "$pat_flags" "$pat_re"
done < "$PATFILE"

scan_secret_files
report
