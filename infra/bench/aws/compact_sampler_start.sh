#!/usr/bin/env bash
cat > /tmp/compact_sampler.sh <<'INNER'
#!/usr/bin/env bash
while :; do
  row=$(mariadb -NBe "show global status like 'Duckdb_cdc_%'" | awk -F'\t' '$1=="Duckdb_cdc_applied"{a=$2} $1=="Duckdb_cdc_backlog_records"{b=$2} END{print a "," b}')
  echo "$(date +%s),$row"
  sleep 1
done
INNER
rm -f /tmp/compact_big.csv
sudo -n bash -c 'nohup bash /tmp/compact_sampler.sh > /tmp/compact_big.csv 2>/dev/null & echo $! > /tmp/compact_big.pid'
