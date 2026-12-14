#!/usr/bin/env bash
# Stop the homelab stand. Volumes and images are kept unless asked otherwise.
#
# The stand identity is COMPOSE_PROJECT_NAME (default cdc-bench), the same name
# up.sh uses; it decides which containers and volumes are touched. down.sh
# refuses to act on a project that was created from another clone unless
# --force is given (see local/README.md for two clones on one daemon).
set -euo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STAND_DIR=$DIR
DOCKER_CONTEXT=$(printenv DOCKER_CONTEXT 2>/dev/null || true)
VOLUMES=0
PURGE=0
FORCE=0

usage() {
  cat <<'EOF'
Usage: local/down.sh [--volumes | --purge] [--force] [--context NAME]

  Stops the stand of the current compose project (COMPOSE_PROJECT_NAME,
  default cdc-bench). Data volumes are kept unless --volumes is given, images
  are kept unless --purge is given.

  --volumes   Also remove the data volumes: the bench data is lost.
  --purge     Remove the data volumes and the local images (implies --volumes).
  --force     Act on a compose project that was created from another clone.
              Without it down.sh refuses, so a stray call cannot stop or wipe
              somebody else's stand.
  --context NAME
              Use a Docker context, for example the homelab daemon.
  -h, --help  Show this help.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --volumes) VOLUMES=1 ;;
    --purge) VOLUMES=1; PURGE=1 ;;
    --force) FORCE=1 ;;
    --context)
      shift
      if [ -z "${1:-}" ]; then echo '--context needs a name' >&2; exit 2; fi
      DOCKER_CONTEXT=$1
      ;;
    --context=*)
      DOCKER_CONTEXT=${1#--context=}
      if [ -z "$DOCKER_CONTEXT" ]; then echo '--context needs a name' >&2; exit 2; fi
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
if [ -n "$DOCKER_CONTEXT" ]; then
  export DOCKER_CONTEXT
fi

cd "$DIR"
# shellcheck source=lib.sh
. "$DIR/lib.sh"
stand_trap_install

PROJECT=$(stand_project_name)
COMPOSE_PROJECT_NAME=$PROJECT
export COMPOSE_PROJECT_NAME
stand_lock "$PROJECT" down.sh
stand_assert_owner "$PROJECT" "$FORCE" "./local/down.sh"

dk() {
  if [ -n "$DOCKER_CONTEXT" ]; then
    docker --context "$DOCKER_CONTEXT" "$@"
  else
    docker "$@"
  fi
}
compose() {
  dk compose -f compose.yaml "$@"
}

if [ "$VOLUMES" -eq 1 ]; then
  echo "removing the containers and data volumes of project '$PROJECT'"
  compose down --volumes --remove-orphans
else
  compose down --remove-orphans
fi
if [ "$PURGE" -eq 1 ]; then
  dk image rm -f \
    cdc-bench/mariadb:13.2.1 \
    cdc-bench/mariadb:13.2.1-duckdb \
    cdc-bench/mariadb:13.2.1-pair \
    cdc-bench/mariadb-analytics:13.2.1 \
    cdc-bench/client:local 2>/dev/null || true
fi
echo 'local stand stopped'
