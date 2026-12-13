#!/usr/bin/env bash
# check_env.sh - can this host run the branching benchmark at all?
#
# Every check prints PASS, FAIL, WARN, SKIP or INFO and, on failure, a one-line
# hint with the command that fixes it. The script is read-only: it never mounts,
# formats or starts anything, and it can run without root (root-only checks then
# show SKIP instead of a false PASS).
#
# Exit codes: 0 every check passed or was skipped, 1 a check failed (or a
# warning with --strict), 2 usage error.

set -euo pipefail

PROG=${0##*/}
MDB_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/common.sh
. "$MDB_SCRIPT_DIR/lib/common.sh"

FS_SPEC=both
FS_LIST=()
SIZE_GIB=20
EXTRA_GIB=4
MIN_FREE_GIB=1
JSON=0
STRICT=0
REQUIRE_DOCKER=0
LUA_DIR=/usr/share/sysbench

FAILS=0
WARNS=0
PASSES=0
SKIPS=0
JSON_ITEMS=()

usage() {
  cat <<USAGE
Usage: $PROG [options]

Checks the host and the artifacts a branching run needs: kernel, root, loop
devices, btrfs-progs/xfsprogs, branchctl, MariaDB 13.2.1 binaries, sysbench,
python3, free space and a few collision risks. Read-only.

Options:
  --fs btrfs|xfs|both  filesystems to check (default: both)
  --size GiB           lab image size the space check must fit (default 20)
  --extra-gib N        outer image overhead over --size (default 4)
  --min-free-gib N     free space that must remain after the image (default 1)
  --root DIR           bench root (default $MDB_DEFAULT_ROOT)
  --server PATH        mariadbd (default /usr/sbin/mariadbd)
  --install-db PATH    mariadb-install-db (default /usr/bin/mariadb-install-db)
  --client PATH        mariadb client (default /usr/bin/mariadb)
  --branchctl PATH     branchctl binary (default: PATH or a sibling checkout)
  --mariadb-user NAME  service account (default mysql)
  --sysbench-lua-dir D directory with sysbench lua scripts (/usr/share/sysbench)
  --json               machine-readable output
  --strict             treat warnings as failures
  --require-docker     fail when docker is missing (needed only for image extraction)
  --verbose            log every probe
  -h, --help           this help

Exit codes: 0 ok, 1 failure, 2 usage error.
USAGE
}

while [ $# -gt 0 ]; do
  case $1 in
    --fs) shift; FS_SPEC=${1:-}; if [ -z "$FS_SPEC" ]; then mb_usage_error "--fs needs a value"; fi ;;
    --fs=*) FS_SPEC=${1#*=} ;;
    --size) shift; SIZE_GIB=${1:-} ;;
    --size=*) SIZE_GIB=${1#*=} ;;
    --extra-gib) shift; EXTRA_GIB=${1:-} ;;
    --extra-gib=*) EXTRA_GIB=${1#*=} ;;
    --min-free-gib) shift; MIN_FREE_GIB=${1:-} ;;
    --min-free-gib=*) MIN_FREE_GIB=${1#*=} ;;
    --root) shift; MDB_ROOT=${1:-} ;;
    --root=*) MDB_ROOT=${1#*=} ;;
    --server) shift; MDB_SERVER=${1:-} ;;
    --server=*) MDB_SERVER=${1#*=} ;;
    --install-db) shift; MDB_INSTALL_DB=${1:-} ;;
    --install-db=*) MDB_INSTALL_DB=${1#*=} ;;
    --client) shift; MDB_CLIENT=${1:-} ;;
    --client=*) MDB_CLIENT=${1#*=} ;;
    --branchctl) shift; MDB_BRANCHCTL=${1:-} ;;
    --branchctl=*) MDB_BRANCHCTL=${1#*=} ;;
    --mariadb-user) shift; MDB_USER=${1:-} ;;
    --mariadb-user=*) MDB_USER=${1#*=} ;;
    --sysbench-lua-dir) shift; LUA_DIR=${1:-} ;;
    --sysbench-lua-dir=*) LUA_DIR=${1#*=} ;;
    --json) JSON=1 ;;
    --strict) STRICT=1 ;;
    --require-docker) REQUIRE_DOCKER=1 ;;
    --verbose) MDB_VERBOSE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) mb_usage_error "unknown argument: $1" ;;
  esac
  shift
done

mb_require_choice "$FS_SPEC" "--fs" btrfs xfs both
case $FS_SPEC in
  btrfs) FS_LIST=(btrfs) ;;
  xfs) FS_LIST=(xfs) ;;
  *) FS_LIST=(btrfs xfs) ;;
esac

mb_require_uint "$SIZE_GIB" "--size"
mb_require_positive "$EXTRA_GIB" "--extra-gib"
mb_require_uint "$MIN_FREE_GIB" "--min-free-gib"
if [ "$MDB_VERBOSE" -eq 1 ]; then printf "verbose: logging every probe\n" >&2; fi

record() { # status name detail hint
  local status=$1 name=$2 detail=${3:-} hint=${4:-} safe_name safe_detail
  case $status in
    PASS) PASSES=$((PASSES + 1)) ;;
    FAIL) FAILS=$((FAILS + 1)) ;;
    WARN) WARNS=$((WARNS + 1)) ;;
    SKIP) SKIPS=$((SKIPS + 1)) ;;
    INFO) ;;
    *) mb_die "internal: unknown status $status" ;;
  esac
  if [ "$JSON" -eq 1 ]; then
    safe_name=$(printf "%s" "$name" | tr -d "\n" | tr '"' "'")
    safe_detail=$(printf "%s" "$detail" | tr -d "\n" | tr '"' "'")
    JSON_ITEMS+=("{\"status\":\"$status\",\"name\":\"$safe_name\",\"detail\":\"$safe_detail\"}")
  else
    printf "%-5s %-28s %s\n" "$status" "$name" "$detail"
    if [ -n "$hint" ] && { [ "$status" = FAIL ] || [ "$status" = WARN ]; }; then
      printf "      hint: %s\n" "$hint"
    fi
  fi
}

have() { command -v "$1" >/dev/null 2>&1; }

human_gib() { # bytes
  awk -v v="$1" 'BEGIN { printf "%.1f", v / 1073741824 }'
}

# ------------------------------------------------------------- platform

if [ "$(uname -s)" = Linux ]; then
  record PASS "kernel" "$(uname -r) $(uname -m)"
else
  record FAIL "kernel" "$(uname -s)" "branchctl needs Linux with loop devices and mounts; this harness cannot run here"
fi

if [ "$(id -u)" -eq 0 ]; then
  record PASS "root" "running as root"
else
  record WARN "root" "not root (uid $(id -u))" "run the scenario scripts with sudo; root-only checks below are SKIP"
fi

if have python3; then
  python_version=$(python3 -c "import sys; print('%d.%d' % sys.version_info[:2])")
  python_major=$(python3 -c "import sys; print(sys.version_info[0])")
  python_minor=$(python3 -c "import sys; print(sys.version_info[1])")
  if [ "$python_major" -eq 3 ] && [ "$python_minor" -ge 9 ]; then
    record PASS "python3" "$python_version"
  else
    record FAIL "python3" "$python_version" "the harness needs python 3.9 or newer"
  fi
else
  record FAIL "python3" "missing" "apt-get install python3"
fi

# ------------------------------------------------------------- commands

for tool in losetup findmnt blkid mount umount fallocate df du flock runuser stat awk cut head tr sed; do
  if have "$tool"; then
    record PASS "command $tool" "$(command -v "$tool")"
  else
    case $tool in
      losetup|findmnt|blkid|mount|umount|fallocate|flock|runuser)
        record FAIL "command $tool" "missing" "apt-get install util-linux" ;;
      *)
        record FAIL "command $tool" "missing" "install coreutils, awk, sed" ;;
    esac
  fi
done

for fs in ${FS_LIST[@]+"${FS_LIST[@]}"}; do
  case $fs in
    btrfs)
      if have mkfs.btrfs && have btrfs; then
        record PASS "btrfs-progs" "$(btrfs --version 2>/dev/null | head -n 1)"
      else
        record FAIL "btrfs-progs" "mkfs.btrfs or btrfs missing" "apt-get install btrfs-progs"
      fi
      ;;
    xfs)
      if have mkfs.xfs; then
        record PASS "xfsprogs" "$(mkfs.xfs -V 2>/dev/null | head -n 1)"
      else
        record FAIL "xfsprogs" "mkfs.xfs missing" "apt-get install xfsprogs"
      fi
      ;;
  esac
done

# --------------------------------------------------------------- modules

for fs in ${FS_LIST[@]+"${FS_LIST[@]}"}; do
  if [ -r /proc/filesystems ] && grep -qw "$fs" /proc/filesystems; then
    record PASS "kernel $fs" "listed in /proc/filesystems"
  elif [ -d "/lib/modules/$(uname -r)/kernel/fs/$fs" ]; then
    record WARN "kernel $fs" "module present but not loaded" "modprobe $fs"
  else
    record FAIL "kernel $fs" "not available in this kernel" "install a kernel with $fs support or load the module"
  fi
done

if [ -e /dev/loop-control ]; then
  record PASS "loop-control" "/dev/loop-control"
else
  record FAIL "loop-control" "missing" "the loop kernel module is probably not loaded: modprobe loop"
fi

if [ "$(id -u)" -eq 0 ]; then
  free_loop=$(losetup -f 2>/dev/null || true)
  if [ -n "$free_loop" ]; then
    record PASS "free loop device" "$free_loop"
  else
    record FAIL "free loop device" "none available" "losetup -a to see holders; branchctl needs one free loop device per mounted lab"
  fi
else
  record SKIP "free loop device" "needs root"
fi

# ---------------------------------------------------------------- space

outer_gib=$((SIZE_GIB + EXTRA_GIB))
needed_bytes=$(( (outer_gib + MIN_FREE_GIB) * 1024 * 1024 * 1024 ))
probe_dir=$MDB_ROOT
while [ ! -d "$probe_dir" ] && [ "$probe_dir" != "/" ]; do probe_dir=$(dirname "$probe_dir"); done
avail_bytes=$(df -P -k "$probe_dir" 2>/dev/null | awk "NR == 2 { print \$4 * 1024 }")
if [ -n "$avail_bytes" ] && [ "$avail_bytes" -ge "$needed_bytes" ]; then
  record PASS "free space" "$(human_gib "$avail_bytes") GiB on $probe_dir, need $(human_gib "$needed_bytes") GiB"
else
  record FAIL "free space" "$(human_gib "${avail_bytes:-0}") GiB on $probe_dir, need $(human_gib "$needed_bytes") GiB" \
    "reduce --size/--extra-gib or free space; the image is preallocated, so no sparse trick helps"
fi

# -------------------------------------------------------------- branchctl

branchctl_path=$MDB_BRANCHCTL
if [ -z "$branchctl_path" ]; then branchctl_path=$(command -v branchctl 2>/dev/null || true); fi
if [ -z "$branchctl_path" ]; then
  candidate="$MDB_REPO_ROOT/../mdb-branching/target/release/branchctl"
  if [ -x "$candidate" ]; then branchctl_path=$candidate; fi
fi
if [ -n "$branchctl_path" ] && [ -x "$branchctl_path" ]; then
  record PASS "branchctl" "$branchctl_path $("$branchctl_path" --version 2>/dev/null | head -n 1)"
else
  record FAIL "branchctl" "missing" "git clone the tool, cargo build --release --locked, pass --branchctl"
fi
if have cargo; then
  record PASS "cargo" "$(cargo --version 2>/dev/null | head -n 1)"
else
  record WARN "cargo" "missing (only needed to build branchctl)" "install rustup or copy the release binary"
fi

# --------------------------------------------------------------- mariadb

versions_rc=0
versions_output=$(python3 "$MDB_SCRIPT_DIR/measure.py" versions \
  --server "$MDB_SERVER" --install-db "$MDB_INSTALL_DB" --client "$MDB_CLIENT" 2>&1) \
  || versions_rc=$?
if [ "$versions_rc" -eq 0 ]; then
  version=$(printf "%s" "$versions_output" | awk "/^branchctl needs/ { print \$6 }")
  record PASS "mariadb binaries" "server and client ${version:-version ok}"
else
  record FAIL "mariadb binaries" "missing, untrusted or mismatched" \
    "install mariadb-server and mariadb-client 13.2.1 from archive.mariadb.org; branchctl needs root-owned binaries and equal server/client versions:"
  if [ "$JSON" -eq 0 ]; then printf "%s\n" "$versions_output" | sed "s/^/      /" >&2; fi
fi
if [ -n "$MDB_USER" ] && id -u "$MDB_USER" >/dev/null 2>&1; then
  record PASS "service user" "$MDB_USER (uid $(id -u "$MDB_USER"))"
else
  record FAIL "service user" "no such user: $MDB_USER" "useradd --system --shell /usr/sbin/nologin $MDB_USER"
fi

# -------------------------------------------------------------- sysbench

if have sysbench; then
  record PASS "sysbench" "$(sysbench --version 2>/dev/null | head -n 1)"
else
  record FAIL "sysbench" "missing" "apt-get install sysbench"
fi
lua="$LUA_DIR/oltp_write_only.lua"
if [ -f "$lua" ]; then
  record PASS "sysbench lua" "$lua"
else
  record FAIL "sysbench lua" "missing: $lua" "apt-get install sysbench, or pass --sysbench-lua-dir"
fi

# ---------------------------------------------------------------- docker

if have docker && docker info >/dev/null 2>&1; then
  record PASS "docker" "$(docker version --format "{{.Server.Version}}" 2>/dev/null || echo daemon reachable)"
else
  if [ "$REQUIRE_DOCKER" -eq 1 ]; then
    record FAIL "docker" "missing or daemon unreachable" "only needed to extract the MariaDB binaries from the existing image"
  else
    record SKIP "docker" "not needed to run the bench"
  fi
fi

# ------------------------------------------------------------- collisions

if pgrep -x sysbench >/dev/null 2>&1; then
  record WARN "running sysbench" "another sysbench is active" "wait for it to finish; two runs on one host distort each other"
else
  record PASS "running sysbench" "none"
fi

if have findmnt && [ -d "$MDB_ROOT/mnt" ]; then
  while IFS= read -r mountpoint; do
    if [ -n "$mountpoint" ]; then
      record WARN "mounted image" "$mountpoint is mounted" "umount it before prepare_fs.sh --force-remove, or use it with --no-prepare"
    fi
  done < <(findmnt -rn -o TARGET | grep "^$MDB_ROOT/mnt/" || true)
else
  record INFO "mounted image" "no $MDB_ROOT/mnt yet"
fi

lab_found=
if [ -d "$MDB_ROOT/mnt" ]; then
  lab_found=$(find "$MDB_ROOT/mnt" -maxdepth 2 -name lab -type d -print -quit 2>/dev/null || true)
fi
if [ -n "$lab_found" ]; then
  record WARN "existing lab" "a branchctl lab exists under $MDB_ROOT/mnt" "inspect it, then remove with prepare_fs.sh --force-remove --drop-lab"
else
  record INFO "existing lab" "none"
fi

if [ -f "$MDB_ROOT/state/fs.env" ]; then
  record INFO "prepared fs" "$MDB_ROOT/state/fs.env exists (prepare_fs.sh --check verifies it)"
else
  record INFO "prepared fs" "nothing prepared yet"
fi

# -------------------------------------------------------------- host info

record INFO "cpu" "$(nproc 2>/dev/null || echo ?) threads, load $(cut -d " " -f1-3 /proc/loadavg 2>/dev/null || echo ?)"
record INFO "memory" "$(awk "/MemTotal/ { printf \"%.1f GiB\", \$2 / 1048576 }" /proc/meminfo 2>/dev/null || echo ?)"

# ----------------------------------------------------------------- report

if [ "$JSON" -eq 1 ]; then
  json_body=
  for item in ${JSON_ITEMS[@]+"${JSON_ITEMS[@]}"}; do
    json_body="$json_body$item,"
  done
  json_body=${json_body%,}
  printf "{\"fails\":%s,\"warns\":%s,\"passes\":%s,\"skips\":%s,\"checks\":[%s]}\n" \
    "$FAILS" "$WARNS" "$PASSES" "$SKIPS" "$json_body"
else
  printf "\nsummary: %s passed, %s failed, %s warning(s), %s skipped\n" \
    "$PASSES" "$FAILS" "$WARNS" "$SKIPS"
fi

if [ "$FAILS" -gt 0 ]; then exit 1; fi
if [ "$STRICT" -eq 1 ] && [ "$WARNS" -gt 0 ]; then exit 1; fi
exit 0