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
| Requests a second | 3,300 | 30,300 | **44,000 - 47,700** |
| Processor time for each request | 449 µs | 88 µs | **51 - 53 µs** |
| 99 % of answers within | 3 - 5 s | **20 - 24 ms** in most parts of the run | 44 - 60 ms |
| Answers that took over 10 s | 9 of 994,627 | 0 | 0 |
| Memory at the start | 37 MB | 102 MB | **15 - 28 MB** |
| Memory under load | 97 - 123 MB | 222 - 264 MB | 81 - 127 MB |

Reading and saving apart, requests a second (two runs of 10 seconds):

| | PocketBase | PocketBun | PocketZig |
|---|---:|---:|---:|
| Only reading | 7,000 - 7,400 | 40,900 - 42,700 | **61,900 - 67,900** |
| Only new records | 4,100 - 4,900 | **15,200 - 16,900** | 12,500 - 12,800 |

So PocketBun is faster at saving. PocketBase does much better when reading and saving are not mixed: in the mix it used only half of its
processors. 256 connections that never pause are far more than most sites have;
fewer were not measured.

How much work one request is, in thousands of processor instructions (less is better). An earlier build, on another machine:

| | PocketBase | PocketBun | PocketZig |
|---|---:|---:|---:|
| List of 30 records | 4,841 - 5,087 | 1,186 - 1,214 | **490 - 491** |
| The same with a JavaScript hook on each record | 175,000 (earlier run) | 1,466 - 1,547 | **650 - 658** |
| `/api/health` | 362 | 322 | **90** |

**Read these with care**
- They come from one author, small shared cloud machines and few runs. Your traffic will give other numbers.
- The slowest 1 % of the answers takes about twice as long as in PocketBun. When only reading they are close, so it has to do with saving.
- PocketBase and PocketBun ran for 5 minutes, PocketZig for 5 and twice for 2. Request logs were off for all. With them on, a 5 second trial of PocketZig gave 31,000 a second.
- [QuickJS-ng](https://github.com/quickjs-ng/quickjs) runs the scripts. It does not turn them into machine code as Bun does, so hooks
  with heavy calculations may well be slower than in PocketBun. That is not measured yet.

All numbers, also the bad ones, and how each round of work changed them: [bench/RESULTS.md](bench/RESULTS.md).
To repeat the test: [bench/soak](bench/soak).

## What works

953 tests pass, most of them ported from PocketBase. 2,342 requests were also sent to both servers and the answers compared; after an
early build, four small differences were left to look at.

Records, collections, rules, filters, relations, logins (password, OTP, MFA, OAuth2), files and thumbnails, S3, realtime, batch, mails,
backups, cron, the Admin UI, JavaScript hooks and migrations.

**Missing or not connected yet**
- HTTPS with automatic certificates, HTTP/2, and the `update` command
- Reloading hooks when a file changes, and Admin UI extensions
- In scripts: `$os.dirFS`, `BindForms`, some of `$filesystem`, multipart headers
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
