cd "$(dirname "$0")"; n=$(cat name); B=http://127.0.0.1:18790/api; pids() { pgrep -f -- '--http 127.0.0.1:18790 '; }; mem() { m=0; for p in $(pids); do m=$((m+$(awk '/^Pss:/{print $2}' /proc/$p/smaps_rollup))); done; echo $((m/1024)); }
echo "== $n"; cat load-$n.txt; awk 'NR%3==1' mem-$n.txt; tail -1 mem-$n.txt; echo "processes $(pids | wc -l), memory after 5 s of rest: $(sleep 5; mem) MB"
t=$(head -1 env.txt); curl -s -m 30 -H "Authorization: $t" "$B/collections/posts/records?perPage=1&fields=id" | grep -oE '"totalItems":[0-9-]+'
python3 -I -c "
import sqlite3; d=sqlite3.connect('file:run/data.db?mode=ro',uri=True); print('database', d.execute('pragma quick_check').fetchone(), d.execute('select count(*) from posts').fetchone())
a=sqlite3.connect('file:run/auxiliary.db?mode=ro',uri=True); print('logged problems', a.execute('select level, message, count(*) from _logs where level>=4 group by 1,2 order by 3 desc limit 5').fetchall())"
grep -iE 'panic|error|crash|exited' server-$n.log | head -3
