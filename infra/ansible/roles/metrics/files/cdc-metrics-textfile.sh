#!/usr/bin/env bash
set -eu
out=${TEXTFILE_DIR:?}/cdc_files.prom
while :; do
  tmp=$out.$$
  {
    for f in ${DUCKDB_FILES:-}; do
      printf 'cdc_file_bytes{path="%s"} %s\n' "$f" "$(stat -c %s "$f" 2>/dev/null || echo 0)"
    done
    if [ -d "${SPOOL_DIR:-/nonexistent}" ]; then
      find "$SPOOL_DIR" -type f -printf '%s\n' | awk '{b += $1; n++} END {printf "cdc_spool_bytes %d\ncdc_spool_files %d\n", b, n}'
    fi
  } > "$tmp"
  mv "$tmp" "$out"
  sleep 1
done
