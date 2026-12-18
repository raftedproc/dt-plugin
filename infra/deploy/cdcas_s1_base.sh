#!/bin/bash
set -euo pipefail
IP=${1:?ip}
O="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30"
ssh $O ubuntu@$IP 'set -e
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl gnupg sysstat linux-tools-common linux-tools-$(uname -r) iotop htop sysbench gdb strace ccache git cmake ninja-build build-essential zlib1g-dev libssl-dev libcurl4-openssl-dev python3 rsync >/dev/null
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://mariadb.org/mariadb_release_signing_key.pgp | sudo gpg --dearmor --yes -o /etc/apt/keyrings/mariadb.gpg
echo "deb [signed-by=/etc/apt/keyrings/mariadb.gpg] https://archive.mariadb.org/mariadb-13.2.1/repo/ubuntu noble main" | sudo tee /etc/apt/sources.list.d/mariadb.list >/dev/null
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq mariadb-server mariadb-test libmariadbd-dev libmariadb-dev >/dev/null
sudo systemctl stop mariadb; sudo systemctl disable mariadb >/dev/null 2>&1
sudo sysctl -w kernel.perf_event_paranoid=-1 kernel.kptr_restrict=0 >/dev/null
sudo mkdir -p /srv/as && sudo chown ubuntu:ubuntu /srv/as
mariadbd --version; sysbench --version; gcc --version | head -1; cmake --version | head -1; ls /usr/share/mariadb/mariadb-test/std_data | head -3'
