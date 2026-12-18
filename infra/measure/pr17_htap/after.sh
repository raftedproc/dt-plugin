#!/bin/bash
while kill -0 3654835 2>/dev/null; do sleep 5; done
bash /home/ubuntu/bench-artifacts/cdc-limits/pr17_htap/scripts/chain2.sh B 10000:none:a 10000:none:b 10000:replica-reports:a 10000:replica-reports:b
