#!/usr/bin/env bash

ssh_reachable() {
  local tries=${BENCH_SSH_CONNECT_TRIES:-12} delay=${BENCH_SSH_CONNECT_DELAY:-5} n=0 last arg
  for arg in "$@"; do last=$arg; done
  until "$@" true < /dev/null > /dev/null 2>&1; do
    n=$((n + 1))
    if [ "$n" -ge "$tries" ]; then
      printf 'ssh: no connection after %s attempts: %s\n' "$n" "$last" >&2
      return 255
    fi
    sleep "$delay"
  done
}
