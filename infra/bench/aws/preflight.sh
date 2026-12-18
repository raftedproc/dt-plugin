#!/usr/bin/env bash
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)

SHAPE=
ARCH=
PLACEMENT=
FAILS=0
WARNS=0

usage() {
  cat <<'USAGE'
Usage: bench/aws/preflight.sh [--shape arm-article|fast-x86|one-node|build|demo] [--placement source|dedicated|client]

Checks the control machine and the repository before terraform apply.
It makes no AWS API calls and does not read any credential file.
USAGE
}

while [ $# -gt 0 ]; do
  case $1 in
    --shape) SHAPE=${2:-}; shift 2 ;;
    --placement) PLACEMENT=${2:-}; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
warn() { printf 'WARN  %s\n' "$*"; WARNS=$((WARNS + 1)); }

have() { command -v "$1" >/dev/null 2>&1; }

version_ge() {
  local a=$1 b=$2 i x y
  for i in 1 2 3; do
    x=$(printf '%s' "$a" | cut -d. -f"$i" | tr -dc '0-9')
    y=$(printf '%s' "$b" | cut -d. -f"$i" | tr -dc '0-9')
    x=${x:-0}
    y=${y:-0}
    if [ "$x" -gt "$y" ]; then return 0; fi
    if [ "$x" -lt "$y" ]; then return 1; fi
  done
  return 0
}

sha256_of() {
  if have sha256sum; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

case $SHAPE in
  arm-article | demo) ARCH=arm64 ;;
  fast-x86 | build | one-node) ARCH=amd64 ;;
  '') ;;
  *) usage >&2; exit 2 ;;
esac

echo "== control machine"
if have terraform; then
  tfv=$(terraform version 2>/dev/null | sed -n '1s/^Terraform v//p')
  if version_ge "${tfv:-0}" 1.9.0; then pass "terraform $tfv"; else fail "terraform $tfv is older than 1.9.0 (every env declares required_version >= 1.9.0)"; fi
  if version_ge "${tfv:-0}" 1.7.0; then pass "terraform can run mock-provider tests (make test)"; else warn "terraform older than 1.7: make test is unavailable"; fi
else
  fail "terraform is not installed"
fi

if have ansible-playbook; then
  av=$(ansible --version 2>/dev/null | sed -n '1s/.*core \([0-9.]*\).*/\1/p')
  if version_ge "${av:-0}" 2.16.0; then pass "ansible-core $av"; else fail "ansible-core ${av:-unknown} is older than 2.16"; fi
else
  fail "ansible-playbook is not installed (pipx install ansible-core)"
fi

if have ansible-galaxy; then
  colls=$(ansible-galaxy collection list 2>/dev/null)
  for c in ansible.posix community.docker community.general community.mysql ansible.mysql; do
    if printf '%s\n' "$colls" | grep -q "^${c}[[:space:]]"; then pass "collection $c"; else fail "collection $c is missing: ansible-galaxy collection install -r ansible/requirements.yml"; fi
  done
fi

for t in ssh tar python3 grep awk curl; do
  if have "$t"; then pass "$t"; else fail "$t is not installed"; fi
done
if have aws; then pass "aws cli: $(aws --version 2>&1 | cut -d' ' -f1)"; else warn "aws cli is missing: only needed for the instance list and sts check"; fi
if have python3; then
  if python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)'; then pass "python3 >= 3.8"; else fail "python3 older than 3.8"; fi
fi

echo "== repository"
for f in terraform/Makefile ansible/inventory/from_terraform.py ansible/playbooks/site.yml ansible/secrets.example.yml; do
  if [ -f "$ROOT/$f" ]; then pass "$f"; else fail "$f is missing"; fi
done

secrets=$ROOT/ansible/secrets.yml
if [ -f "$secrets" ]; then
  mode=$(stat -c %a "$secrets" 2>/dev/null || stat -f %Lp "$secrets" 2>/dev/null)
  if [ "$mode" = 600 ]; then pass "ansible/secrets.yml mode 600"; else fail "ansible/secrets.yml has mode $mode, chmod 600"; fi
  bad=$(grep -E '^(bench_password|cdc_password|monitor_password|proxy_admin_password):.*REPLACE_ME' "$secrets" || true)
  if [ -n "$bad" ]; then fail "ansible/secrets.yml still has REPLACE_ME in a required key (demo_password and grafana_admin_password are not needed here)"; else pass "required secrets have no placeholders"; fi
  for k in bench_password cdc_password monitor_password proxy_admin_password; do
    grep -Eq "^$k:" "$secrets" || fail "ansible/secrets.yml has no $k"
  done
else
  fail "ansible/secrets.yml is missing: cp ansible/secrets.example.yml ansible/secrets.yml, fill in, chmod 600"
fi

if [ -n "$SHAPE" ]; then
  echo "== shape $SHAPE"
  envdir=$ROOT/terraform/envs/$SHAPE
  if [ -d "$envdir" ]; then pass "terraform/envs/$SHAPE"; else fail "terraform/envs/$SHAPE does not exist"; fi
  tfvar_files=$(ls "$envdir"/terraform.tfvars "$envdir"/*.auto.tfvars 2>/dev/null | tr '\n' ' ')
  if [ -n "${TF_VAR_ssh_cidrs:-}" ]; then
    cidrs=$TF_VAR_ssh_cidrs
  else
    # shellcheck disable=SC2086
    cidrs=$(cat $tfvar_files 2>/dev/null | grep -E '^[[:space:]]*ssh_cidrs[[:space:]]*=' || true)
  fi
  if [ -z "$cidrs" ]; then
    fail "ssh_cidrs is not set (TF_VAR_ssh_cidrs or $envdir/local.auto.tfvars)"
  elif printf '%s' "$cidrs" | grep -Eq '/0([^0-9]|$)'; then
    fail "ssh_cidrs contains a /0 block: SSH must not be open to the world"
  else
    pass "ssh_cidrs is set"
  fi
  # shellcheck disable=SC2086
  if [ -n "${TF_VAR_key_name:-}" ] || cat $tfvar_files 2>/dev/null | grep -Eq '^[[:space:]]*key_name[[:space:]]*='; then pass "key_name is set"; else fail "key_name is not set (TF_VAR_key_name or local.auto.tfvars)"; fi
  if [ -n "${BENCH_SSH_KEY:-}" ]; then
    if [ -r "$BENCH_SSH_KEY" ]; then pass "BENCH_SSH_KEY is readable"; else fail "BENCH_SSH_KEY=$BENCH_SSH_KEY is not readable"; fi
  else
    warn "BENCH_SSH_KEY is not set: ssh and ansible rely on the agent or ~/.ssh/config"
  fi
  if [ -f "$ROOT/local/artifacts/aws/$(sed -n 's/^cluster *= *"\(.*\)"/\1/p' "$envdir/terraform.tfvars")/stand.env" ]; then
    warn "a stand state file already exists for this shape: this is a re-run of up, or a stand is still alive"
  fi

  if [ "$SHAPE" = arm-article ] || [ "$SHAPE" = fast-x86 ]; then
    case $PLACEMENT in
      '' | source | dedicated | client) pass "placement ${PLACEMENT:-client (default)}" ;;
      *) fail "unknown placement $PLACEMENT" ;;
    esac
    if [ "$PLACEMENT" = dedicated ]; then
      pass "dedicated placement: run terraform with enable_proxy=true"
    fi
  fi

  if [ "$SHAPE" != build ]; then
    echo "== engine and CDC pair ($ARCH)"
    pair=$ROOT/local/artifacts/pair/$ARCH
    ok=1
    for f in ha_duckdb.so duckdb_cdc.so SHA256SUMS BUILD_INFO; do
      if [ -f "$pair/$f" ]; then pass "$f"; else fail "$pair/$f is missing"; ok=0; fi
    done
    if [ "$ok" -eq 1 ]; then
      for f in ha_duckdb.so duckdb_cdc.so; do
        want=$(awk -v n="$f" '{p=$2; sub(/^\*/, "", p); if (p == n) print $1}' "$pair/SHA256SUMS")
        got=$(sha256_of "$pair/$f")
        if [ -z "$want" ]; then fail "SHA256SUMS has no entry for $f"; elif [ "$want" = "$got" ]; then pass "sha256 of $f matches SHA256SUMS"; else fail "sha256 of $f differs from SHA256SUMS"; fi
        if grep -a -q -F '2.0.1-3;duckdb-api=10' "$pair/$f"; then pass "$f carries 2.0.1-3;duckdb-api=10"; else fail "$f does not carry 2.0.1-3;duckdb-api=10"; fi
        ssl=$(grep -a -o 'libssl\.so\.[0-9]*' "$pair/$f" | sort -u | tr '\n' ' ')
        case $ssl in
          '' | 'libssl.so.3 ') pass "$f links no libssl other than libssl.so.3 (Ubuntu 24.04)" ;;
          *) fail "$f references $ssl: Ubuntu 24.04 ships libssl.so.3 only, build the pair on 24.04" ;;
        esac
        machine=$(od -An -t x1 -j 18 -N 2 "$pair/$f" | tr -d ' \n')
        case $ARCH:$machine in
          amd64:3e00 | arm64:b700) pass "$f is built for $ARCH" ;;
          *) fail "$f ELF machine $machine does not match $ARCH" ;;
        esac
      done
    fi
  fi
fi

printf '\n%d failed, %d warnings\n' "$FAILS" "$WARNS"
if [ "$FAILS" -gt 0 ]; then exit 1; fi
