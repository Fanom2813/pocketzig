#!/bin/bash
# soak.sh <parts of 30 s>: mixed load from CPU 3; memory (all processes, shared parts counted once), processor and disk every 10 s
cd "$(dirname "$0")"; export SOAK=$PWD; n=$(cat name); o=$n${TAG:-}; rm -f load-$o.txt mem-$o.txt end.txt stop
pids() { pgrep -f -- '--http 127.0.0.1:18790 '; }
( while [ ! -f end.txt ]; do m=0; c=0; for p in $(pids); do m=$((m+$(awk '/^Pss:/{print $2}' /proc/$p/smaps_rollup))); c=$((c+$(awk '{print $14+$15}' /proc/$p/stat))); done
  f=$(df -m --output=avail / | tail -1); echo "$(date +%s) mem_mb=$((m/1024)) cpu_ticks=$c procs=$(pids | wc -l) run_mb=$(du -sm run | cut -f1) free_mb=$f"
  [ $f -lt 1000 ] && { touch stop; pkill -f "wrk -t1 -c256 -d30 -s mix.lua"; }; sleep 10; done > mem-$o.txt ) &
for k in $(seq $1); do [ -f stop ] && break; echo "$k $(date +%s) $(taskset -c 3 wrk -t1 -c256 -d30 --timeout 10s -s mix.lua http://127.0.0.1:18790 | grep DONE)" >> load-$o.txt; done; date +%s > end.txt
