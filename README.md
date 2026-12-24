# PocketZig

An experiment: [PocketBase](https://pocketbase.io) v0.43.3 ported from Go to [Zig](https://ziglang.org) 0.17.1, to see how small and
fast one binary can be while your existing clients, Admin UI, `pb_data` and JavaScript `pb_hooks` keep working.

> **Do not use it for real data yet.** It is young, unfinished, and has only been run in tests. It is not made by, or connected to,
> the PocketBase project. If you need something for production, use [PocketBase](https://ganigeorgiev.com/pocketbase/pocketbase).

## Results

The same mixed traffic for each server: 45 % lists, 25 % single records, 10 % searches, 15 % JavaScript hooks and 5 % new records, from
256 connections. Same machine, 3 processors for the server, same data, same hooks. Measured on 2026-12-24.

| | [PocketBase](https://ganigeorgiev.com/pocketbase/pocketbase) 0.43.3 | [PocketBun](https://github.com/pekeler/pocketbun) 1.0.1, 3 workers | PocketZig |
|---|---:|---:|---:|
| Requests a second | 4,000 | 32,400 | **60,100 - 70,900** |
| Processor time for each request | 400 µs | 85 µs | **35 - 39 µs** |
| 99 % of answers within, in most parts of the run | 2.6 - 4.6 s | 20 - 28 ms | 21 - 24 ms |
| The same in the worst 30 seconds | 4.6 s | **48 ms** | 78 ms |
| Answers that took over 10 s | 2 of 1,208,769 | 0 | 0 |
| Memory at the start | 37 MB | 98 MB | **16 MB** |
| Memory under load | 97 - 131 MB | 206 - 258 MB | 98 - 103 MB |

Reading apart, with the first published version (two runs of 10 seconds): PocketBase 7,000 - 7,400 requests a second, PocketBun
40,900 - 42,700, PocketZig **61,900 - 67,900**.

PocketBase does much better when reading and saving are not mixed: in the mix it used only half of its processors. 256 connections that
never pause are far more than most sites have; fewer were not measured.

Saving and hooks apart, requests a second in short runs of 2 to 6 seconds, the middle of three rounds (two for
PocketBun in the rows with *):

| | PocketBun | PocketZig |
|---|---:|---:|
| Only new records | 10,700 | **21,800** |
| A hook that answers with a small object | 49,900 | **183,400** |
| A hook that answers with 30 records * | 10,800 | **32,500** |
| A hook that answers with 100 plain rows * | 21,500 | **32,700** |
| A hook that writes and reads JSON of 100 rows | **38,900** | 26,200 |
| A hook that calculates (a loop of 100,000 steps) | **5,780** | 1,850 |

New records that wait at the same moment share one write to the disk. In the first version PocketBun was faster at saving
(15,200 - 16,900 against 12,500 - 12,800, and 4,100 - 4,900 for PocketBase, which was not in these short runs).

How much work one request is, in thousands of processor instructions (less is better). An earlier build, on another machine:

| | PocketBase | PocketBun | PocketZig |
|---|---:|---:|---:|
| List of 30 records | 4,841 - 5,087 | 1,186 - 1,214 | **490 - 491** |
| The same with a JavaScript hook on each record | 175,000 (earlier run) | 1,466 - 1,547 | **650 - 658** |
| `/api/health` | 362 | 322 | **90** |

**Read these with care**
- They come from one author, small shared cloud machines and few runs. Your traffic will give other numbers.
- The speed of the machine changes during a day, so compare only inside a table, and in the table of saving and hooks only inside a row.
- Each server ran for 5 minutes, one after the other, and PocketZig for 2 more at the end, when the machine was faster: its two numbers are those runs. Request logs were off for all. With them on, a 5 second trial of PocketZig gave 31,000 a second.
- [QuickJS-ng](https://github.com/quickjs-ng/quickjs) runs the scripts. It does not turn them into machine code as Bun does, so hooks
  with heavy calculations are about three times slower than in PocketBun.

All numbers, also the bad ones, and how each round of work changed them: [bench/RESULTS.md](bench/RESULTS.md).
To repeat the test: [bench/soak](bench/soak).

## What works

959 tests pass, most of them ported from PocketBase. 2,342 requests were also sent to both servers and the answers compared; after an
early build, four small differences were left to look at.

Records, collections, rules, filters, relations, logins (password, OTP, MFA, OAuth2), files and thumbnails, S3, realtime, batch, mails,
backups, cron, the Admin UI, JavaScript hooks and migrations.

**Missing or not connected yet**
- HTTPS with automatic certificates, HTTP/2, and the `update` command
- Admin UI extensions, and reloading hooks when a file changes on systems other than Linux
- In scripts, and hooks that use them fail: direct database functions of `$app` (`db()`, `concurrentDB()`, `auxDB()`, `deleteTable()`, ...),
  `createBackup()`, the functions for one-time password, MFA and sign-in records, `$app.onRecordCreate()` and the like, and smaller members of
  requests, dates and queries. `test/compare/members` compares all that a script can reach with the real PocketBase
- Changing `$app.settings()` in a hook has no effect until `$app.save()`
- Real S3, mail and OAuth2 providers were not tried, only stand-ins
- Only tested on Linux x86-64

**Known weak points**
- Security has had no outside review.
- As in PocketBase 0.43.3, many requests for a one-time password can tell whether an e-mail address has an account: after ten, the answer
  names the same code again only for an address that exists. Turn on rate limits in the settings if that matters to you.
- Also as in PocketBase: several requests for a password reset at the same instant can send more than one mail.

## Build

You need Zig 0.17.1. The tests and the Admin UI come from PocketBase's own source:

```sh
git clone https://github.com/Fanom2813/pocketzig && cd pocketzig
git clone --depth 1 --branch v0.43.3 https://ganigeorgiev.com/git/pocketbase/pocketbase .reference/pocketbase
zig build -Doptimize=ReleaseSafe
./zig-out/bin/pocketzig serve
```

`zig build test` runs the tests. The binary is about 15 MB, with the Admin UI inside.

## How it is made

- Most of the code was written by AI (OpenAI Codex and Claude) under human direction, and checked with PocketBase's own tests.
- No garbage collector: each request has its own memory, which is freed at once. Released with Zig's safety checks on.
- Scripts can wait for the database or the network without holding up other requests, and there is no fixed limit of hooks at once.
- The libraries, and why each was chosen: [docs/LIBRARIES.md](docs/LIBRARIES.md). The JavaScript part: [docs/JS.md](docs/JS.md).

## Licence

MIT, like PocketBase. See [LICENSE.md](LICENSE.md) and [licenses](licenses) for the projects whose code was ported.
