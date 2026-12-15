#!/usr/bin/env bash
dir=$(sudo -n mariadb -NBe "select @@datadir")
echo "datadir_bytes=$(sudo -n du -sb "$dir" | cut -f1)"
echo "duckdb_bytes=$(sudo -n find "$dir" -name '*duckdb*' -type f -printf '%s\n' | awk '{s+=$1} END{print s+0}')"
