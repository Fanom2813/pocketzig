# Results, and how they improved

"The lab" is a cloud machine with 4 virtual processors and 8 GB of memory, "the VPS" another one with 4. Both are shared with other
customers, so their speed changes. opt1 to opt8 are the rounds of improvement, the newest first.

Speed is processor work per request (thousands of instructions, program only), because seconds change too much from run to run.
Fewer is better. The bytes of every answer were the same before and after (md5).

## 2026-12-24, lab, 30 minutes at full load, killing the server, and starting again on the same port

`bench/soak`, 256 connections for 30 minutes, 3 processors, request logs off: 124,500,965 requests, 69,000 a second, none failed. 38 us of
processor time for each. The slowest answer took 384 ms. Memory was 101-105 MB from the first minutes to the end and 104 MB after 5 s of rest.
6,223,194 records at the end, `quick_check` ok.

Killed (SIGKILL) 60 times while 32 visitors were writing: 315,061 new, 69,648 changed and 44,446 deleted records had been confirmed. None was
lost, none had an old value, none came back. `integrity_check` was ok. The slowest start took 375 ms. A power cut was not tested.

Started again at once after a kill: 23 of 25 starts used to fail with "address already in use", because Linux holds the port of an io_uring
server for some milliseconds more. Now a start waits for it for up to a second: 0 of 25 failed.

## 2026-12-24, lab, 5 minutes of mixed traffic for each server, version 88f3b80

`bench/soak`, 256 connections, one after the other: PocketZig 5 minutes, PocketBun 5, PocketBase 5, PocketZig again 2. Same 3 processors,
data and hooks, request logs off. `quick_check` was ok for all databases.

| | PocketZig | PocketBun, 3 workers | PocketBase | PocketZig again |
|---|---|---|---|---|
| requests | 18,083,054 | 9,751,939 | 1,208,769 | 8,528,578 |
| a second, and in the parts of 30 s | 60,100 (53,100-65,200) | 32,400 (30,200-33,600) | 4,000 (3,400-5,000) | 70,900 (62,400-76,400) |
| failed / over 10 s | 0 / 0 | 0 / 0 | 0 / 2 | 0 / 0 |
| processor time for each request | 39 us | 85 us | 400 us | 35 us |
| 99 % of the answers within | 24 ms in 7 of 10 parts, else 32-50 | 20-28 ms in 9 of 10, else 48 | 2.6-4.6 s | 21-24 ms in 3 of 4, else 78 |
| the slowest answer | 180 ms | 224 ms | 9.9 s (without the 2) | 300 ms |
| memory at the start / under load, MB | 16 / 99-103 | 98 / 206-258 | 37 / 97-131 | 16 / 98-101 |
| new records | 905,599 | 487,581 | 61,736 | 426,806 |

The lab was about 18 % faster in the last run, so the differences between servers are only as exact as that.

## 2026-12-24, lab, SQLite's memory by its own setting, and what our strcspn gives (959/959 tests)

`SQLITE_CONFIG_MALLOC` in the place of `-Dmalloc=mi_malloc`: nothing got slower (thousands of instructions, two rounds, before / now:
list of 30 452-443 / 427-431, small hook 74-81 / 73-77, saving 299-279 / 296-282). Searches (LIKE) in 1,000 records with and without our
`strcspn`, thousands of processor cycles for each request, two rounds:

| | with | without |
|---|---|---|
| no match, rare letter | 273 / 269 | 330 / 348 |
| no match, common letters | 886 / 877 | 955 / 956 |
| one word in the title | 370 / 375 | 392 / 395 |

It stays: 5 to 20 % less for a search.

Memory after 9 s of lists, searches and hooks with 128 connections, five starts of each in turns, MB: before 143 / 139 / 137 / 122 / 121, now
133 / 139 / 150 / 124 / 147. The runs differ more than the versions do. At the start both have 13.

## 2026-12-24, lab, answers of hooks without a tree between script and text

`e.json` wrote a record as text, read that into a tree and wrote the tree; a record inside an object also became script objects on the
way. Now it writes the text at once, as Go does with a record. The bytes of all answers were the same before and after (md5).
Thousands of instructions of the program for each request, and requests a second with 64 connections, 2 s, on the same 3 cores (the third
round of "before" was disturbed and left out):

| hook answers with | before | now | before, a second | now, a second | PocketBun, a second |
|---|---|---|---|---|---|
| 30 records | 1,206 | 648 | 21,300 / 21,400 | 27,800 / 32,500 / 34,000 | 10,700 / 10,900 |
| 30 records in an object | 2,275 | 654 | 14,300 / 14,700 | 35,400 / 29,300 / 33,900 | 11,500 / 10,000 |
| 100 plain rows | 1,819 | 1,075 | 21,600 / 19,800 | 32,700 / 32,700 / 32,200 | 22,200 / 20,800 |
| 100 rows with a date | 1,234 | 1,220 | 21,400 / 26,400 | 28,300 / 23,700 / 27,900 | 17,300 / 16,800 |
| a small object | 101 | 92 | 162,000 / 167,400 | 155,700 / 148,400 / 134,100 | 24,400 / 25,600 / 20,000 |
| (no hook) list of 30 | 462 | 467 | 51,800 / 46,700 | 47,500 / 44,900 / 44,900 | 15,000 / 13,800 |

## 2026-12-24, lab, faster saving and faster JSON in hooks (957/957 tests)

Three changes: random bytes for an id are asked for once and directly, not once for each character through another thread (that was 48 % of
a save); saves that wait at the same time share one commit; JSON of plain data is read and written by our own code in `src/c/engine.c`.
Requests a second, servers of turns on the same 3 cores, short runs. The lab was shared and its speed changed between the tables, so
compare only inside a table.

256 connections, 8 s, before and after the change of the ids (saving: three rounds, the others one):

| | before | ids | PocketBun 1.0.1, 3 workers |
|---|---|---|---|
| only saving | 9,700-10,100 | 12,500-14,300 | 11,000-12,700 |
| mixed (5 % saves) | 50,300, p99 45 ms | 56,000, p99 26 ms | 30,700, p99 24 ms |
| only reading | 55,100 | 54,600 | 34,800 |

256 connections, 6 s, before and after sharing commits (saving: three rounds, mixed two, reading one):

| | ids | ids and shared commits | PocketBun |
|---|---|---|---|
| only saving | 14,800 / 13,600 / 11,400 | 21,800 / 23,000 / 21,100 | 11,200 / 5,700 / 10,700 |
| p99 of saving | 43-68 ms | 40 ms | 81-485 ms |
| mixed (5 % saves) | 43,000 / 48,900 | 50,600 / 49,400 | 25,000 / 23,000 |
| only reading | 57,800 | 60,500 | 24,500 |

Hooks, 64 connections, 4 s, three rounds:

| | before | faster JSON | PocketBun |
|---|---|---|---|
| JSON of 100 rows | 13,200 / 11,900 / 11,500 | 24,200 / 26,200 / 31,100 | 38,900 / 39,000 / 38,300 |
| small | 221,600 / 178,100 / 183,400 | 180,100 / 183,400 / 193,100 | 49,900 / 49,300 / 55,800 |
| loop of 100,000 | 1,880 / 1,810 / 1,770 | 1,770 / 1,850 / 1,870 | 6,100 / 5,780 / 5,720 |

## 2026-12-24, the same mixed traffic against PocketBase, and reading and saving apart (lab, first published version)

`bench/soak/cmp.sh pb`: PocketBase 0.43.3 (GOMAXPROCS=3) for 5 minutes, then PocketZig for 2. The sampled answers had the same bytes.

| | PocketBase | PocketZig |
|---|---|---|
| requests a second | 3,303 (2,700-3,920 in the parts of 30 s) | 47,697 (46,400-48,200) |
| over 10 s | 9 of 994,627 | 0 of 5,737,902 |
| processor time for each request | 449 us, 1.5 of 3 processors used | 51 us, 2.6 used |
| 99 % of the answers within (clock of the lab, only to compare) | 3.1-5.1 s | 44-49 ms |
| memory at the start / under load | 37 / 97-123 MB | 17 / 87-121 MB |
| new records | 49,747, `quick_check` ok | 286,303, `quick_check` ok |

`bench/soak/parts.sh`, 10 s each, two rounds. Requests a second, and processor time for each:

| | PocketBase | PocketBun, 3 workers | PocketZig |
|---|---|---|---|
| only reading | 7,375 / 7,010, 344-354 us | 40,933 / 42,740, 68-72 us | 61,914 / 67,910, 39-41 us |
| only new records | 4,118 / 4,944, 232-234 us | 15,162 / 16,917, 129-137 us | 12,773 / 12,510, 158-161 us |

Open: saving is slower than in PocketBun. When only reading, the slowest 1 % is close to PocketBun (24-28 ms and 20 ms), so the slow
answers in the mix have to do with saving.

## 2026-12-24, the same mixed traffic against PocketBun (lab, opt8)

`bench/soak/cmp.sh`. PocketBun 1.0.1 on Bun 1.5.0 (JIT) with 3 workers for 5 minutes, then PocketZig for 2 minutes. Each had the same 3
cores, data, hooks and mix, with 256 connections from the fourth core and request logs off. Same values in the answers, only the order
of the fields in a record differs.

| | PocketBun | PocketZig |
|---|---|---|
| requests a second | 30,300 (22,100-33,900 in the parts of 30 s) | 47,500 (44,500-50,000); 44,000 in the 5 minutes before |
| failed | 0 | 0 |
| processor time for each request | 88 us | 53 us |
| 99 % of the answers within (clock of the lab, only to compare) | 20-24 ms in 6 of 10 parts, else 31-80 | 44-60 ms |
| memory at the start / under load | 102 / 222-264 MB, 4 processes | 15 / 81-118 MB, 1 process (116-127 in 5 minutes) |
| new records | 456,064 saved, `quick_check` ok | 285,574 saved, `quick_check` ok |

Open: the slowest 1 % of the answers takes about twice as long in PocketZig as in PocketBun.

## 2026-12-24, 5 minutes of mixed traffic, opt8 (lab, visitors from a VPS)

`bench/soak`. PocketZig on 3 cores of the lab. 256 connections from the fourth core, and 100 from a VPS over the internet through the
HTTPS gateway of the lab. 45 % lists of 30, 25 % one record, 10 % search, 10 % small hook, 5 % JSON hook, 5 % new records. Request logs
were off (level 4), because they would fill the disk; the 5 s trial with them on gave 31,000 a second.

| | |
|---|---|
| requests | 13.26 million, about 44,000 a second (36,000 to 51,000 in the parts of 30 s) |
| failed | 0 |
| new records | 662,888 saved (5 % of all requests is 663,290), `quick_check` ok, all still there after a restart |
| memory | 28 MB at the start, 91 after 30 s, 116-127 from 90 s to the end, 115 after, 23 after a restart |
| processor | 2.4 of 3 cores |
| from the VPS, half of the answers within | 393 ms with the server idle, 374-384 ms with it busy (network and gateway) |
| stop | 99 ms |

One run, no comparison with PocketBase or PocketBun. Delays measured on the lab are not noted, its clock is not reliable.

## 2026-12-24, lab, other JavaScript engines (trial, not in the project)

The engine alone (16 hook-like scripts, best of 12 rounds; the answers were the same everywhere). Speed is
the geometric mean against QuickJS-ng 0.19.0 as we build it. JSON is parse and stringify of 100 rows.

| | speed | JSON | loop | small hook | KB for each engine |
|---|---|---|---|---|---|
| QuickJS-ng 0.19.0 (ours) | 1.00 | 153 us | 286 us | 97 ns | 246 |
| QuickJS-Turbo 0.18.0-turbo.4, our allocator and limit | 1.40 | 34 us | 114 us | 129 ns | 251 |
| QuickJS-Turbo, its own allocator, no limit | 1.44 | 32 us | 113 us | 121 ns | 254 |
| QuickJS (Bellard) 2026-06-04 | 1.18 | 100 us | 206 us | 92 ns | 230 |
| quickjs-cpjit f4581ae, JIT on | 1.09 | 144 us | 113 us | 90 ns | 242 |

PocketZig opt8 with Turbo in the place of QuickJS-ng, thousand cycles for each request, same bytes in all answers:

| | QuickJS-ng | Turbo |
|---|---|---|
| list with a hook | 166 | 172 |
| hook with 20 records from the database | 470 | 465 |
| 100 objects: filter, map, sort | 248 | 221 |
| JSON of 100 rows | 605 | 187 |
| text (opt8 has its own methods) | 4,069 | 4,170 |
| loop of 100,000 | 6,182 | 2,724 |
| JSON hook, requests a second with 1 / 16 / 256 / 1,000 visitors, one run | 2,147 / 11,610 / 19,523 / 17,181 | 8,397 / 42,174 / 42,850 / 41,468 |
| binary | 14.8 MB | 16.2 MB |

Turbo as it is crashes here: it keeps the address of a per-thread variable while a script runs, and our scripts can go on in another
thread after waiting. In the trial each engine got its own; then 951/951 tests pass (one expects the version 0.18.0). Its
other per-thread variables are caches and were not reviewed. It is built on 0.18.0, without the security fixes of 0.19.0, and its
fast version needs GCC on Linux.

## 2026-12-24, lab, opt8 (951/951 tests)

Own search for LIKE and own split, toLowerCase and toUpperCase with wide instructions; `requestInfo()` leaves no cycle behind.
Thousand cycles for each request. The first four rows are of turns on the same data with the same answers, the others single runs.

| | opt7 | opt8 |
|---|---|---|
| search in 2,000 long texts, no hit | 3,520-3,930 | 1,862-1,968 |
| script with much text | 9,328-9,338 | 4,153-4,200 |
| script with JSON | 621-625 | 609-613 |
| list | 121-122 | 120-122 |
| script that gets a body of 10 KB | 118 | 88 |
| create a record of 5 KB | 299 | 230 |

## 2026-12-24, lab, 8 connections, lists of 30 records out of 300

| Request | Start of the day | opt1 | opt2 | opt4 | Less work |
|---|---|---|---|---|---|
| `/api/health` | 124.9 | 84.7 | 101.7 | 97.2 | 22 % (1) |
| list | 770.3 | 501.6 | 489.1 | 485.1 | 37 % |
| list, superuser | 957.3 | 543.9 | 531.0 | 526.7 | 45 % |
| list, signed in | 827.1 | 547.6 | 533.3 | 530.3 | 36 % |
| list, `?fields=id,title` | 1258.5 | 407.0 | 395.6 | 393.7 | 69 % |
| list, filter and sort | 3145.6 | 2884.1 | 2871.6 | 2869.3 | 9 % (nearly all of it is SQLite) |
| list with a JavaScript hook on each record | 1218.5 | 910.9 | 800.7 | 647.3 | 47 % |
| Memory after the load, no hooks | 79 MB | 79 MB | 68 MB | 69 MB | |
| Memory after the load, with the hook | 41-48 MB | 46 MB | 40 MB | 47 MB | not better |

(1) Changes from run to run: logs are dropped when their queue is full, so the log work in a request is not always the same.

### The hook, per record (instructions, opt4's code; the list without hooks taken off)

| Handler | opt3 | opt4 |
|---|---|---|
| only `e.next()` | 3,400 | 1,900 |
| reads `e.record` | 4,600 | 1,700 |
| one `set` of a constant | 6,300 | 2,700 |
| the test hook: two `getString`, two joined texts, one `set` | 10,900 | 5,700 |

What is left in the test hook is mostly QuickJS running the script: about 420 for each call of a method, 600 for each joined text.

- opt1: one "show all" flag for superusers, columns of a row decided once, token parsed once, collections without a lock,
  faster scan of SQL names, picking fields while writing, JSON strings 16 bytes at a time, short ways for dates,
  mimalloc without its debug checks (they were on in our release build).
- opt2: usual fields set without the general way, the handler function made once in each engine, waiting logs kept as text.
- opt4: no function of ours around a handler, the handlers and the engine looked up once for a list, `e.record` a plain property,
  the event objects used again when no script kept or changed them (src/c/engine.c), field names found by the string itself,
  QuickJS built as a release (it asked before every step whether to print it, and kept lists of all strings).

## 2026-12-24, opt7: processor instructions, memory given back (lab, portable builds)

| | opt5 | opt7 |
|---|---|---|
| list, signed in | 540.4 k | 520.7 k |
| list, superuser | 536.1 k | 515.8 k |
| one record, signed in: cycles (two runs) | 80.2-82.2 k | 73.9-75.4 k |
| one record, guest: cycles | 52.0 k | 52.7-53.4 k |
| list, guest | 474.3 k | 471.4 k |

SHA-256 of a login token, alone: 1,074 ns to 219 ns with SHA instructions. AES-256-GCM of the std, 16 KB blocks: 157 to 1,638 MB/s; we use it for
stored settings, not for HTTPS, whose library (AWS-LC) already picks the instructions itself. JSON text 32 bytes at a time: no clear change here.
Not tested: the message that a processor without AVX2 gets.

Memory after 1,000 scripts at once, then no requests: 604 MB, still 575 MB six minutes later. The engines were closed, but mimalloc gives free
memory back only while it is used. Now it is told to each minute: 594 MB to 130 MB (measured with the minute set to 2 seconds).

## 2026-12-24, opt6: no fixed limit of scripts at once (lab)

A route whose script waits 20 ms, requests a second and memory. Until opt5 at most 16 scripts ran at once and the others waited, which Go does not do.

| Visitors at once | PocketBase | opt5 | opt6 |
|---|---|---|---|
| 16 | 323, 43 MB | 511, 27 MB | 551, 26 MB |
| 64 | 1,390, 96 MB | 525, 31 MB | 2,196, 56 MB |
| 256 | 5,240, 306 MB | 521, 44 MB | 7,591, 173 MB |
| 1,000 | 5,389, 670 MB | 466, 96 MB | 26,087, 619 MB |

Now as many engines as are needed, up to a quarter of the computer's memory; those unused for 3 minutes are closed, except `--hooksPool`.

What scripts of routes cost, thousands of instructions per request:

| Route | PocketBase | PocketZig |
|---|---|---|
| `/api/health`, no script | 393 | 97 |
| text | 439 | 87 |
| JSON | 475 | 111 |
| one record found by its title | 732 | 287 |
| 30 records by a filter, sorted | 6,797 | 2,813 |
| a loop of 100,000 passes | 274,901 | 28,128 |

## 2026-12-24, opt5: huge pages off, rows in shared blocks, shorter ways for dates, numbers and booleans

| Request, thousands of instructions (lab) | opt4 | opt5 |
|---|---|---|
| list | 485.1 | 465.9 |
| list, superuser | 526.7 | 508.6 |
| list, signed in | 530.3 | 512.2 |
| list, `?fields=id,title` | 393.7 | 374.2 |
| list, filter and sort | 2869.3 | 2850.9 |
| list with the hook | 647.3 | 630.6 |

| Memory on the VPS (portable build) | opt4 | opt5 |
|---|---|---|
| idle | 18-22 MB | 11-13 MB |
| under load, no hooks | 49-78 MB | 24-62 MB |
| under load, with the hook | 57-66 MB | 38-46 MB |

On the VPS a list is 470 k and with the hook 637-642 k. Requests a second were too uneven there (1,453-3,740) to show a small gain or loss
from switching huge pages off; runs in turns with and without them showed no steady difference.
Idle engines (`--hooksPool`) stay at 15: keeping fewer saved little or nothing, and with 0 the lists with a hook fell from 28,700 to 1,070 a second.
Looking for `{:p0}` names in the SQL is 0.6 % of a list, so it stays.

## 2026-12-24, VPS, opt4 (portable build: x86_64_v3, glibc 2.36, ReleaseSafe)

32 connections, lists of 30 records, server on 3 cores, load on the fourth. PocketZig and PocketBun in one run (PocketZig before and
after it), PocketBase a few minutes earlier. Instructions are of the program only. Requests a second change a lot on this machine.
The first list of PocketZig and PocketBase, with and without the hook, had the same bytes (md5).

| | PocketBase | PocketBun | PocketZig |
|---|---|---|---|
| list, instructions | 4,841-5,087 k | 1,186-1,214 k | 490-491 k |
| list with the hook, instructions | 175,000 k (earlier run) | 1,466-1,547 k | 650-658 k |
| `/api/health`, instructions | 362 k | 322 k | 90 k |
| list, requests a second | 172-180 | 389-580 | 2,699-3,038 (one of four: 809) |
| list with the hook, requests a second | not measured | 470-544 | 2,758-3,661 |
| `/api/health`, requests a second | 1,920 | 3,355 | 6,195-8,141 |
| memory under load | 42-50 MB | 81-95 MB | 49-78 MB |
| memory idle | 28 MB | 56-58 MB | 20-22 MB |

A build made for the processor of the lab stopped with "Illegal instruction" on the VPS. Since opt7 the portable one is the default on Linux.

## 2026-12-24, VPS, before opt1 and opt2 (old)

| | PocketBase | PocketBun | PocketZig |
|---|---|---|---|
| list, instructions | 4,800 k | 1,100 k | 780 k |
| list with a hook, instructions | 175,000 k | 1,350-1,460 k | 1,400 k |
| memory under load | 141 MB | 103 MB | 58-68 MB |
| memory idle | 28 MB | 56 MB | 13 MB |
| `/api/health`, requests a second | 12,021 | not noted | 1,286-6,177 (slower than PocketBase, open) |

## Same answers as PocketBase (`test/compare/servers.py`, 2,342 requests, seed 1)

| | Kinds of difference |
|---|---|
| opt2 | 78 |
| opt3 (order of the collections list, `authProviders` `[]`) | 29 |

Of the 29, most are random values (states, tokens, file names, ids) or the order of keys that Go takes from a map. Left to look at:
- `content-type` of a file answer to a failed `If-Unmodified-Since` (Go sends it, we do not);
- `content-length`: sent or left out in other cases than Go (files out of range, HEAD of a missing file, large answers);
- the number of logs (2,200 and 2,245 for the same requests), cause not known;
- the raw error text when a backup to delete is missing.
