#!/bin/bash
OUT=$1
mkdir -p "$OUT"
echo $$ > "$OUT/sampler.pid"
V="'Duckdb_cdc_applied','Duckdb_cdc_received','Duckdb_cdc_pending_records','Duckdb_cdc_pending_age_seconds','Duckdb_cdc_background_checkpoints','Duckdb_cdc_background_checkpoint_failures','Duckdb_cdc_vacuum_checkpoints','Duckdb_cdc_vacuum_checkpoint_failures','Duckdb_cdc_committer_phase','Duckdb_cdc_state','Duckdb_cdc_max_background_checkpoint_us','Duckdb_cdc_flushes','Duckdb_cdc_flushed_batches','Duckdb_cdc_position_compactions','Duckdb_cdc_position_compaction_skips','Duckdb_cdc_position_compaction_failures'"
cat > "$OUT/pos.sql" <<'SQL'
SELECT run_in_duckdb('SELECT ''rows='' || coalesce(sum("count"),0) FROM pragma_storage_info(''_duckdb_cdc.checkpoints'') WHERE column_id = 0 AND segment_type <> ''VALIDITY''');
SQL
i=0
while :; do
  t=$(date +%s.%N)
  p=
  if [ $((i % 10)) = 0 ]; then
    p=$(mariadb -N < "$OUT/pos.sql" 2>/dev/null | grep -o 'rows=[0-9][0-9]*' | head -1)
  fi
  i=$((i + 1))
  s=$(mariadb -N -e "SHOW GLOBAL STATUS WHERE Variable_name IN ($V)" 2>/dev/null | awk '{printf "%s=%s ", $1, $2}')
  w=$(stat -c %s /var/lib/mysql/__duckdb.db.wal 2>/dev/null)
  d=$(stat -c %s /var/lib/mysql/__duckdb.db 2>/dev/null)
  read -r _ u n sy id io irq sirq st _ < /proc/stat
  echo "$t ${s}wal=${w:-0} db=${d:-0} cpu_busy=$((u + n + sy + irq + sirq + st)) cpu_idle=$((id + io)) ${p:+pos_$p}"
  sleep 1
done >> "$OUT/samples.txt"
