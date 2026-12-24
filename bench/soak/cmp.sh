#!/bin/bash
# cmp.sh [server]: the server (bun or pb) 5 minutes, then PocketZig 2 minutes
cd "$(dirname "$0")"; rm -f cmp.done cmp.out
bash up.sh ${1:-bun}; bash soak.sh 10; bash after.sh > cmp.out 2>&1
bash up.sh zig; bash soak.sh 4; bash after.sh >> cmp.out 2>&1
pkill -f -- '--http 127.0.0.1:18790 '; touch cmp.done
