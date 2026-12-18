mkdir -p ~/fc; cd ~/fc; rm -f *
for i in 1 2 3 4 5 6 7 8; do sudo mariadb -N -B sbtest -e "select * from sbtest$i order by id" | sha256sum | cut -d' ' -f1 > sha_$i.txt; done
wait
R1="SELECT k % 100 AS bucket, COUNT(*), AVG(LENGTH(c)) FROM sbtest1 GROUP BY bucket ORDER BY bucket"
R2="SELECT k % 1000 AS b, COUNT(*), SUM(id) FROM sbtest2 WHERE id BETWEEN 1 AND 8000000 GROUP BY b ORDER BY b"
R3="SELECT id, k FROM sbtest3 ORDER BY k LIMIT 20 OFFSET 5000000"
sudo mariadb -N -B sbtest -e "$R1" > r1.txt; sudo mariadb -N -B sbtest -e "$R2" > r2.txt; sudo mariadb -N -B sbtest -e "$R3" | sort > r3_sorted.txt
sudo mariadb -N -B sbtest -e "select count(*) from sbtest1; select count(*) from sbtest8" > counts.txt
echo done > done.txt
