# Libraries

The only libraries PocketZig uses. Versions are pinned, and C code sits behind a thin wrapper of ours, so any of them can be replaced.
Checked on 2026-12-24 against Zig 0.17.1. The proof column says what was really built or run on the lab; the rest was only read.

## Big pieces

| Need | Library | Version | Proof |
|---|---|---|---|
| Event loop, fibers | [zio](https://github.com/lalinsky/zio) (MIT) | 0.20.1 | runs |
| HTTP server and client, SSE, static files, gzip | [Dusty](https://github.com/lalinsky/dusty) (MIT) | main `ac5e6c0` | runs: JSON, SSE with 5,000 clients (30 KB each) |
| TLS 1.2 and 1.3 | [ztls](https://github.com/lalinsky/ztls) (MIT) on AWS-LC, `libssl` engine | 0.3.2 | runs: TLS 1.2 and 1.3 |
| Let's Encrypt, SMTP | `acme` and `smtp` of [zig-libs](https://github.com/zaxified/zig-libs) (MIT) | `3401d76` | no |
| Large uploads | streaming multipart: zig-libs has one, to be reviewed | `3401d76` | no |
| Database | [SQLite](https://www.sqlite.org) amalgamation, the version PocketBase uses | 3.54.1 | runs |
| JavaScript | [QuickJS-ng](https://github.com/quickjs-ng/quickjs) (MIT) | 0.19.0 | runs, with hooks on rows |
| C headers to Zig | [translate-c](https://codeberg.org/ziglang/translate-c), official | 2.0.2 | runs |

## Small pieces

| Need | Use (only yyjson and mimalloc are built so far) |
|---|---|
| JSON reading | [yyjson](https://github.com/ibireme/yyjson) 0.13.0 (MIT, C) |
| JSON writing | our own writer, straight from the SQLite columns |
| Memory | [mimalloc](https://github.com/microsoft/mimalloc) 3.7.3 (MIT, C), plus one arena per request. `std.heap.smp_allocator` has an open memory growth bug |
| Image decoding | [Wuffs](https://github.com/google/wuffs-mirror-release-c) 0.4.0-alpha.13 (Apache-2.0 or MIT, C): JPEG, PNG, GIF, BMP, WebP |
| JPEG writing | [stb_image_write](https://github.com/nothings/stb) 1.19 (public domain, C) |
| Image resizing | our own `src/tools/filesystem/resize.zig`: the same pixels as Go's imaging, which stb_image_resize2 did not give |
| Unicode | [uucode](https://github.com/jacobsandlund/uucode) 0.2.0 (MIT) |
| Hashes, HMAC, AES-GCM, bcrypt, ECDSA, Ed25519, RSA checks, random | `std.crypto` |
| gzip, zip reading, time zone files, terminal colours, IP addresses | `std` |

Wuffs and stb_image_write are built and tested, pinned by commit, and their files were compared with the official repositories.
The stb project (github.com/nothings/stb) refuses everything made with AI: never send it code, documentation, bug reports or pull requests. Using the library is allowed
by its licence. Do not change its files here; work around a problem in our own code.

## Written by us
No good library exists, or the behaviour of Go is part of the API.

- SQLite layer: statement cache, one read connection per thread, one writer, and single writes that wait at the same time share a commit, backups, timeouts.
- Query builder (from `dbx`), filters (from `fexpr`), validation.
- Regular expressions: a port of Go's `regexp`, because users write patterns in Go syntax and it can not be made to hang.
- Go templates for mails and `$template`, with the escaping of `html/template`.
- S3 client, file type detection, zip writing, cron, dates, logger, file watching, command line, self-update.

## How to use them
**HTTP**
- Give Dusty zio: `dusty.addImport("zio", zio)`. Start zio with `.executors = .auto` (the default is one) and limit `thread_pool.max_threads` (the default is 512).
- Fibers can move to another thread at any wait. Never keep a SQLite statement or a JavaScript value across a wait.
- `max_body_size` is one limit for all and is not applied to `req.reader()`. Count the bytes for the limit of each collection.
- Repeated query and form keys keep only the last value: parse them ourselves.
- SSE: call `req.setTimeout(.none)`. A closed client is only seen on a write, so also wait for a read on the connection.
  Close the streams before a shutdown.
- There is no HTTP/2. PocketBase has it over HTTPS. This is a known difference.

**Dusty on the open internet** (reviewed and attacked with test/stress/hostile.zig, 2026-12-24: no crash, hang or smuggling)
- Never use its defaults: `keep_buffers_between_requests = false`, `arena_retain_limit = 16 KiB`, `request.decompress = false`. With the defaults 2,000 connections with large bodies kept 2.1 GB for ever.
- Its request timeout covers the whole request and answer. Uploads, downloads and SSE set their own limit for each read and write; `.none` is not allowed.
- Raise its limits for headers and query values towards Go's, but not far above 1,024: its lookup is linear.
- `res.headers.add` does not check for CR and LF: only `Event` adds headers. No WebSocket upgrade. A handler is not told that its client left.
- At a stop close the realtime broker first, otherwise open streams delay it by the whole shutdown timeout.
- We use it unpatched. docs/patches has two small ones in case that the settings are not enough.

**QuickJS-ng 0.19.0 without memory**
- When an allocation fails while a script is compiled, `resolve_scope_var` can read a list that was not made, and the program crashes.
  It happens only when the system gives no memory or a script compiles code (`eval`, `new Function`) at the engine's limit of 256 MB.

**Deep stacks**
- zio grows a fiber's stack 1.5 times at a time and aborts the process when a step does not fit: only about 6.7 of 8 MiB are usable. Recursion needs a limit;
  code that must go deep calls `zio.coro.stackExtend(.full)` first (see `src/plugins/jsvm`).

**Slow work**
- `io.concurrent` on zio is a fiber: long computing there stops every request of that thread. Start such work with `src/tools/worker.zig`:
  `worker.io(io).concurrent(...)`. This goes for bcrypt, images, archives and compressing large files.

**SQLite**
- Build flags: `THREADSAFE=2 DEFAULT_MEMSTATUS=0 OMIT_SHARED_CACHE OMIT_AUTOINIT OMIT_DEPRECATED OMIT_LOAD_EXTENSION USE_ALLOCA
  LIKE_DOESNT_MATCH_BLOBS ENABLE_STAT4 ENABLE_FTS5 ENABLE_RTREE ENABLE_GEOPOLY ENABLE_MATH_FUNCTIONS ENABLE_DBSTAT_VTAB
  ENABLE_OFFSET_SQL_FUNC SOUNDEX`. Call `sqlite3_initialize` first.
- The pragmas are those of `core/db_connect.go`, in that order. Never use a version older than 3.51.3 (corruption bug).

**JavaScript**
- Read docs/JS.md. Record methods are C functions on the class prototype. Values are read from the record when a hook asks for them.
- Bytecode is cached in memory only, never read from a file.

**Traps**
- `std.crypto.pwhash.bcrypt.strVerify` refuses Go's `$2a$` hashes. Use the raw `bcrypt` function and compare in constant time.
- PocketBase uses Go's `encoding/json/v2`, so the escaping rules of v1 are wrong. Take the expected bytes from the Go tests.
- Zig 0.17 does not vectorise loops by itself. Use `@Vector` in the few loops where it matters.
- `acme` uses the Let's Encrypt test server unless told otherwise.
