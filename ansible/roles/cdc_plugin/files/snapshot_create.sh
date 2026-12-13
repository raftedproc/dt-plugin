#!/usr/bin/env bash
# Turn SHOW CREATE TABLE output into a DuckDB table on the replica.
# stdin: the tab-separated output of `mariadb -N -B -e 'SHOW CREATE TABLE ...'`
set -euo pipefail
DB=$1; TABLE=$2
ddl=$(cut -f2- | sed -e 's/ENGINE=InnoDB/ENGINE=DuckDB/' -e 's/\\n/ /g' -e 's/\\t/ /g' | tr -d '`')
[ -n "$ddl" ] || { echo "empty DDL for $DB.$TABLE" >&2; exit 1; }
mariadb -e "USE \`$DB\`; DROP TABLE IF EXISTS \`$TABLE\`; $ddl"
