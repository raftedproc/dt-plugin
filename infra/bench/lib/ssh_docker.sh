#!/usr/bin/env bash
set -u

die() { printf 'ssh_docker: %s\n' "$*" >&2; exit 2; }

. "$(dirname "${BASH_SOURCE[0]}")/ssh_wait.sh"

target_for() {
  local name var
  name=$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')
  var="BENCH_SSH_HOST_$name"
  eval "printf '%s' \"\${$var:-}\""
}

ssh_base() {
  local ctl=${BENCH_SSH_CONTROL_DIR:-/tmp/cdcb-$(id -u)}
  mkdir -p "$ctl" && chmod 700 "$ctl"
  SSH=(${BENCH_SSH_BIN:-ssh} -o BatchMode=yes -o StrictHostKeyChecking=accept-new
    -o ServerAliveInterval=30 -o ConnectTimeout=15
    -o ControlMaster=auto -o "ControlPath=${ctl%/}/%C" -o ControlPersist=300)
  if [ -n "${BENCH_SSH_KNOWN_HOSTS:-}" ]; then SSH+=(-o "UserKnownHostsFile=$BENCH_SSH_KNOWN_HOSTS"); fi
  if [ -n "${BENCH_SSH_KEY:-}" ]; then SSH+=(-i "$BENCH_SSH_KEY"); fi
  if [ -n "${BENCH_SSH_OPTS:-}" ]; then
    # shellcheck disable=SC2206
    SSH+=($BENCH_SSH_OPTS)
  fi
}

service_of() {
  case $1 in
    "${BENCH_SOURCE_CONTAINER:-source}" | "${BENCH_REPLICA_CONTAINER:-replica}") echo mariadb ;;
    "${BENCH_PROXYSQL_CONTAINER:-proxysql}") echo proxysql ;;
    *) echo "" ;;
  esac
}

needs_root() {
  case $1 in
    "${BENCH_SOURCE_CONTAINER:-source}" | "${BENCH_REPLICA_CONTAINER:-replica}") return 0 ;;
  esac
  return 1
}

cmd=${1:-}
[ $# -gt 0 ] && shift
ssh_base

case $cmd in
  exec)
    stdin=0
    envs=()
    while [ $# -gt 0 ]; do
      case $1 in
        -i) stdin=1; shift ;;
        -t | -it) shift ;;
        -e) envs+=("$2"); shift 2 ;;
        -e?*) envs+=("${1#-e}"); shift ;;
        -*) die "unsupported exec option: $1" ;;
        *) break ;;
      esac
    done
    [ $# -ge 2 ] || die "exec needs a target and a command"
    name=$1
    shift
    host=$(target_for "$name")
    [ -n "$host" ] || die "no ssh target for '$name' (set BENCH_SSH_HOST_$(printf '%s' "$name" | tr 'a-z-' 'A-Z_'))"
    remote=
    if needs_root "$name"; then remote="sudo -n "; fi
    names=
    values=()
    for v in ${envs[@]+"${envs[@]}"}; do
      case $v in
        *[!A-Za-z0-9_]* | [0-9]* | '') die "bad environment variable name: $v" ;;
      esac
      val=${!v:-}
      case $val in
        *$'\n'*) die "value of $v contains a newline" ;;
      esac
      names="$names $v"
      values+=("$val")
    done
    inner='exec "$@"'
    for v in $names; do
      inner="IFS= read -r __cdcb_v && export $v=\"\$__cdcb_v\" && unset __cdcb_v && $inner"
    done
    remote="${remote}sh -c $(printf '%q' "$inner") sh"
    for a in "$@"; do remote="$remote $(printf '%q' "$a")"; done
    ssh_reachable "${SSH[@]}" "$host" || exit 255
    if [ ${#values[@]} -eq 0 ] && [ "$stdin" -eq 0 ]; then
      exec "${SSH[@]}" -n "$host" "$remote"
    fi
    {
      for val in ${values[@]+"${values[@]}"}; do printf '%s\n' "$val"; done
      if [ "$stdin" -eq 1 ]; then cat; fi
    } | "${SSH[@]}" "$host" "$remote"
    rc=${PIPESTATUS[1]}
    exit "$rc"
    ;;
  cp)
    [ $# -eq 2 ] || die "cp needs a source and a target"
    src=$1
    dst=$2
    case $dst in
      *:*) ;;
      *) die "only host copies into a target are supported: $dst" ;;
    esac
    name=${dst%%:*}
    path=${dst#*:}
    host=$(target_for "$name")
    [ -n "$host" ] || die "no ssh target for '$name'"
    case $src in
      */.) src=${src%/.} ;;
    esac
    [ -d "$src" ] || die "source is not a directory: $src"
    ssh_reachable "${SSH[@]}" "$host" || exit 255
    COPYFILE_DISABLE=1 tar -C "$src" -cf - . |
      "${SSH[@]}" "$host" "mkdir -p $(printf '%q' "$path") && tar -C $(printf '%q' "$path") -xf -"
    ;;
  inspect)
    fmt=
    while [ $# -gt 1 ]; do
      case $1 in
        -f | --format) fmt=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    name=${1:-}
    host=$(target_for "$name")
    [ -n "$host" ] || exit 1
    case $fmt in
      '{{.State.Running}}')
        svc=$(service_of "$name")
        if [ -n "$svc" ]; then probe="systemctl is-active --quiet $svc"; else probe=true; fi
        ssh_reachable "${SSH[@]}" "$host" || { echo "ssh_docker: ssh to $name failed" >&2; echo false; exit 1; }
        out=$("${SSH[@]}" -n "$host" "$probe" 2>&1) && rc=0 || rc=$?
        if [ "$rc" -eq 0 ]; then echo true; else
          if [ "$rc" -eq 255 ]; then printf 'ssh_docker: ssh to %s failed: %s\n' "$name" "$out" >&2; fi
          echo false; exit 1
        fi
        ;;
      '{{.Config.Image}}') printf 'ssh:%s\n' "$host" ;;
      '{{.Image}}') "${SSH[@]}" -n "$host" 'cat /etc/os-release | sed -n "s/^PRETTY_NAME=//p"; uname -m' 2>/dev/null | tr -d '"\n' ; echo ;;
      '{{.HostConfig.NanoCpus}}') echo 0 ;;
      *) echo unknown ;;
    esac
    ;;
  version)
    echo ssh
    ;;
  *)
    die "unsupported command: $cmd"
    ;;
esac
