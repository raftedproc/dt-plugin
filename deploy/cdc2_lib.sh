A=/home/ubuntu/bench-artifacts/cdc-limits/c2
SRC=54.167.74.151
REP=54.80.35.36
CLI=44.201.142.29
SRC_PRIV=172.31.94.89
REP_PRIV=172.31.86.166
CLI_PRIV=172.31.85.204
PKG_DIR=/tmp/claude-1000/-home-ubuntu-aurora-gg-orthus-tidb-perftest/afd10c24-50e5-4578-99f0-355c002a494c/scratchpad/cdcpkg/114
SSH=(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30 -o ConnectTimeout=15)
SCP=(scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
clog() { echo "$(date -u +%FT%TZ) $*" | tee -a "$A/cdc.log"; }
ssh_src() { "${SSH[@]}" -n "ubuntu@$SRC" "$1"; }
ssh_rep() { "${SSH[@]}" -n "ubuntu@$REP" "$1"; }
ssh_cli() { "${SSH[@]}" -n "ubuntu@$CLI" "$1"; }
ssql() { "${SSH[@]}" -n "ubuntu@$SRC" "sudo mariadb -N -e \"$1\""; }
rsql() { "${SSH[@]}" -n "ubuntu@$REP" "sudo mariadb -N -e \"$1\""; }
LOCK2=/home/ubuntu/bench-artifacts/cdc-limits/cluster2.lock
