#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
IMAGE=${TLS_TEST_IMAGE:-python:3.12-slim}

command -v docker > /dev/null || { echo "SKIP  docker is not available"; exit 0; }

docker run --rm -v "$ROOT/ansible:/repo/ansible:ro" "$IMAGE" bash -euo pipefail -c '
pip install -q --root-user-action=ignore "ansible-core>=2.16,<2.19" > /dev/null
ansible-galaxy collection install -r /repo/ansible/requirements.yml > /dev/null
mkdir -p /t/src /t/src-empty
printf "%s\n" "-----BEGIN CERTIFICATE-----" "source-ca" "-----END CERTIFICATE-----" > /t/src/ca.pem
printf "%s\n" "-----BEGIN CERTIFICATE-----" "staged-ca" "-----END CERTIFICATE-----" > /t/staged.pem
cat > /t/hosts.yml <<EOF
all:
  vars:
    ansible_connection: local
    ansible_python_interpreter: /usr/local/bin/python3
  children:
    source:
      hosts:
        src: {}
    replica:
      hosts:
        rep: {}
EOF
cat > /t/play.yml <<EOF
- name: CDC client CA on the replica
  hosts: replica
  gather_facts: false
  tasks:
    - name: Install the CDC client CA
      ansible.builtin.include_role:
        name: cdc_plugin
        tasks_from: source_ca.yml
      vars:
        source_host: src
        mariadb_tls_dir: /t/rep
        cdc_plugin_source_tls_ca: /t/rep/source-ca.pem
        cdc_plugin_source_ca_path: "{{ ca_on_source }}"
EOF
export ANSIBLE_ROLES_PATH=/repo/ansible/roles ANSIBLE_NOCOLOR=1
fails=0
run() { ansible-playbook -i /t/hosts.yml /t/play.yml -e "ca_on_source=$1" > /t/run.log 2>&1; }

mkdir -p /t/rep && cp /t/staged.pem /t/rep/ca.pem
if run /t/src-empty/ca.pem && cmp -s /t/staged.pem /t/rep/source-ca.pem; then
  echo "PASS  a CA staged on the replica is used and the OLTP host is not needed"
else
  echo "FAIL  staged CA"; tail -20 /t/run.log; fails=1
fi

rm -rf /t/rep && mkdir -p /t/rep
if run /t/src/ca.pem && cmp -s /t/src/ca.pem /t/rep/source-ca.pem; then
  echo "PASS  without a staged CA the replica takes it from the OLTP host"
else
  echo "FAIL  CA from the OLTP host"; tail -20 /t/run.log; fails=1
fi

rm -rf /t/rep && mkdir -p /t/rep
if run /t/src-empty/ca.pem; then
  echo "FAIL  a missing CA was accepted"; fails=1
elif grep -q "needs the CA that signed the source server certificate" /t/run.log && [ ! -e /t/rep/source-ca.pem ]; then
  echo "PASS  a CA missing on both hosts stops the run with a message and writes nothing"
else
  echo "FAIL  missing CA: unexpected output"; tail -20 /t/run.log; fails=1
fi
exit $fails
'
echo "== OK: CDC client CA checks passed =="
