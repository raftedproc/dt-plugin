#!/usr/bin/env bash
# Recreate the containers and their data volumes from scratch.
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
"$DIR/down.sh" --volumes
"$DIR/up.sh" "$@"
