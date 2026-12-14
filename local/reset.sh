#!/usr/bin/env bash
# Recreate the containers and their data volumes from scratch.
#
# The arguments are forwarded to up.sh; --context is additionally passed to
# down.sh, so a reset against a remote daemon removes the volumes on that same
# daemon instead of wiping the local one and then starting the remote stand.
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOF'
Usage: local/reset.sh [--pair | --analytics] [--no-build] [--reset-stats]
                      [--context NAME]

  Drops the containers and their data volumes (down.sh --volumes) and starts
  the stand again (up.sh) with the same flags. --context is passed to both
  steps, so the volumes of the selected daemon are the ones removed.

  -h, --help    Show this help.
EOF
}

CONTEXT=''
ARGS=''
while [ $# -gt 0 ]; do
  case "$1" in
    --context)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo '--context needs a name' >&2
        exit 2
      fi
      CONTEXT=$2
      ARGS="$ARGS --context $2"
      shift
      ;;
    --context=*)
      CONTEXT=${1#--context=}
      if [ -z "$CONTEXT" ]; then
        echo '--context needs a name' >&2
        exit 2
      fi
      ARGS="$ARGS --context $CONTEXT"
      ;;
    --pair|--analytics|--engine-only|--no-build|--reset-stats)
      ARGS="$ARGS $1"
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if [ -n "$CONTEXT" ]; then
  "$DIR/down.sh" --volumes --context "$CONTEXT"
else
  "$DIR/down.sh" --volumes
fi
# The flags are a fixed set without spaces, built by the loop above.
# shellcheck disable=SC2086
"$DIR/up.sh" $ARGS
