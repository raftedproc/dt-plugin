#!/usr/bin/env bash
relogin() {
  local script=$1
  shift
  [ -z "${CDC_BENCH_LOGIN_DONE:-}" ] || return 0
  export CDC_BENCH_LOGIN_DONE=1
  case ${CDC_BENCH_LOGIN_SHELL:-auto} in
    none) return 0 ;;
    auto)
      [ "$(uname -s)" = Darwin ] || return 0
      [ -z "${AWS_ACCESS_KEY_ID:-}${AWS_PROFILE:-}" ] || return 0
      command -v zsh > /dev/null 2>&1 || return 0
      ;;
  esac
  local line
  line=$(printf '%q ' bash "$script" "$@")
  exec zsh -lic "exec $line"
}
