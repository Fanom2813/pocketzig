#!/bin/bash
# up.sh <zig|bun|pb>: fresh server for the 5 minute test, CPU 0-2, port 18790. PocketBun has 3 workers, one for each core.
cd "$(dirname "$0")"; pkill -f -- '--http 127.0.0.1:18790 ' ; sleep 1; rm -rf run none end.txt stop; mkdir none; cp -r seed run; echo $1 > name
a="serve --http 127.0.0.1:18790 --dir $PWD/run --hooksDir $PWD/hooks --migrationsDir $PWD/none --automigrate=false --hooksWatch=false --publicDir $PWD/none"
case $1 in zig) cmd="${POCKETZIG:-../../zig-out/bin/pocketzig} $a";; pb) cmd="env GOMAXPROCS=3 ${POCKETBASE:-./pocketbase} $a";; bun) cmd="${BUN:-bun} $PWD/node_modules/pocketbun/bin/pocketbun --workers=3 $a";; esac
ulimit -n 65535; setsid nohup taskset -c 0-2 $cmd > server-$1.log 2>&1 < /dev/null &
B=http://127.0.0.1:18790/api; for i in $(seq 100); do curl -s -m1 -o /dev/null $B/health && break; sleep .1; done; sleep 1
tok=$(curl -s -H 'Content-Type: application/json' -d '{"identity":"bench@example.com","password":"benchbench12"}' $B/collections/_superusers/auth-with-password | grep -oE '"token":"[^"]+' | cut -d'"' -f4)
id=$(curl -s "$B/collections/posts/records?perPage=1&fields=id" | grep -oE '"id":"[^"]+' | cut -d'"' -f4); printf '%s\n%s\n\n' "$tok" "$id" > env.txt
curl -s -X PATCH -H "Authorization: $tok" -H "Content-Type: application/json" -d '{"logs":{"minLevel":4,"maxDays":5}}' $B/settings | grep -oE '"logs":\{[^}]*\}'
echo "$1: $(pgrep -f -- '--http 127.0.0.1:18790 ' | wc -l) processes, token ${#tok} chars"
R=$B/collections/posts/records; for u in "$R?perPage=30&skipTotal=1&page=3" "$R/$id" "$R?perPage=10&skipTotal=1&filter=(views%3E500)" ${B%/api}/h/small ${B%/api}/h/json; do curl -s "$u" | md5sum | cut -c1-8; done | tr '\n' ' '; echo
