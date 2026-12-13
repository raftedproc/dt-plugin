mkdir -p ~/chc; cd ~/chc; rm -f *
for t in warehouse district customer history new_order orders order_line item stock nation region supplier; do
  n=$(sudo mariadb -N -e "select count(*) from information_schema.columns where table_schema='sbtest' and table_name='$t'")
  o=$(seq -s, 1 $n)
  sudo mariadb -N -B sbtest -e "select * from $t order by $o" | sha256sum | cut -c1-16 > $t.sha
done
echo done > done.txt
