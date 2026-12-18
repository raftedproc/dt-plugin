#!/bin/bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/cdc2_lib.sh"
mkdir -p "$A"
SEC=$A/secrets.env
if [ ! -f "$SEC" ]; then
    umask 077
    printf 'SB_PW=%s\nCDC_PW=%s\n' "$(openssl rand -hex 12)" "$(openssl rand -hex 12)" > "$SEC"
fi
. "$SEC"
REPO_LINE='deb [signed-by=/etc/apt/keyrings/mariadb.gpg] https://archive.mariadb.org/mariadb-11.4.14/repo/ubuntu noble main'
base() {
    local ip=$1
    "${SSH[@]}" "ubuntu@$ip" "set -e
sudo hostnamectl set-hostname \$(hostname) >/dev/null 2>&1 || true
grep -q cdc-src /etc/hosts || echo '$SRC_PRIV cdc-src' | sudo tee -a /etc/hosts >/dev/null
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl gnupg sysstat linux-tools-common linux-tools-\$(uname -r) iotop htop sysbench gdb strace >/dev/null
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://mariadb.org/mariadb_release_signing_key.pgp | sudo gpg --dearmor --yes -o /etc/apt/keyrings/mariadb.gpg
echo '$REPO_LINE' | sudo tee /etc/apt/sources.list.d/mariadb.list >/dev/null
sudo apt-get update -qq
sudo sysctl -w kernel.perf_event_paranoid=-1 kernel.kptr_restrict=0 >/dev/null
sudo mkdir -p /srv/cdc && sudo chown ubuntu:ubuntu /srv/cdc"
}
clog "base setup on all nodes"
for ip in $SRC $REP $CLI; do base $ip > "$A/base_$ip.log" 2>&1 & done
wait
for ip in $SRC $REP $CLI; do tail -2 "$A/base_$ip.log"; done
exit 0
