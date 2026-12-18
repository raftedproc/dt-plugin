#!/bin/bash
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
R=${1:?out dir}
mkdir -p $R
for side in src rep; do
    ip=$SRC; par=4; [ $side = rep ] && { ip=$REP; par=2; }
    "${SSH[@]}" "ubuntu@$ip" "rm -f /srv/cdc/sum*.out; seq 1 8 | xargs -P $par -I{} bash -c 'for c in 0 1 2 3 4 5 6 7 8 9; do sudo mariadb --quick -N -e \"SELECT id,k,c,pad FROM cdc_bench.sbtest{} WHERE id>\$((c*1000000)) AND id<=\$(((c+1)*1000000)) ORDER BY id\" 2>>/srv/cdc/sum{}.err; done | sha256sum | cut -c1-16 > /srv/cdc/sum{}.out'; for n in 1 2 3 4 5 6 7 8; do echo \"sbtest\$n \$(cat /srv/cdc/sum\$n.out)\"; done" > "$R/sum_$side.txt" < /dev/null &
done
wait
paste $R/sum_src.txt $R/sum_rep.txt
diff -q $R/sum_src.txt $R/sum_rep.txt && echo MATCH || echo DIFFER
