#!/bin/bash
while kill -0 3736134 2>/dev/null; do sleep 5; done
bash /home/ubuntu/bench-artifacts/cdc-limits/pr17_htap/scripts/chain2.sh C 7000:replica-reports:a 8000:replica-reports:a
