#!/usr/bin/env bash
#
# check-repo.sh - fast, offline sanity checks for the repository.
#
# Checks:
#   fmt       terraform fmt -check -recursive
#   ansible   ansible-playbook --syntax-check for every playbook
#   yaml      every *.yml / *.yaml file parses with PyYAML
#   compose   docker compose config -q for local/*.yml
#   markdown  balanced backticks and closed code fences in *.md
#
# A missing tool is reported as SKIP and never fails the run. A skipped check
# means "not verified here", not "verified clean".
#
# Exit codes: 0 all checks passed or were skipped, 1 a check failed,
#             2 usage error.
#
# Usage: scripts/check-repo.sh [--only check[,check...]] [--quiet] [file...]
# The optional file arguments are used by the yaml check only; pre-commit
# passes the staged files that way.

set -uo pipefail

PROG=${0##*/}
FAILED=0
SKIPPED=0
ONLY=
QUIET=0
FILES=()

usage() {
  cat <<USAGE
Usage: $PROG [options] [file...]

Options:
  --only LIST   run only the listed checks (comma separated):
                fmt, ansible, yaml, compose, markdown
  --quiet       print failures and the summary only
  -h, --help    show this help

Exit codes: 0 passed or skipped, 1 failed, 2 usage error.
USAGE
}

while [ $# -gt 0 ]; do
  case $1 in
    --only)
      shift
      ONLY=${1:-}
      ;;
    --only=*) ONLY=${1#*=} ;;
    --quiet|-q) QUIET=1 ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "$PROG: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *) FILES[${#FILES[@]}]=$1 ;;
  esac
  shift
done

ONLY=$(echo "$ONLY" | tr ' ' ',')
if [ -n "$ONLY" ]; then
  for check_name in $(echo "$ONLY" | tr ',' ' '); do
    case $check_name in
      fmt|ansible|yaml|compose|markdown) ;;
      *)
        echo "$PROG: unknown check: $check_name" >&2
        exit 2
        ;;
    esac
  done
fi

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || ROOT=
if [ -z "$ROOT" ]; then
  ROOT=$(cd "$(dirname "$0")/.." && pwd) || exit 2
fi
cd "$ROOT" || exit 2

WORK=$(mktemp -d "${TMPDIR:-/tmp}/check-repo.XXXXXX") || {
  echo "$PROG: cannot create a temporary directory" >&2
  exit 2
}
trap 'rm -rf "$WORK"' EXIT HUP INT TERM

ok() { echo "PASS  $*"; }
bad() { echo "FAIL  $*"; FAILED=$((FAILED + 1)); }
skipped() { echo "SKIP  $*"; SKIPPED=$((SKIPPED + 1)); }
detail() { sed 's/^/        /'; }
want() {
  [ -z "$ONLY" ] && return 0
  case ",$ONLY," in
    *",$1,"*) return 0 ;;
  esac
  return 1
}

# ------------------------------------------------------------- terraform fmt
check_fmt() {
  local targets="" out
  if ! command -v terraform >/dev/null 2>&1; then
    skipped "terraform fmt: terraform is not installed"
    return 0
  fi
  if [ -d terraform ] && [ -n "$(find terraform -name '*.tf' -not -path '*/.terraform/*' -print -quit 2>/dev/null)" ]; then
    targets="terraform"
  fi
  if [ -n "$(find . -maxdepth 1 -name '*.tf' -print -quit 2>/dev/null)" ]; then
    targets="$targets ."
  fi
  if [ -z "$targets" ]; then
    skipped "terraform fmt: no *.tf files"
    return 0
  fi
  # shellcheck disable=SC2086
  if out=$(terraform fmt -check -recursive $targets 2>&1); then
    ok "terraform fmt ($targets)"
  else
    bad "terraform fmt ($targets)"
    echo "$out" | head -20 | detail
  fi
}

# --------------------------------------------------------- ansible playbooks
check_ansible() {
  local dir=ansible inventory pb rel out
  local passed=0 failed=0 notresolved=0
  if ! command -v ansible-playbook >/dev/null 2>&1; then
    skipped "ansible syntax-check: ansible-playbook is not installed"
    return 0
  fi
  if [ ! -d "$dir/playbooks" ]; then
    skipped "ansible syntax-check: no $dir/playbooks"
    return 0
  fi
  inventory=localhost,
  if [ -f "$ROOT/$dir/inventories/local/hosts.yml" ]; then
    inventory=$ROOT/$dir/inventories/local/hosts.yml
  fi
  while IFS= read -r pb; do
    [ -n "$pb" ] || continue
    rel=${pb#"$dir/"}
    if out=$( cd "$ROOT/$dir" && ansible-playbook --syntax-check -i "$inventory" "$rel" 2>&1 ); then
      passed=$((passed + 1))
      continue
    fi
    case $out in
      *"couldn't resolve module/action"*|*"No module named 'ansible_collections"*)
        notresolved=$((notresolved + 1))
        ;;
      *)
        failed=$((failed + 1))
        echo "FAIL  ansible syntax-check: $rel"
        echo "$out" | head -25 | detail
        ;;
    esac
  done < <(find "$dir/playbooks" -maxdepth 1 -name '*.yml' ! -name '_*' 2>/dev/null | sort)

  if [ "$failed" -gt 0 ]; then
    FAILED=$((FAILED + 1))
  elif [ "$notresolved" -gt 0 ] && [ "$passed" -eq 0 ]; then
    skipped "ansible syntax-check: collections missing, run ansible-galaxy collection install -r $dir/requirements.yml"
  elif [ "$notresolved" -gt 0 ]; then
    ok "ansible syntax-check ($passed playbook(s), $notresolved skipped: collections missing)"
  else
    ok "ansible syntax-check ($passed playbook(s))"
  fi
}

# -------------------------------------------------------------------- yaml
find_yaml_python() {
  local cands cand ansible_py
  cands=${PYTHON:-}
  cands="$cands python3 python /usr/bin/python3"
  if command -v ansible-playbook >/dev/null 2>&1; then
    ansible_py=$(head -1 "$(command -v ansible-playbook)" | sed 's/^#!//' | awk '{print $1}')
    cands="$cands $ansible_py"
  fi
  for cand in $cands; do
    [ -n "$cand" ] || continue
    command -v "$cand" >/dev/null 2>&1 || continue
    if "$cand" -c 'import yaml' >/dev/null 2>&1; then
      echo "$cand"
      return 0
    fi
  done
  return 1
}

check_yaml() {
  local py prog out status
  if ! py=$(find_yaml_python); then
    skipped "yaml parse: no python interpreter with PyYAML"
    return 0
  fi
  prog=$WORK/yaml_check.py
  write_yaml_program "$prog"
  status=0
  if [ ${#FILES[@]} -gt 0 ]; then
    out=$("$py" "$prog" "$ROOT" "${FILES[@]}" 2>&1) || status=$?
  else
    out=$("$py" "$prog" "$ROOT" 2>&1) || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    ok "yaml parse ($(echo "$out" | sed -n 's/^OK //p' | tail -1))"
  else
    bad "yaml parse"
    echo "$out" | grep -v '^OK ' | head -40 | detail
  fi
}

write_yaml_program() {
  local target=$1
  cat > "$target" <<'PYTHON'
"""Parse every YAML file and report the ones that break."""

import os
import sys

import yaml


class TolerantLoader(yaml.SafeLoader):
    """SafeLoader that survives Ansible-only tags such as !vault."""


def _unknown_tag(loader, tag_suffix, node):
    return "<%s>" % tag_suffix


TolerantLoader.add_multi_constructor("!", _unknown_tag)

SKIP_DIRS = {
    ".git",
    ".terraform",
    ".venv",
    "__pycache__",
    "node_modules",
    "venv",
}
MAX_BYTES = 1048576


def collect(root, targets):
    if targets:
        return [
            os.path.join(root, name)
            for name in targets
            if name.endswith((".yml", ".yaml"))
            and os.path.isfile(os.path.join(root, name))
        ]
    found = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            if name.endswith((".yml", ".yaml")):
                found.append(os.path.join(dirpath, name))
    return found


def main():
    root = sys.argv[1]
    files = collect(root, sys.argv[2:])
    failures = 0
    for path in files:
        try:
            if os.path.getsize(path) > MAX_BYTES:
                continue
            with open(path, "rb") as handle:
                yaml.load(handle, Loader=TolerantLoader)
        except Exception as exc:
            message = str(exc).replace("\n", " ").strip()
            print("ERR %s: %s" % (os.path.relpath(path, root), message[:300]))
            failures += 1
    print("OK %d file(s)" % len(files))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
PYTHON
}

# ----------------------------------------------------------------- compose
check_compose() {
  local files f dir base out
  local compose=
  # A compose file by name first; otherwise any local YAML with a services key.
  files=$(find local -maxdepth 1 -type f \( -name 'compose.yml' -o -name 'compose.yaml' -o -name 'docker-compose.yml' -o -name 'docker-compose.yaml' \) 2>/dev/null | sort)
  if [ -z "$files" ]; then
    files=$(find local -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) -exec grep -l '^services:' {} + 2>/dev/null | sort)
  fi
  if [ -z "$files" ]; then
    skipped "docker compose config: no compose file in local/"
    return 0
  fi
  if docker compose version >/dev/null 2>&1; then
    compose="docker compose"
  elif command -v docker-compose >/dev/null 2>&1; then
    compose="docker-compose"
  else
    skipped "docker compose config: docker compose is not available"
    return 0
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    dir=$(dirname "$f")
    base=$(basename "$f")
    # shellcheck disable=SC2086
    if out=$( cd "$dir" && $compose -f "$base" config -q 2>&1 ); then
      ok "docker compose config ($f)"
    else
      bad "docker compose config ($f)"
      echo "$out" | head -20 | detail
    fi
  done <<EOF
$files
EOF
}

# ---------------------------------------------------------------- markdown
write_md_program() {
  local target=$1
  cat > "$target" <<'AWK'
BEGIN {
    fence = 0
    ticks = 0
}
/^[ \t]*(```|~~~)/ {
    fence = !fence
    next
}
!fence {
    ticks += gsub(/`/, "")
}
END {
    if (fence) {
        printf "UNCLOSED FENCE %s\n", file
    }
    if (ticks % 2 != 0) {
        printf "ODD BACKTICKS %s (%d)\n", file, ticks
    }
}
AWK
}

check_markdown() {
  local files f out total
  local prog=$WORK/mdcheck.awk
  files=$(find . -name '*.md' -not -path './.git/*' 2>/dev/null | sort)
  if [ -z "$files" ]; then
    skipped "markdown backticks: no *.md files"
    return 0
  fi
  write_md_program "$prog"
  out=$(echo "$files" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    awk -v file="$f" -f "$prog" "$f"
  done)
  total=$(echo "$files" | wc -l | tr -d ' ')
  if [ -z "$out" ]; then
    ok "markdown backticks ($total file(s))"
  else
    bad "markdown backticks ($total file(s))"
    echo "$out" | detail
  fi
}

# -------------------------------------------------------------------- main
if [ "$QUIET" = 0 ]; then
  echo "== check-repo: $ROOT =="
  if [ -n "$ONLY" ]; then
    echo "   only: $ONLY"
  fi
fi

if want fmt; then check_fmt; fi
if want ansible; then check_ansible; fi
if want yaml; then check_yaml; fi
if want compose; then check_compose; fi
if want markdown; then check_markdown; fi

echo
if [ "$FAILED" -gt 0 ]; then
  echo "== FAIL: $FAILED check(s) failed, $SKIPPED skipped =="
  exit 1
fi
echo "== OK: $SKIPPED check(s) skipped =="
exit 0
