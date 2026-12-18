#!/bin/bash
# chain.sh CFG "rate:mode:rep ..."   e.g. A "400:none:b 400:replica-reports:a"
H=$HOME/bench-artifacts/cdc-limits/threads_rerun2; CFG=$1; shift
for s in $@; do IFS=: read r m x <<<"$s"; tag=cfg${CFG}_r${r}_$([ $m = none ] && echo none || echo rep)_$x
  [ -f $H/raw/$tag/DONE ] && continue
  bash $H/scripts/step.sh $tag $r $m > $H/raw/$tag.out 2>&1
  [ "$(cat $H/raw/$tag/catchup_before.rc 2>/dev/null)" = 2 ] && { echo "CDC ERROR at $tag" >> $H/raw/chain.err; exit 1; }
  [ -f $H/raw/chain.stop ] && exit 0
done
