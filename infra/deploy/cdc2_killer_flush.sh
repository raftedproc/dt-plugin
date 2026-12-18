#!/bin/bash
OUT=$1
ARM=$2
COUNT=$3
MINB=${4:-1}
mkdir -p "$OUT"
sleep "$ARM"
st() { sudo mariadb -N -e "SHOW GLOBAL STATUS WHERE Variable_name IN ('Duckdb_cdc_committer_phase','Duckdb_cdc_committer_batches','Duckdb_cdc_committer_target','Duckdb_cdc_applied')" 2>/dev/null | awk '{printf "%s=%s ", $1, $2}'; }
for k in $(seq 1 "$COUNT"); do
    sleep $((RANDOM % 21 + 20))
    pid=$(pgrep -x mariadbd | head -1)
    hit=
    end=$(( $(date +%s) + 120 ))
    while [ "$(date +%s)" -lt "$end" ]; do
        s=$(st)
        case $s in *Duckdb_cdc_committer_phase=FLUSHING*) ;; *) continue ;; esac
        b=$(echo "$s" | sed -n 's/.*Duckdb_cdc_committer_batches=\([0-9]*\).*/\1/p')
        [ -n "$b" ] && [ "$b" -ge "$MINB" ] || continue
        sudo kill -9 "$pid"
        hit="$s"
        break
    done
    if [ -z "$hit" ]; then
        echo "k=$k at=$(date +%s.%N) no FLUSHING phase with >= $MINB batches within 120 s, no kill" >> "$OUT/kills.txt"
        continue
    fi
    target=$(echo "$hit" | sed -n 's/.*Duckdb_cdc_committer_target=\([0-9]*\).*/\1/p')
    echo "k=$k at=$(date +%s.%N) pid=$pid $hit" >> "$OUT/kills.txt"
    sleep 3
    sudo systemctl start mariadb
    for i in $(seq 1 180); do sudo mariadb -N -e "SELECT 1" >/dev/null 2>&1 && break; sleep 1; done
    rec=$(sudo mariadb -N -e "SELECT \`sequence\` FROM \`_duckdb_cdc\`.\`checkpoints\`" 2>&1 | head -1)
    inside=no; [ -n "$rec" ] && [ "$rec" -lt "$target" ] 2>/dev/null && inside=yes
    sudo mariadb -N -e "SET GLOBAL duckdb_cdc_enabled=ON" >> "$OUT/kills.txt" 2>&1
    echo "k=$k up_at=$(date +%s.%N) recovered_sequence=$rec flush_target=$target flush_not_committed=$inside" >> "$OUT/kills.txt"
done
echo done >> "$OUT/kills.txt"
