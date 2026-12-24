#!/bin/bash
# run.sh <pocketbase> <pocketzig>: lists all that a script can reach in both servers (pb.all, pz.all) and prints the difference.
# pocketbase.txt is the list of PocketBase 0.43.3. Uses ports 18796 and 18797 and a new folder.
H=$(cd "$(dirname "$0")" && pwd); PB=$(realpath "$1"); PZ=$(realpath "$2"); W=$(mktemp -d); cd "$W" || exit 1
mkdir hooks; cp "$H"/walk.js hooks/; cp "$H"/walk.js "$H"/px.png .; cp "$H"/hooks.js d.pb.js; python3 "$H"/gen.py
one() { n=$1; b=$2; p=$3; rm -rf d-$n; mkdir d-$n none-$n 2>/dev/null; "$b" superuser upsert a@b.co 1234567890 --dir d-$n --hooksDir none-$n > /dev/null 2>&1
 setsid "$b" serve --http 127.0.0.1:$p --dir $PWD/d-$n --hooksDir $PWD/hooks --migrationsDir $PWD/none-$n --hooksWatch=false > $n.log 2>&1 < /dev/null & P=$!; U=http://127.0.0.1:$p
 for i in $(seq 100); do curl -s -m1 -o /dev/null $U/api/health && break; sleep .1; done
 T=$(curl -s $U/api/collections/_superusers/auth-with-password -d identity=a@b.co -d password=1234567890 | python3 -c 'import json,sys;print(json.load(sys.stdin)["token"])'); A="Authorization: $T"; J="content-type: application/json"
 q() { m=$1; u=$2; shift 2; curl -s -m 5 -X $m -H "$A" "$@" $U$u; echo; }
 { q POST /api/collections/users/records -H "$J" -d '{"id":"aaaaaaaaaaaaaaa","email":"u@b.co","password":"12345678","passwordConfirm":"12345678","verified":true}'
 q PATCH /api/collections/users/records/aaaaaaaaaaaaaaa -F name=x -F avatar=@px.png; q GET /api/collections/users/records; q GET /api/collections/users/records/aaaaaaaaaaaaaaa
 q PATCH /api/collections/users -H "$J" -d '{"otp":{"enabled":true},"authAlert":{"enabled":true}}'
 curl -s $U/api/collections/users/auth-with-password -d identity=u@b.co -d password=12345678; UT=$(curl -s -A other $U/api/collections/users/auth-with-password -d identity=u@b.co -d password=12345678 | python3 -c 'import json,sys;print(json.load(sys.stdin)["token"])')
 curl -s -XPOST -H "Authorization: $UT" $U/api/collections/users/auth-refresh; curl -s -XPOST -H "Authorization: $UT" $U/api/collections/users/request-email-change -d newEmail=n@b.co
 for x in request-password-reset request-verification request-otp; do curl -s $U/api/collections/users/$x -d email=u@b.co; done
 q POST /api/files/token; F=$(q GET /api/collections/users/records/aaaaaaaaaaaaaaa | python3 -c 'import json,sys;print(json.load(sys.stdin)["avatar"])'); curl -s -o /dev/null "$U/api/files/users/aaaaaaaaaaaaaaa/$F"
 q POST /api/collections -H "$J" -d '{"name":"t1","type":"base","fields":[{"name":"a","type":"text"}]}'; q GET /api/collections/t1; q GET /api/collections; q PATCH /api/collections/t1 -H "$J" -d '{"listRule":""}'
 q PUT /api/collections/import -H "$J" -d '{"collections":[{"name":"t2","type":"base","fields":[{"name":"a","type":"text"}]}]}'; q PATCH /api/settings -H "$J" -d '{"batch":{"enabled":true,"maxRequests":5,"timeout":3}}'; q GET /api/settings
 q POST /api/batch -H "$J" -d '{"requests":[{"method":"POST","url":"/api/collections/t1/records","body":{"a":"1"}}]}'
 (timeout 3 curl -sN $U/api/realtime > rt-$n.txt &) ; sleep .4; C=$(grep -o '"clientId":"[^"]*' rt-$n.txt | cut -d'"' -f4); q POST /api/realtime -H "$J" -d "{\"clientId\":\"$C\",\"subscriptions\":[\"t1/*\"]}"; q POST /api/collections/t1/records -H "$J" -d '{"a":"2"}'
 q POST /api/backups -H "$J" -d '{"name":"b.zip"}'; q DELETE /api/collections/t1; q DELETE /api/collections/users/records/aaaaaaaaaaaaaaa; q POST /api/collections/users/records -H "$J" -d '{"email":"z@b.co","password":"12345678","passwordConfirm":"12345678"}'; } > $n.api 2>&1
 for k in $(seq 25); do curl -s -m 9 -XPOST -b a=1 -H "$A" -F f=@walk.js -F v=1 "$U/dump?skip=$(cat skip)" > $n.dump; grep -q '^{"data' $n.dump || break; [ $n = pb ] || break; L=$(grep -o 'AT .*' $n.log | tail -1 | cut -c4-); echo "skip: $L"; printf '%s' "|$(echo "$L" | sed 's/ /%20/g')" >> skip; done; kill -INT $P; sleep 1; kill $P 2>/dev/null
 { cat $n.dump; grep -o 'EV .*' $n.log | sed 's/^EV //'; } | sort -u > $n.all; }
: > skip; one pb "$PB" 18796; one pz "$PZ" 18797
python3 "$H"/compare.py; echo "$W"
