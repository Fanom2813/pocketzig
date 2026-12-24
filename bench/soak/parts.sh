#!/bin/bash
# parts.sh: reading and saving apart, 10 s each after 2 s of warming up, two rounds
cd "$(dirname "$0")"; export SOAK=$PWD; rm -f parts.done; ticks() { c=0; for p in $(pgrep -f -- '--http 127.0.0.1:18790 '); do c=$((c+$(awk '{print $14+$15}' /proc/$p/stat))); done; echo $c; }
for round in 1 2; do for n in zig bun pb; do for m in read write; do
  bash up.sh $n > /dev/null 2>&1; MIX=$m taskset -c 3 wrk -t1 -c256 -d2 -s mix.lua http://127.0.0.1:18790 > /dev/null
  a=$(ticks); r=$(MIX=$m taskset -c 3 wrk -t1 -c256 -d10 --timeout 10s -s mix.lua http://127.0.0.1:18790 | grep DONE); b=$(ticks); echo "$round $n $m cpu_ticks=$((b-a)) $r"
done; done; done > parts.out 2>&1
pkill -f -- '--http 127.0.0.1:18790 '; touch parts.done
