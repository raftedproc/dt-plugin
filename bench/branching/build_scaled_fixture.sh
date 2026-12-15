#!/usr/bin/env bash
# build_scaled_fixture.sh - build a large InnoDB datadir for the data-volume series.
#
# The series in docs/branching.md SS11.11-11.15 needed a datadir many times larger
# than the cdc-bench-replica one. This builds it from scratch:
#   mariadb-install-db -> local mariadbd -> sysbench oltp_read_write prepare (8 x 100k)
#   -> doubling INSERT ... SELECT in id-range chunks until the datadir reaches
#   --target-gib -> ANALYZE -> SHUTDOWN.
# Then point run_raw_branch.sh / run_xfs_branch.sh at it with --datadir-src.
#
# The 5000 small tables (SS11.12) are a separate, ad-hoc step: branch_small.t1..t5000
# x 100 rows, 10 224 files after that; it can be recreated by setting them up in a
# script of the same shape.
#
# Usage: sudo bash bench/branching/build_scaled_fixture.sh --target-gib 12
set -euo pipefail

TARGET_GIB=12
DATADIR=/var/tmp/branch-fixture/datadir
RUNDIR=
TABLES=8
TABLE_SIZE=100000
USER_NAME=mysql
SERVER=/usr/sbin/mariadbd
CLIENT=/usr/bin/mariadb
INSTALL_DB=/usr/bin/mariadb-install-db

usage() {
  cat <<USAGE
Usage: $0 [options]

  --target-gib N     stop doubling when the datadir reaches N GiB (default 12)
  --datadir DIR      datadir to create (default /var/tmp/branch-fixture/datadir)
  --rundir DIR       socket, cnf, log (default <datadir>/../run)
  --tables N         sysbench tables (default 8)
  --table-size N     rows per table in the initial sysbench prepare (default 100000)
  --server PATH      mariadbd binary (default /usr/sbin/mariadbd)
  --client PATH      mariadb client (default /usr/bin/mariadb)
  --install-db PATH  mariadb-install-db (default /usr/bin/mariadb-install-db)
USAGE
}

while [ $# -gt 0 ]; do
  case $1 in
    --target-gib) shift; TARGET_GIB=${1:-} ;;
    --target-gib=*) TARGET_GIB=${1#*=} ;;
    --datadir) shift; DATADIR=${1:-} ;;
    --datadir=*) DATADIR=${1#*=} ;;
    --rundir) shift; RUNDIR=${1:-} ;;
    --rundir=*) RUNDIR=${1#*=} ;;
    --tables) shift; TABLES=${1:-} ;;
    --tables=*) TABLES=${1#*=} ;;
    --table-size) shift; TABLE_SIZE=${1:-} ;;
    --table-size=*) TABLE_SIZE=${1#*=} ;;
    --server) shift; SERVER=${1:-} ;;
    --client) shift; CLIENT=${1:-} ;;
    --install-db) shift; INSTALL_DB=${1:-} ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

case $TARGET_GIB in ''|*[!0-9]*) echo "--target-gib must be a number" >&2; exit 2 ;; esac
case $TABLES in ''|*[!0-9]*) echo "--tables must be a number" >&2; exit 2 ;; esac
[ -n "$RUNDIR" ] || RUNDIR=$(dirname "$DATADIR")/run
SOCK=$RUNDIR/mysqld.sock
TARGET=$((TARGET_GIB * 1024 * 1024 * 1024))

mkdir -p "$DATADIR" "$RUNDIR"
if [ ! -d "$DATADIR/mysql" ]; then
  echo "[fixture] init datadir $DATADIR"
  "$INSTALL_DB" --datadir="$DATADIR" --user="$USER_NAME" --auth-root-authentication-method=socket
fi
chown -R "$USER_NAME:$USER_NAME" "$DATADIR" "$RUNDIR"

cat > "$RUNDIR/server.cnf" <<EOF
[mariadbd]
datadir=$DATADIR
socket=$SOCK
pid-file=$RUNDIR/mysqld.pid
log-error=$RUNDIR/mysqld.err
skip-networking
skip-log-bin
skip-name-resolve
plugin-maturity=gamma
character-set-server=utf8mb4
collation-server=utf8mb4_general_ci
innodb-buffer-pool-size=512M
EOF
chmod 0644 "$RUNDIR/server.cnf"
: > "$RUNDIR/server-console.log"
chown "$USER_NAME:$USER_NAME" "$RUNDIR/server-console.log"

sql_one() { "$CLIENT" --no-defaults --protocol=SOCKET --socket="$SOCK" --user=root -N -e "$1"; }
sql() { "$CLIENT" --no-defaults --protocol=SOCKET --socket="$SOCK" --user=root -e "$1"; }

if ! sql_one 'SELECT 1' >/dev/null 2>&1; then
  echo '[fixture] start mariadbd'
  "$SERVER" --defaults-file="$RUNDIR/server.cnf" --user="$USER_NAME" >>"$RUNDIR/server-console.log" 2>&1 &
  for i in $(seq 1 480); do
    sql_one 'SELECT 1' >/dev/null 2>&1 && break
    sleep 0.25
  done
fi
sql_one 'SELECT 1' >/dev/null
sql 'CREATE DATABASE IF NOT EXISTS branch_big'

have=$(sql_one 'SELECT COUNT(*) FROM information_schema.tables WHERE table_schema="branch_big"')
if [ "$have" -eq 0 ]; then
  echo "[fixture] sysbench prepare $TABLES x $TABLE_SIZE"
  sysbench /usr/share/sysbench/oltp_read_write.lua --db-driver=mysql --mysql-socket="$SOCK" \
    --mysql-user=root --mysql-db=branch_big --tables="$TABLES" --table-size="$TABLE_SIZE" --threads=4 prepare
fi

du_now() { du -sb "$DATADIR" | cut -f1; }
echo "[fixture] start size $(du_now)"
round=0
while [ "$(du_now)" -lt "$TARGET" ]; do
  round=$((round + 1))
  echo "[fixture] doubling round $round; datadir $(du_now)"
  for t in $(seq 1 "$TABLES"); do
    cnt=$(sql_one "SELECT COUNT(*) FROM branch_big.sbtest$t")
    [ "$cnt" -gt 0 ] || continue
    lo=1
    chunk=1000000
    while [ "$lo" -le "$cnt" ]; do
      hi=$((lo + chunk - 1))
      [ "$hi" -le "$cnt" ] || hi=$cnt
      sql "INSERT INTO branch_big.sbtest$t (id,k,c,pad) SELECT id + $cnt, k, c, pad FROM branch_big.sbtest$t WHERE id BETWEEN $lo AND $hi"
      lo=$((hi + 1))
    done
    echo "[fixture] sbtest$t -> $((cnt * 2)) rows; datadir $(du_now)"
  done
done

echo '[fixture] ANALYZE'
for t in $(seq 1 "$TABLES"); do sql "ANALYZE TABLE branch_big.sbtest$t" >/dev/null; done
sql_one 'SELECT table_name, table_rows, ROUND((data_length+index_length)/1048576) mb FROM information_schema.tables WHERE table_schema="branch_big"' | tail -"$TABLES"
echo "[fixture] final datadir bytes: $(du_now)"
echo '[fixture] shutdown'
sql 'SHUTDOWN' || true
sleep 2
echo FIXTURE_DONE
