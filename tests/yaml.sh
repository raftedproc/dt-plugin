#!/usr/bin/env bash
# YAML syntax check for every *.yml / *.yaml file in the repository.
#
# Parses each file with python3 + PyYAML (yaml.safe_load). Multi-document
# files fall back to yaml.safe_load_all. .git, .terraform, node_modules and
# virtualenv directories are ignored.
set -uo pipefail

SMOKE_SUITE=yaml
# shellcheck source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"

banner "yaml: YAML syntax (yaml.safe_load)"

work=$(make_tmpdir) || {
  report FAIL yaml:tmp "cannot create a temporary directory"
  finish
  exit $?
}
cleanup() { rm -rf "$work"; }
trap cleanup EXIT INT TERM

# PyYAML is not installed for every interpreter and some PATH entries are
# shims (pyenv/uv) without it, so probe every resolved python3 binary.
pick_python() {
  local name path
  for name in ${SMOKE_PYTHON:-} python3 python3.14 python3.13 python3.12 python3.11 python3.10 python; do
    [ -n "$name" ] || continue
    if [ -x "$name" ]; then
      if "$name" -c 'import yaml' >/dev/null 2>&1; then
        printf '%s' "$name"
        return 0
      fi
      continue
    fi
    for path in $(which -a "$name" 2>/dev/null | awk '!seen[$0]++'); do
      if [ -x "$path" ] && "$path" -c 'import yaml' >/dev/null 2>&1; then
        printf '%s' "$path"
        return 0
      fi
    done
  done
  return 1
}

py=$(pick_python) || {
  report SKIP yaml:python "no python interpreter with PyYAML (pip install pyyaml)"
  finish
  exit $?
}

find "$SMOKE_ROOT" \
  \( -type d \( -name .git -o -name .terraform -o -name node_modules -o -name __pycache__ -o -name .venv -o -name venv \) -prune \) \
  -o -type f \( -name '*.yml' -o -name '*.yaml' \) -print \
  > "$work/files.txt" 2>/dev/null

if [ ! -s "$work/files.txt" ]; then
  report SKIP yaml:files "no *.yml/*.yaml files found"
  finish
  exit $?
fi

# Prints one OK/FAIL row per file; the shell groups the OK rows by top-level
# directory so the table stays readable.
PYPROG='
import os
import sys
import yaml

root = sys.argv[1]
for raw in sys.stdin.read().splitlines():
    path = raw.strip()
    if not path:
        continue
    rel = os.path.relpath(path, root)
    group = rel.split(os.sep)[0] if os.sep in rel else "."
    try:
        with open(path, "r", encoding="utf-8") as fh:
            try:
                yaml.safe_load(fh)
            except yaml.composer.ComposerError:
                fh.seek(0)
                list(yaml.safe_load_all(fh))
    except Exception as exc:
        print("FAIL\t%s\t%s" % (rel, " ".join(str(exc).split())[:180]))
    else:
        print("OK\t%s\t%s" % (group, rel))
'

out=$work/yaml.out
err=$work/yaml.err
"$py" -c "$PYPROG" "$SMOKE_ROOT" < "$work/files.txt" > "$out" 2> "$err"
py_rc=$?

groups=$work/groups.txt
: > "$groups"
while IFS=$'\t' read -r kind a b; do
  case "$kind" in
    OK) printf '%s\n' "$a" >> "$groups" ;;
    FAIL) report FAIL yaml:parse "$a: $b" ;;
  esac
done < "$out"

if [ "$py_rc" -ne 0 ]; then
  report FAIL yaml:parser "python exited $py_rc: $(error_line "$err")"
  show_log "$err"
fi

if [ -s "$groups" ]; then
  sort "$groups" | uniq -c > "$work/counts.txt"
  while read -r count group; do
    [ "$group" = "." ] && group=root
    report PASS "yaml:$group" "$count files parsed"
  done < "$work/counts.txt"
fi

finish
exit $?
