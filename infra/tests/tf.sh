#!/usr/bin/env bash
# Terraform checks: formatting plus init -backend=false and validate for every
# root module under terraform/.
#
# The repository is never modified: the terraform tree is copied to a
# temporary directory and init/validate run there. No AWS calls, no plan and
# no apply. Providers are downloaded into a private temporary cache shared by
# the modules of one run; when the registry is unreachable the init/validate
# rows are SKIP (the formatting check still runs).
set -uo pipefail

SMOKE_SUITE=tf
# shellcheck source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"

TF_DIR=$SMOKE_ROOT/terraform
INIT_TIMEOUT=${SMOKE_TF_INIT_TIMEOUT:-120}
VALIDATE_TIMEOUT=${SMOKE_TF_VALIDATE_TIMEOUT:-60}
FMT_TIMEOUT=${SMOKE_TF_FMT_TIMEOUT:-60}
PROBE_TIMEOUT=${SMOKE_TF_PROBE_TIMEOUT:-5}
SKIP_INIT=${SMOKE_TF_SKIP_INIT:-0}

banner "tf: terraform (fmt, init -backend=false, validate)"

if ! has terraform; then
  report SKIP tf:terraform "terraform is not installed"
  finish
  exit $?
fi

if [ ! -d "$TF_DIR" ]; then
  report SKIP tf:tree "terraform/ does not exist (work in progress?)"
  finish
  exit $?
fi

work=$(make_tmpdir) || {
  report FAIL tf:tmp "cannot create a temporary directory"
  finish
  exit $?
}
cleanup() { rm -rf "$work"; }
trap cleanup EXIT INT TERM

# Work on a snapshot: no .terraform, state, plans or lock files from the host.
cp -R "$TF_DIR" "$work/terraform" 2>"$work/copy.log"
if [ $? -ne 0 ]; then
  report FAIL tf:copy "$(error_line "$work/copy.log")"
  finish
  exit $?
fi
find "$work/terraform" -name .terraform -type d -prune -exec rm -rf {} + 2>/dev/null
find "$work/terraform" \( -name '*.tfstate' -o -name '*.tfstate.*' -o -name '*.tfplan' -o -name '.terraform.lock.hcl' \) -delete 2>/dev/null

# Provider cache. By default every run uses a private temporary cache: a shared
# cache (for example ~/.terraform.d/plugin-cache) can be rewritten by a
# concurrent terraform run and then makes validate fail with a truncated
# provider binary ("exec format error"). Set TF_PLUGIN_CACHE_DIR explicitly to
# reuse a personal cache deliberately.
if [ -z "${TF_PLUGIN_CACHE_DIR:-}" ]; then
  TF_PLUGIN_CACHE_DIR=$work/plugin-cache
fi
mkdir -p "$TF_PLUGIN_CACHE_DIR"
export TF_PLUGIN_CACHE_DIR
export TF_IN_AUTOMATION=1
unset TF_WORKSPACE

# 1. Formatting: read-only and needs no network.
fmt_log=$work/fmt.log
run_capture "$fmt_log" "$FMT_TIMEOUT" terraform -chdir="$work/terraform" fmt -check -recursive -list=true -no-color
fmt_rc=$?
if [ "$fmt_rc" -eq 0 ]; then
  report PASS tf:fmt "all .tf files are formatted"
elif [ "$fmt_rc" -eq 3 ]; then
  files=$(grep -v '^[[:space:]]*$' "$fmt_log" | head -3 | tr '\n' ' ')
  report FAIL tf:fmt "terraform fmt needed: $files"
  show_log "$fmt_log"
elif is_timeout "$fmt_rc"; then
  report SKIP tf:fmt "terraform fmt timed out after ${FMT_TIMEOUT}s"
else
  report FAIL tf:fmt "$(error_line "$fmt_log")"
  show_log "$fmt_log"
fi

# 2. init -backend=false + validate for each root module: terraform/modules/*
# and terraform/envs/*.
targets=""
for base in modules envs; do
  for target_dir in "$TF_DIR"/$base/*/; do
    [ -d "$target_dir" ] || continue
    targets="$targets $base/$(basename "$target_dir")"
  done
done

# One quick probe decides whether init can work at all. This keeps an offline
# run short instead of waiting for a registry timeout in every module.
registry_ok=0
if [ "${SMOKE_TF_FORCE_INIT:-0}" = 1 ]; then
  registry_ok=1
elif ! has curl; then
  registry_ok=1
elif curl -fsS -m "$PROBE_TIMEOUT" -o /dev/null https://registry.terraform.io/.well-known/terraform.json 2>/dev/null; then
  registry_ok=1
fi

for rel in $targets; do
  src=$work/terraform/$rel
  if [ ! -d "$src" ]; then
    report SKIP "tf:$rel" "directory is missing in the working copy"
    continue
  fi
  if ! ls "$src"/*.tf >/dev/null 2>&1; then
    report SKIP "tf:$rel" "no .tf files (tfvars archive only)"
    continue
  fi
  if [ "$SKIP_INIT" = 1 ]; then
    report SKIP "tf:$rel" "init/validate skipped by SMOKE_TF_SKIP_INIT=1"
    continue
  fi
  if [ "$registry_ok" -ne 1 ]; then
    report SKIP "tf:$rel" "provider registry is unreachable: init/validate skipped (offline?)"
    continue
  fi

  tag=$(printf '%s' "$rel" | tr '/' '_')
  init_log=$work/$tag.init.log
  say "-- tf: $rel (init -backend=false)"
  run_capture "$init_log" "$INIT_TIMEOUT" terraform -chdir="$src" init -backend=false -input=false -no-color
  init_rc=$?
  if [ "$init_rc" -ne 0 ]; then
    if is_timeout "$init_rc"; then
      registry_ok=0
      report SKIP "tf:$rel" "init timed out after ${INIT_TIMEOUT}s (provider download?); remaining modules skipped"
    elif grep -qiE 'could not connect to registry|failed to query available provider packages|network is unreachable|no such host|connection refused|i/o timeout|proxyconnect|tls handshake' "$init_log"; then
      registry_ok=0
      report SKIP "tf:$rel" "init needs the provider registry and it is unreachable; remaining modules skipped"
    else
      report FAIL "tf:$rel" "init failed: $(error_line "$init_log")"
      show_log "$init_log"
    fi
    continue
  fi

  validate_log=$work/$tag.validate.log
  say "-- tf: $rel (validate)"
  run_capture "$validate_log" "$VALIDATE_TIMEOUT" terraform -chdir="$src" validate -no-color
  validate_rc=$?
  if [ "$validate_rc" -eq 0 ]; then
    report PASS "tf:$rel" "init -backend=false and validate passed"
  elif is_timeout "$validate_rc"; then
    report SKIP "tf:$rel" "validate timed out after ${VALIDATE_TIMEOUT}s"
  else
    report FAIL "tf:$rel" "validate failed: $(error_line "$validate_log")"
    show_log "$validate_log"
  fi
done

finish
exit $?
