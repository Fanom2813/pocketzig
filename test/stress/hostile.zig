//! What a hostile client can send to the server as PocketZig runs it (`tools/net/server.zig` and `Event`), as raw
//! bytes: fixed attacks with the answer each must get, slow and vanishing clients, a clean stop, TLS, static files
//! and seeded mutations of good requests.
//! hostile [seed] [mutations]      a crash, a hang or a wrong answer fails
//! hostile memory [connections]    what idle keep-alive and open SSE connections keep, also after they are closed
const std = @import("std");
const dusty = @import("dusty");
const zio = @import("zio");
const pocketzig = @import("pocketzig");
const shipped = pocketzig.tools.net.server;
const Event = pocketzig.tools.router.Event;
const test_certs = pocketzig.tools.net.test_certs;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Server = dusty.Server(App);

/// Without this the server logs every refused request.
pub const std_options: std.Options = .{ .log_level = .warn };

const body_limit = 1 << 20;

/// A client that gets no end of the answer for this long has found a hang. Long, for a machine with a bad clock.
const hang: Io.Duration = .fromSeconds(30);

var failures: std.atomic.Value(u32) = .init(0);

fn fail(comptime format: []const u8, args: anytype) void {
    _ = failures.fetchAdd(1, .monotonic);
    std.debug.print("FAIL " ++ format ++ "\n", args);
}

const App = struct {
    smuggled: std.atomic.Value(u32) = .init(0),
    served: std.atomic.Value(u32) = .init(0),
    slow_done: std.atomic.Value(u32) = .init(0),
    streams: std.atomic.Value(u32) = .init(0),
    write_failures: std.atomic.Value(u32) = .init(0),
    /// The deadlines of the routes under /e/, which go through `Event`.
    limits: Event.Limits = .{},
    files: Io.Dir = undefined,

    pub fn notFound(app: *App, req: *dusty.Request, res: *dusty.Response) !void {
        _ = app.served.fetchAdd(1, .monotonic);
        const path = req.path;
        if (std.mem.startsWith(u8, path, "/e/")) {
            Event.serveLimited(Routes{ .app = app }, req, res, null, app.limits) catch |err| {
                _ = app.write_failures.fetchAdd(1, .monotonic);
                return err;
            };
        } else if (std.mem.eql(u8, path, "/smuggled")) {
            _ = app.smuggled.fetchAdd(1, .monotonic);
            res.body = "smuggled";
        } else if (std.mem.eql(u8, path, "/noread")) {
            res.body = "ok";
        } else if (std.mem.eql(u8, path, "/header")) {
            res.header("X-Echo", req.query.get("v") orelse "") catch {
                res.body = "refused";
                return;
            };
            res.body = "set";
        } else if (std.mem.eql(u8, path, "/slow")) {
            try req.io.sleep(.fromMilliseconds(500), .awake);
            _ = app.slow_done.fetchAdd(1, .monotonic);
            res.body = "slow";
        } else if (std.mem.eql(u8, path, "/big")) {
            try app.pour(req, res, false);
        } else if (std.mem.eql(u8, path, "/flood")) {
            try app.pour(req, res, true);
        } else if (std.mem.eql(u8, path, "/sse")) {
            var buf: [512]u8 = undefined;
            var events = try res.startEventStream(&buf);
            req.setTimeout(.none);
            _ = app.streams.fetchAdd(1, .monotonic);
            defer _ = app.streams.fetchSub(1, .monotonic);
            try events.send("hello", .{ .event = "PB_CONNECT" });
            // Only a read says that the client has gone.
            while (true) {
                req.transport.reader.tossBuffered();
                req.transport.reader.fillMore() catch return;
            }
        } else {
            var buf: [256]u8 = undefined;
            var reader = try req.reader(&buf);
            const body = reader.interface.allocRemaining(req.arena, .limited(body_limit)) catch |err| switch (err) {
                error.StreamTooLong => {
                    res.status = .payload_too_large;
                    res.keepalive = false;
                    return;
                },
                error.ReadFailed => return reader.err orelse error.Unexpected,
                else => |e| return e,
            };
            res.body = try std.fmt.allocPrint(req.arena, "{d} {x}", .{ body.len, std.hash.Wyhash.hash(0, body) });
        }
    }

    /// 64 MiB to a client that may not read. With `bounded`, each write has its own deadline, as a stream that
    /// has no end must do.
    fn pour(app: *App, req: *dusty.Request, res: *dusty.Response, bounded: bool) !void {
        const chunk: [64 * 1024]u8 = @splat('x');
        var buf: [4096]u8 = undefined;
        if (bounded) req.setTimeout(.none);
        var out = try res.stream(&buf);
        for (0..1024) |_| {
            if (bounded) req.setTimeout(.{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } });
            defer if (bounded) req.setTimeout(.none);
            out.interface.writeAll(&chunk) catch {
                _ = app.write_failures.fetchAdd(1, .monotonic);
                return out.err orelse error.Unexpected;
            };
        }
        try out.end();
    }
};

const Routes = struct {
    app: *App,

    pub fn serve(self: Routes, e: *Event, after: anytype) Event.Error!void {
        _ = after;
        const app = self.app;
        const path = e.path["/e/".len..];
        if (std.mem.eql(u8, path, "echo")) {
            const body = e.readBody() catch |err| switch (err) {
                error.TooLarge => return e.noContent(413),
                else => |other| return other,
            };
            return e.write(try e.arena.print("{d} {x}", .{ body.len, std.hash.Wyhash.hash(0, body) }));
        }
        if (std.mem.startsWith(u8, path, "file/")) return e.fileFS(app.files, path["file/".len..]);
        const chunk = try e.arena.alloc(u8, 64 * 1024);
        @memset(chunk, 'x');
        if (std.mem.eql(u8, path, "big")) {
            const all = try e.arena.alloc(u8, 32 << 20);
            @memset(all, 'x');
            return e.write(all);
        }
        const events = std.mem.startsWith(u8, path, "sse");
        if (events) try e.header("Content-Type", "text/event-stream");
        try e.flush();
        if (std.mem.eql(u8, path, "sse")) {
            const io = e.io orelse return error.Internal;
            var gone: Gone = .{ .io = io };
            _ = app.streams.fetchAdd(1, .monotonic);
            defer _ = app.streams.fetchSub(1, .monotonic);
            try e.write("event:PB_CONNECT\ndata:hello\n\n");
            try e.flush();
            var watch = try e.watchGone(&gone, Gone.set);
            defer watch.stop();
            gone.event.wait(io) catch return error.Internal;
            return;
        }
        // "flood" and "sseflood": an answer without an end.
        for (0..1024) |_| {
            try e.write(chunk);
            try e.flush();
        }
    }

    const Gone = struct {
        io: Io,
        event: Io.Event = .unset,

        fn set(g: *Gone) void {
            g.event.set(g.io);
        }
    };
};

const Running = struct {
    app: App = .{},
    server: Server = undefined,
    task: Io.Future(anyerror!void) = undefined,
    listeners: [1]dusty.Listener = .{.{ .address = .{ .ip = .{ .ip4 = .loopback(0) } } }},
    port: u16 = 0,

    fn start(r: *Running, gpa: Allocator, io: Io, config: dusty.ServerConfig) !void {
        var with_port = config;
        with_port.listeners = &r.listeners;
        r.server = .init(gpa, io, with_port, &r.app);
        r.task = try io.concurrent(run, .{&r.server});
        try r.server.listening.wait(io);
        r.port = r.server.listeners[0].address.ip.getPort();
    }

    fn run(server: *Server) anyerror!void {
        return server.run();
    }

    fn stop(r: *Running, io: Io) void {
        r.task.cancel(io) catch |err| switch (err) {
            error.Canceled => {},
            else => fail("the server stopped with {t}", .{err}),
        };
        r.server.deinit();
    }
};

const Peer = struct {
    stream: Io.net.Stream,
    io: Io,

    fn connect(io: Io, port: u16) !Peer {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        return .{ .stream = try address.connect(io, .{ .mode = .stream }), .io = io };
    }

    fn close(p: Peer) void {
        p.stream.close(p.io);
    }

    /// A server that has already closed is not an error here; what it answered says enough.
    fn send(p: Peer, bytes: Bytes) void {
        var writer = p.stream.writer(p.io, &.{});
        writer.interface.writeAll(bytes) catch {};
    }

    fn finish(p: Peer) void {
        p.stream.shutdown(p.io, .send) catch {};
    }

    /// One `read`, into `buffer`. Zero when the server closed or reset.
    fn some(p: Peer, buffer: []u8) usize {
        var reader = p.stream.reader(p.io, &.{});
        var data: [1][]u8 = .{buffer};
        return reader.interface.readVec(&data) catch 0;
    }

    /// Everything until the server closes, at most `max` bytes of it. `error.Hang` when it does not close.
    fn rest(p: Peer, arena: Allocator, max: usize) !Bytes {
        var out: std.ArrayList(u8) = .empty;
        var timer: zio.AutoCancel = .init;
        timer.set(.fromSeconds(30));
        defer timer.clear();
        while (out.items.len < max) {
            try out.ensureUnusedCapacity(arena, 4096);
            const n = p.some(out.unusedCapacitySlice());
            if (timer.check(error.Canceled)) return error.Hang;
            if (n == 0) break;
            out.items.len += n;
        }
        return out.items;
    }

    /// Reads until `marker` has arrived.
    fn until(p: Peer, buffer: []u8, marker: Bytes) !Bytes {
        var len: usize = 0;
        var timer: zio.AutoCancel = .init;
        timer.set(.fromSeconds(30));
        defer timer.clear();
        while (std.mem.indexOf(u8, buffer[0..len], marker) == null) {
            const n = p.some(buffer[len..]);
            if (timer.check(error.Canceled)) return error.Hang;
            if (n == 0) return error.Closed;
            len += n;
        }
        return buffer[0..len];
    }
};

/// Sends everything, says that no more comes, and reads all the answers.
fn exchange(io: Io, arena: Allocator, port: u16, request: Bytes) !Bytes {
    const peer = try Peer.connect(io, port);
    defer peer.close();
    peer.send(request);
    peer.finish();
    return peer.rest(arena, 1 << 20);
}

const Answers = struct {
    status: [32]u16 = undefined,
    len: usize = 0,

    fn slice(a: *const Answers) []const u16 {
        return a.status[0..a.len];
    }
};

/// Walks the answers as a client would. Anything that is not whole, well formed responses is an error.
fn answers(bytes: Bytes) !Answers {
    var out: Answers = .{};
    var rest = bytes;
    while (rest.len > 0) {
        const end = std.mem.indexOf(u8, rest, "\r\n\r\n") orelse return error.HeadCut;
        var lines = std.mem.splitSequence(u8, rest[0..end], "\r\n");
        const first = lines.next().?; // a split has at least one part
        if (first.len < 12 or !std.mem.startsWith(u8, first, "HTTP/1.1 ")) return error.StatusLine;
        const status = try std.fmt.parseInt(u16, first[9..12], 10);
        var length: ?usize = null;
        var in_chunks = false;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.HeaderLine;
            if (std.mem.indexOfAny(u8, line, "\r\n") != null) return error.HeaderLine;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) length = try std.fmt.parseInt(usize, value, 10);
            if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) in_chunks = std.mem.eql(u8, value, "chunked");
        }
        if (out.len == out.status.len) return error.TooManyAnswers;
        out.status[out.len] = status;
        out.len += 1;
        rest = rest[end + 4 ..];
        if (status < 200 or status == 204 or status == 304) continue;
        if (in_chunks) {
            while (true) {
                const eol = std.mem.indexOf(u8, rest, "\r\n") orelse return error.ChunkCut;
                const size = try std.fmt.parseInt(usize, rest[0..eol], 16);
                rest = rest[eol + 2 ..];
                if (rest.len < 2 or size > rest.len - 2) return error.ChunkCut;
                rest = rest[size + 2 ..];
                if (size == 0) break;
            }
        } else {
            const n = length orelse rest.len;
            if (n > rest.len) return error.BodyCut;
            rest = rest[n..];
        }
    }
    return out;
}

/// The request is `send`, then `fill` times "a", then `after`.
const Case = struct { name: Bytes, send: Bytes, fill: usize = 0, after: Bytes = "", expect: []const u16 };

const next = "GET /smuggled HTTP/1.1\r\nHost: a\r\n\r\n";
const post = "POST /echo HTTP/1.1\r\nHost: a\r\n";
const chunked = post ++ "Transfer-Encoding: chunked\r\n\r\n";
const get = "GET /echo HTTP/1.1\r\nHost: a\r\n";

fn repeat(comptime text: Bytes, comptime n: usize) Bytes {
    return &struct {
        const all: [n * text.len]u8 = blk: {
            @setEvalBranchQuota(n * text.len * 2 + 1000);
            var out: [n * text.len]u8 = undefined;
            for (&out, 0..) |*c, i| c.* = text[i % text.len];
            break :blk out;
        };
    }.all;
}

/// "aaaa&baaa&...", so many different keys.
fn distinct(comptime n: usize) Bytes {
    return &struct {
        const all: [n * 5]u8 = blk: {
            @setEvalBranchQuota(n * 100);
            var out: [n * 5]u8 = undefined;
            for (0..n) |i| out[i * 5 ..][0..5].* = .{ 'a' + i % 26, 'a' + i / 26 % 26, 'a' + i / 676, 'k', '&' };
            break :blk out;
        };
    }.all;
}

/// Each smuggling case ends in a request for /smuggled, which must never be served.
const cases = [_]Case{
    .{ .name = "plain", .send = get ++ "\r\n", .expect = &.{200} },
    .{ .name = "pipelined", .send = get ++ "\r\n" ++ get ++ "\r\n" ++ post ++ "Content-Length: 2\r\n\r\nhi", .expect = &.{ 200, 200, 200 } },
    .{ .name = "CL then TE", .send = post ++ "Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "TE then CL", .send = post ++ "Transfer-Encoding: chunked\r\nContent-Length: 4\r\n\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "two lengths", .send = post ++ "Content-Length: 0\r\nContent-Length: 34\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "same length twice", .send = post ++ "Content-Length: 0\r\nContent-Length: 0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "length list", .send = post ++ "Content-Length: 0, 34\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "length +4", .send = post ++ "Content-Length: +4\r\n\r\nabcd" ++ next, .expect = &.{400} },
    .{ .name = "length -1", .send = post ++ "Content-Length: -1\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "length 0x4", .send = post ++ "Content-Length: 0x4\r\n\r\nabcd" ++ next, .expect = &.{400} },
    .{ .name = "length with space", .send = post ++ "Content-Length: 4 4\r\n\r\nabcd" ++ next, .expect = &.{400} },
    .{ .name = "length overflows", .send = post ++ "Content-Length: 18446744073709551616\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "length empty", .send = post ++ "Content-Length: \r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "space before colon (CL)", .send = post ++ "Content-Length : 34\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "space before colon (TE)", .send = post ++ "Transfer-Encoding : chunked\r\n\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "folded header", .send = get ++ "X: a\r\n b\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "folded TE", .send = post ++ "Transfer-Encoding:\r\n chunked\r\n\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "bare LF head", .send = "GET /echo HTTP/1.1\nHost: a\n\n" ++ next, .expect = &.{400} },
    .{ .name = "bare LF in one header", .send = get ++ "X: a\nContent-Length: 34\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "bare CR in value", .send = get ++ "X: a\rb\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "NUL in value", .send = get ++ "X: a\x00b\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "TE gzip, chunked", .send = post ++ "Transfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n" ++ next, .expect = &.{501} },
    .{ .name = "TE chunked, chunked", .send = post ++ "Transfer-Encoding: chunked, chunked\r\n\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "TE xchunked", .send = post ++ "Transfer-Encoding: xchunked\r\n\r\n0\r\n\r\n" ++ next, .expect = &.{501} },
    .{ .name = "TE twice", .send = post ++ "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", .expect = &.{400} },
    .{ .name = "TE chunked then identity", .send = post ++ "Transfer-Encoding: chunked\r\nTransfer-Encoding: identity\r\n\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "TE with control byte", .send = post ++ "Transfer-Encoding: chunked\x0b\r\n\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "chunked", .send = chunked ++ "3\r\nabc\r\n0\r\n\r\n", .expect = &.{200} },
    .{ .name = "chunk extension and trailer", .send = chunked ++ "3;a=b;c=\"d\"\r\nabc\r\n0\r\nX-T: 1\r\n\r\n" ++ get ++ "\r\n", .expect = &.{ 200, 200 } },
    .{ .name = "chunk extension with bare LF", .send = chunked ++ "1;a\nX\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "chunk extension with bare CR", .send = chunked ++ "1;a\rX\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "quoted extension with CRLF", .send = chunked ++ "1;a=\"\r\n\"\r\nX\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "chunk size ends in LF", .send = chunked ++ "3\nabc\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "chunk data ends in LF", .send = chunked ++ "3\r\nabc\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "chunk data too long", .send = chunked ++ "1\r\nabc\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "chunk size ffffffffffffffff", .send = chunked ++ "ffffffffffffffff\r\nabc\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "chunk size fffffffffffffffe", .send = chunked ++ "fffffffffffffffe\r\nabc", .expect = &.{400} },
    .{ .name = "chunk size overflows", .send = chunked ++ "10000000000000003\r\nabc\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "chunk size 0x3", .send = chunked ++ "0x3\r\nabc\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "chunk size -1", .send = chunked ++ "-1\r\nabc\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "huge extension", .send = chunked ++ "1;", .fill = 40_000, .after = "\r\nX\r\n0\r\n\r\n" ++ next, .expect = &.{400} },
    .{ .name = "huge trailer", .send = chunked ++ "0\r\n" ++ repeat("X: y\r\n", 8000) ++ "\r\n" ++ next, .expect = &.{400} },
    .{ .name = "body cut", .send = post ++ "Content-Length: 100\r\n\r\nabc", .expect = &.{400} },
    .{ .name = "chunked cut", .send = chunked ++ "3\r\nab", .expect = &.{400} },
    .{ .name = "unread body is not a request", .send = "POST /noread HTTP/1.1\r\nHost: a\r\nContent-Length: 34\r\n\r\n" ++ next, .expect = &.{200} },
    .{ .name = "length over the limit, unread", .send = "POST /noread HTTP/1.1\r\nHost: a\r\nContent-Length: 2000000\r\n\r\n" ++ next, .expect = &.{200} },
    .{ .name = "unread chunked body is not a request", .send = "POST /noread HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n22\r\n" ++ next ++ "\r\n0\r\n\r\n", .expect = &.{200} },
    .{ .name = "length over the limit", .send = post ++ "Content-Length: 2000000\r\n\r\n", .fill = 2_000_000, .expect = &.{413} },
    .{ .name = "chunked over the limit", .send = chunked ++ "200000\r\n", .fill = 2 << 20, .after = "\r\n0\r\n\r\n" ++ next, .expect = &.{413} },
    .{ .name = "head too large", .send = get ++ "X: ", .fill = 40_000, .after = "\r\n\r\n", .expect = &.{431} },
    .{ .name = "URL too long", .send = "GET /", .fill = 40_000, .after = " HTTP/1.1\r\nHost: a\r\n\r\n", .expect = &.{414} },
    .{ .name = "too many headers", .send = get ++ repeat("X: y\r\n", 130) ++ "\r\n", .expect = &.{431} },
    .{ .name = "too many query values", .send = "GET /echo?" ++ distinct(1025) ++ " HTTP/1.1\r\nHost: a\r\n\r\n", .expect = &.{400} },
    .{ .name = "no Host", .send = "GET /echo HTTP/1.1\r\n\r\n", .expect = &.{400} },
    .{ .name = "two Hosts", .send = get ++ "Host: b\r\n\r\n", .expect = &.{400} },
    .{ .name = "bad Host", .send = "GET /echo HTTP/1.1\r\nHost: a/b\r\n\r\n", .expect = &.{400} },
    .{ .name = "space in URL", .send = "GET /a b HTTP/1.1\r\nHost: a\r\n\r\n", .expect = &.{400} },
    .{ .name = "fragment", .send = "GET /a#b HTTP/1.1\r\nHost: a\r\n\r\n", .expect = &.{400} },
    .{ .name = "bad escape", .send = "GET /%zz HTTP/1.1\r\nHost: a\r\n\r\n", .expect = &.{400} },
    .{ .name = "HTTP/2 preface", .send = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", .expect = &.{505} },
    .{ .name = "HTTP/0.9", .send = "GET /echo\r\n\r\n", .expect = &.{505} },
    .{ .name = "unknown method", .send = "FOO /echo HTTP/1.1\r\nHost: a\r\n\r\n", .expect = &.{400} },
    .{ .name = "unknown Expect", .send = post ++ "Expect: x\r\nContent-Length: 34\r\n\r\n" ++ next, .expect = &.{417} },
    .{ .name = "100 continue", .send = post ++ "Expect: 100-continue\r\nContent-Length: 2\r\n\r\nhi", .expect = &.{ 100, 200 } },
    .{ .name = "CONNECT is not a tunnel", .send = "CONNECT a:80 HTTP/1.1\r\nHost: a:80\r\n\r\n" ++ next, .expect = &.{200} },
    .{ .name = "h2c upgrade ignored", .send = get ++ "Connection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: AAMAAABk\r\n\r\n", .expect = &.{200} },
    .{ .name = "h2c upgrade with body", .send = post ++ "Connection: Upgrade\r\nUpgrade: h2c\r\nContent-Length: 2\r\n\r\nhi", .expect = &.{200} },
    .{ .name = "HTTP/1.0 closes", .send = "GET /echo HTTP/1.0\r\n\r\n" ++ next, .expect = &.{200} },
    .{ .name = "Connection: close", .send = get ++ "Connection: close\r\n\r\n" ++ next, .expect = &.{200} },
};

fn attacks(io: Io, gpa: Allocator, r: *Running) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // An upgrade that is not taken changes nothing: what follows is the next request (RFC 9110 7.8).
    const after_upgrade = try exchange(io, arena.allocator(), r.port, get ++ "Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n" ++ get ++ "\r\n");
    if (!std.mem.eql(u16, (try answers(after_upgrade)).slice(), &.{ 200, 200 })) fail("request after an upgrade that was not taken", .{});
    for (cases) |case| {
        _ = arena.reset(.retain_capacity);
        const smuggled = r.app.smuggled.load(.monotonic);
        const a = arena.allocator();
        const request = try a.alloc(u8, case.send.len + case.fill + case.after.len);
        @memcpy(request[0..case.send.len], case.send);
        @memset(request[case.send.len..][0..case.fill], 'a');
        @memcpy(request[case.send.len + case.fill ..], case.after);
        const got = exchange(io, a, r.port, request) catch |err| {
            fail("{s}: {t}", .{ case.name, err });
            continue;
        };
        const parsed = answers(got) catch |err| {
            fail("{s}: answer {t}: {f}", .{ case.name, err, std.ascii.hexEscape(got[0..@min(got.len, 300)], .lower) });
            continue;
        };
        if (!std.mem.eql(u16, parsed.slice(), case.expect)) fail("{s}: expected {any}, got {any}", .{ case.name, case.expect, parsed.slice() });
        if (r.app.smuggled.load(.monotonic) != smuggled) fail("{s}: the smuggled request was served", .{case.name});
    }

    for ([_]Bytes{ "a%0d%0aX-Bad:%201", "a%0aX-Bad:%201", "a%0dX-Bad:%201", "a%00b" }) |value| {
        const request = try std.fmt.allocPrint(arena.allocator(), "GET /header?v={s} HTTP/1.1\r\nHost: a\r\n\r\n", .{value});
        const got = try exchange(io, arena.allocator(), r.port, request);
        if (std.mem.indexOf(u8, got, "\nX-Bad") != null or !std.mem.endsWith(u8, got, "refused")) fail("header injection with {s}", .{value});
    }

    // Byte by byte, as a slow network would cut it.
    const request = chunked ++ "3;a=b\r\nabc\r\n0\r\nX-T: 1\r\n\r\n" ++ get ++ "\r\n";
    const peer = try Peer.connect(io, r.port);
    defer peer.close();
    for (0..request.len) |i| {
        peer.send(request[i..][0..1]);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    peer.finish();
    const got = try peer.rest(arena.allocator(), 1 << 20);
    const parsed = try answers(got);
    if (!std.mem.eql(u16, parsed.slice(), &.{ 200, 200 }) or std.mem.indexOf(u8, got, "\r\n\r\n3 ") == null) fail("byte by byte: {any}", .{parsed.slice()});
}

/// Waits for `value` to reach `wanted`, or fails.
fn expectCount(io: Io, value: *std.atomic.Value(u32), wanted: u32, what: Bytes) !void {
    for (0..1000) |_| {
        if (value.load(.monotonic) == wanted) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    fail("{s}: {d}, not {d}", .{ what, value.load(.monotonic), wanted });
}

fn slowClients(io: Io, gpa: Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Running = undefined;
    r = .{};
    var short = shipped.config(.{ .listeners = &.{}, .head_timeout = .fromSeconds(1), .idle_timeout = .fromSeconds(1), .max_connections = 4 });
    // For the routes without `Event`, which have the one deadline for everything.
    short.timeout.request = .fromSeconds(1);
    r.app.limits = .{ .step = .fromSeconds(2), .rate = 1024 };
    try r.start(gpa, io, short);
    defer r.stop(io);

    // A client that keeps dribbling is cut off all the same: the deadline is for the whole request.
    for ([_]struct { Bytes, Bytes }{ .{ "head", "GET /echo HTTP/1.1\r\nHost: a\r\nX: " }, .{ "body", post ++ "Content-Length: 1000\r\n\r\n" } }) |slow| {
        const peer = try Peer.connect(io, r.port);
        defer peer.close();
        peer.send(slow[1]);
        var group: Io.Group = .init;
        defer group.cancel(io);
        try group.concurrent(io, dribble, .{ io, peer });
        _ = peer.rest(a, 1 << 20) catch |err| fail("slow {s}: {t}", .{ slow[0], err });
    }
    // Nothing at all, and nothing after a request.
    for ([_]Bytes{ "", get ++ "\r\n" }) |sent| {
        const peer = try Peer.connect(io, r.port);
        defer peer.close();
        peer.send(sent);
        _ = peer.rest(a, 1 << 20) catch |err| fail("idle after {d} bytes: {t}", .{ sent.len, err });
    }

    // At the cap the next one waits in the queue, and is served when a place is free.
    {
        var held: [4]Peer = undefined;
        for (&held) |*p| p.* = try Peer.connect(io, r.port);
        defer for (held) |p| p.close();
        const late = exchange(io, a, r.port, get ++ "\r\n") catch |err| blk: {
            fail("connection over the cap: {t}", .{err});
            break :blk "";
        };
        if (!std.mem.startsWith(u8, late, "HTTP/1.1 200")) fail("connection over the cap: no answer", .{});
    }

    // A client that does not read the answer.
    {
        const peer = try Peer.connect(io, r.port);
        defer peer.close();
        peer.send("GET /big HTTP/1.1\r\nHost: a\r\n\r\n");
        try expectCount(io, &r.app.write_failures, 1, "writes cut off by the request deadline");
        peer.send("");
    }
    {
        const peer = try Peer.connect(io, r.port);
        defer peer.close();
        peer.send("GET /flood HTTP/1.1\r\nHost: a\r\n\r\n");
        try expectCount(io, &r.app.write_failures, 2, "writes of an endless stream cut off by their own deadline");
    }

    // A client that leaves while the handler works: the handler is not told, it runs to the end.
    {
        const peer = try Peer.connect(io, r.port);
        peer.send("GET /slow HTTP/1.1\r\nHost: a\r\n\r\n");
        try io.sleep(.fromMilliseconds(100), .awake);
        peer.close();
        try expectCount(io, &r.app.slow_done, 1, "handler finished after its client left");
    }
    // A stream notices because it reads.
    {
        const peer = try Peer.connect(io, r.port);
        var buf: [1024]u8 = undefined;
        peer.send("GET /sse HTTP/1.1\r\nHost: a\r\n\r\n");
        _ = try peer.until(&buf, "hello");
        peer.close();
        try expectCount(io, &r.app.streams, 0, "streams after the client left");
    }
    try deadlines(io, a, &r);
}

/// The same through `Event`, where the deadline is for each read and write.
fn deadlines(io: Io, a: Allocator, r: *Running) !void {
    var failed = r.app.write_failures.load(.monotonic);
    // A body that dribbles is cut off, one that comes steadily is read however long it takes.
    {
        const peer = try Peer.connect(io, r.port);
        defer peer.close();
        peer.send("POST /e/echo HTTP/1.1\r\nHost: a\r\nContent-Length: 100000\r\n\r\n");
        var group: Io.Group = .init;
        defer group.cancel(io);
        try group.concurrent(io, dribble, .{ io, peer });
        _ = peer.rest(a, 1 << 20) catch |err| fail("a dribbled body: {t}", .{err});
        failed += 1;
        try expectCount(io, &r.app.write_failures, failed, "dribbled bodies cut off");
    }
    {
        const peer = try Peer.connect(io, r.port);
        defer peer.close();
        peer.send("POST /e/echo HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Length: 200000\r\n\r\n");
        const part: [10_000]u8 = @splat('a');
        // 4 s in all, over the step of 2 s.
        for (0..20) |_| {
            try io.sleep(.fromMilliseconds(200), .awake);
            peer.send(&part);
        }
        const got = try peer.rest(a, 1 << 20);
        if (!std.mem.startsWith(u8, got, "HTTP/1.1 200") or std.mem.indexOf(u8, got, "\r\n\r\n200000 ") == null) fail("a slow steady body: {s}", .{got[0..@min(got.len, 100)]});
    }
    // A client that stops reading: a buffered answer, a stream, an event stream.
    for ([_]Bytes{ "big", "flood", "sseflood" }) |path| {
        const peer = try Peer.connect(io, r.port);
        defer peer.close();
        peer.send(try a.print("GET /e/{s} HTTP/1.1\r\nHost: a\r\n\r\n", .{path}));
        failed += 1;
        try expectCount(io, &r.app.write_failures, failed, "writes to a client that does not read cut off");
    }
    // An idle event stream sees that its client left.
    {
        const peer = try Peer.connect(io, r.port);
        var buf: [1024]u8 = undefined;
        peer.send("GET /e/sse HTTP/1.1\r\nHost: a\r\n\r\n");
        _ = try peer.until(&buf, "hello");
        try expectCount(io, &r.app.streams, 1, "open streams");
        peer.close();
        try expectCount(io, &r.app.streams, 0, "streams of Event after the client left");
    }
}

fn dribble(io: Io, peer: Peer) Io.Cancelable!void {
    while (true) {
        try io.sleep(.fromMilliseconds(50), .awake);
        var writer = peer.stream.writer(io, &.{});
        writer.interface.writeAll("a") catch return;
    }
}

/// Stops a server with an idle connection, half a request and an open stream.
fn cleanStop(io: Io, gpa: Allocator) !void {
    var r: Running = undefined;
    r = .{};
    try r.start(gpa, io, shipped.config(.{ .listeners = &.{} }));
    var buf: [1024]u8 = undefined;
    const idle = try Peer.connect(io, r.port);
    defer idle.close();
    idle.send(get ++ "\r\n");
    _ = try idle.until(&buf, "\r\n\r\n");
    const half = try Peer.connect(io, r.port);
    defer half.close();
    half.send("GET /echo HT");
    const events = try Peer.connect(io, r.port);
    defer events.close();
    events.send("GET /sse HTTP/1.1\r\nHost: a\r\n\r\n");
    _ = try events.until(&buf, "hello");

    const before = Io.Clock.Timestamp.now(io, .awake);
    var timer: zio.AutoCancel = .init;
    timer.set(.fromSeconds(30));
    r.stop(io);
    timer.clear();
    if (timer.check(error.Canceled)) fail("the server did not stop", .{});
    const took = before.durationTo(Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
    std.debug.print("stop with a stream open and half a request, shutdown timeout 1 s: {d} ms\n", .{took});
    try expectCount(io, &r.app.streams, 0, "streams after the stop");
}

const seeds = [_]Bytes{
    get ++ "\r\n",
    post ++ "Content-Length: 5\r\nContent-Type: application/json\r\n\r\nhello",
    chunked ++ "5;x=y\r\nhello\r\n3\r\nabc\r\n0\r\nTrailer: 1\r\n\r\n",
    post ++ "Expect: 100-continue\r\nContent-Length: 3\r\n\r\nabc" ++ get ++ "Connection: close\r\n\r\n",
    "PUT /noread?a=1&b=%20+c HTTP/1.1\r\nHost: [::1]:80\r\nTransfer-Encoding: chunked\r\n\r\na\r\n0123456789\r\n0\r\n\r\n",
    post ++ "Content-Encoding: gzip\r\nContent-Length: 12\r\n\r\n\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\x03\x00",
    "GET http://example.com/header?v=1 HTTP/1.0\r\nConnection: keep-alive\r\nAccept-Encoding: gzip;q=0.5, br\r\n\r\n",
    "OPTIONS * HTTP/1.1\r\nHost: a\r\nConnection: upgrade\r\nUpgrade: websocket\r\n\r\n",
};

const pieces = [_]Bytes{
    "\r",                             "\n",                            "\r\n",                 "\r\n\r\n",
    " ",                              "\t",                            ":",                    ";",
    "\x00",                           "\x80",                          "%",                    "0",
    "f",                              "ffffffffffffffff",              "18446744073709551615", "-1",
    "HTTP/1.1",                       "chunked",                       ", ",                   "Content-Length: 5\r\n",
    "Transfer-Encoding: chunked\r\n", "Content-Encoding: deflate\r\n", "Host: b\r\n",          "Expect: 100-continue\r\n",
    "Connection: Upgrade\r\n",        "Upgrade: h2c\r\n",              "0\r\n\r\n",            "\"",
};

fn mutate(random: std.Random, buffer: []u8, len: usize) usize {
    var n = len;
    for (0..1 + random.uintLessThan(usize, 3)) |_| {
        const at = random.uintLessThan(usize, n + 1);
        switch (random.uintLessThan(u8, 7)) {
            0 => if (at < n) {
                buffer[at] = random.int(u8);
            },
            1 => if (at < n) {
                const cut = @min(1 + random.uintLessThan(usize, 8), n - at);
                @memmove(buffer[at .. n - cut], buffer[at + cut .. n]);
                n -= cut;
            },
            2 => n = at,
            // A piece of the request again, or a piece from the list.
            3, 4, 5 => {
                var copy: [256]u8 = undefined;
                const piece = if (random.boolean() or n == 0) pieces[random.uintLessThan(usize, pieces.len)] else blk: {
                    const from = random.uintLessThan(usize, n);
                    const l = @min(1 + random.uintLessThan(usize, 64), n - from);
                    @memcpy(copy[0..l], buffer[from..][0..l]);
                    break :blk copy[0..l];
                };
                if (n + piece.len > buffer.len) continue;
                @memmove(buffer[at + piece.len .. n + piece.len], buffer[at..n]);
                @memcpy(buffer[at..][0..piece.len], piece);
                n += piece.len;
            },
            else => {
                const other = seeds[random.uintLessThan(usize, seeds.len)];
                const l = @min(other.len, buffer.len - at);
                @memcpy(buffer[at..][0..l], other[0..l]);
                n = at + l;
            },
        }
    }
    return n;
}

fn fuzzer(io: Io, gpa: Allocator, port: u16, seed: u64, first: usize, step: usize, count: usize) Io.Cancelable!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var i = first;
    while (i < count) : (i += step) {
        _ = arena.reset(.retain_capacity);
        // Its own generator, so that `seed` and the number give the same request again.
        var prng: std.Random.DefaultPrng = .init(seed +% i *% 0x9e3779b97f4a7c15);
        const random = prng.random();
        var buffer: [4096]u8 = undefined;
        const base = seeds[random.uintLessThan(usize, seeds.len)];
        @memcpy(buffer[0..base.len], base);
        const request = buffer[0..mutate(random, &buffer, base.len)];
        const got = sendCut(io, arena.allocator(), port, random, request) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                fail("mutation {d}: {t}: {f}", .{ i, err, std.ascii.hexEscape(request, .lower) });
                continue;
            },
        };
        _ = answers(got) catch |err| {
            // A HEAD answer has a length and no body, which this walk can not know.
            if (std.mem.indexOf(u8, request, "HEAD") != null) continue;
            fail("mutation {d}: answer {t}: {f} <- {f}", .{ i, err, std.ascii.hexEscape(got[0..@min(got.len, 300)], .lower), std.ascii.hexEscape(request, .lower) });
        };
    }
}

fn sendCut(io: Io, arena: Allocator, port: u16, random: std.Random, request: Bytes) !Bytes {
    const peer = try Peer.connect(io, port);
    defer peer.close();
    const cut = random.uintLessThan(usize, request.len + 1);
    peer.send(request[0..cut]);
    if (random.boolean()) try io.sleep(.fromNanoseconds(1000), .awake);
    peer.send(request[cut..]);
    peer.finish();
    return peer.rest(arena, 1 << 20);
}

/// A record of TLS: its type, a version and its length.
fn record(out: []u8, kind: u8, declared: u16, payload: Bytes) Bytes {
    out[0..5].* = .{ kind, 3, 1, @truncate(declared >> 8), @truncate(declared) };
    @memcpy(out[5..][0..payload.len], payload);
    return out[0 .. 5 + payload.len];
}

fn put(out: *std.ArrayList(u8), a: Allocator, comptime T: type, value: T) !void {
    var bytes: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .big);
    try out.appendSlice(a, &bytes);
}

/// A ClientHello with a server name of `name` bytes, cut into records as large as allowed.
fn hello(a: Allocator, name: u16) !Bytes {
    var body: std.ArrayList(u8) = .empty;
    try put(&body, a, u16, 0x0303);
    try body.appendNTimes(a, 7, 32);
    try body.append(a, 0); // no session
    try body.appendSlice(a, &.{ 0, 4, 0x13, 0x01, 0xc0, 0x2f, 1, 0 });
    try put(&body, a, u16, name + 9);
    try put(&body, a, u16, 0); // server_name
    try put(&body, a, u16, name + 5);
    try put(&body, a, u16, name + 3);
    try body.append(a, 0);
    try put(&body, a, u16, name);
    try body.appendNTimes(a, 'a', name);
    var message: std.ArrayList(u8) = .empty;
    try message.append(a, 1);
    try put(&message, a, u24, @intCast(body.items.len)); // under 70 000
    try message.appendSlice(a, body.items);
    var out: std.ArrayList(u8) = .empty;
    var rest: Bytes = message.items;
    while (rest.len != 0) {
        const n = @min(rest.len, 16384);
        try out.appendSlice(a, &.{ 22, 3, 1, @truncate(n >> 8), @truncate(n) });
        try out.appendSlice(a, rest[0..n]);
        rest = rest[n..];
    }
    return out.items;
}

fn tlsAttacks(io: Io, gpa: Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Running = undefined;
    r = .{};
    r.listeners[0].tls = .{ .certificate = .{ .bytes = .{ .cert = test_certs.good_cert, .key = test_certs.good_key } } };
    try r.start(gpa, io, shipped.config(.{ .listeners = &.{}, .head_timeout = .fromSeconds(2), .idle_timeout = .fromSeconds(2) }));
    defer r.stop(io);

    var scratch: [128]u8 = undefined;
    var sent: std.ArrayList([2]Bytes) = .empty;
    try sent.append(a, .{ "plain HTTP", get ++ "\r\n" });
    try sent.append(a, .{ "nothing", "" });
    try sent.append(a, .{ "half a record head", "\x16\x03" });
    try sent.append(a, .{ "half a hello", (try hello(a, 10))[0..20] });
    try sent.append(a, .{ "record longer than allowed", try a.dupe(u8, record(&scratch, 22, 0xffff, "abc")) });
    try sent.append(a, .{ "empty records", try a.dupe(u8, repeat("\x16\x03\x01\x00\x00", 100)) });
    try sent.append(a, .{ "junk in a record", try a.dupe(u8, record(&scratch, 22, 8, "\x01\xff\xff\xffjunk")) });
    try sent.append(a, .{ "data before a handshake", try a.dupe(u8, record(&scratch, 23, 4, "junk")) });
    try sent.append(a, .{ "SNI of 300 bytes", try hello(a, 300) });
    try sent.append(a, .{ "SNI of 60000 bytes", try hello(a, 60_000) });
    for (sent.items) |attack| {
        const peer = try Peer.connect(io, r.port);
        defer peer.close();
        peer.send(attack[1]);
        // The client keeps the connection open: the server has to end it.
        const got = peer.rest(a, 1 << 20) catch |err| {
            fail("TLS, {s}: {t}", .{ attack[0], err });
            continue;
        };
        if (std.mem.indexOf(u8, got, "HTTP/1.1 200") != null) fail("TLS, {s}: served", .{attack[0]});
    }
    if (r.app.served.load(.monotonic) != 0) fail("TLS attacks reached the handler", .{});

    // OpenSSL's client, for an honest request and for a renegotiation in TLS 1.2.
    for ([_]struct { Bytes, Bytes, Bytes }{
        .{ "a request", "printf 'GET /echo HTTP/1.1\\r\\nHost: a\\r\\nConnection: close\\r\\n\\r\\n'; sleep 2", "HTTP/1.1 200" },
        .{ "a renegotiation", "sleep 1; echo R; sleep 2", "no renegotiation" },
    }) |run| {
        const script = try a.print("({s}) | timeout 20 openssl s_client -connect 127.0.0.1:{d} -tls1_2 2>&1", .{ run[1], r.port });
        const result = std.process.run(a, io, .{ .argv = &.{ "/bin/sh", "-c", script } }) catch |err| {
            fail("TLS, openssl for {s}: {t}", .{ run[0], err });
            continue;
        };
        if (std.mem.indexOf(u8, result.stdout, run[2]) == null) fail("TLS, {s}: {s}", .{ run[0], result.stdout[result.stdout.len -| 400..] });
    }
}

fn staticAttacks(io: Io, gpa: Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try Io.Dir.cwd().createDirPathOpen(io, "/tmp/pz-hostile-files", .{});
    defer {
        root.close(io);
        Io.Dir.cwd().deleteTree(io, "/tmp/pz-hostile-files") catch {};
    }
    try root.writeFile(io, .{ .sub_path = "secret", .data = "SECRET" });
    const public = try root.createDirPathOpen(io, "public", .{});
    defer public.close(io);
    try public.writeFile(io, .{ .sub_path = "a.txt", .data = "0123456789" });
    const large = try a.alloc(u8, 200_000);
    @memset(large, 'b');
    try public.writeFile(io, .{ .sub_path = "large.bin", .data = large });

    var r: Running = undefined;
    r = .{};
    r.app.files = public;
    try r.start(gpa, io, shipped.config(.{ .listeners = &.{} }));
    defer r.stop(io);

    for ([_]Bytes{
        "../secret",         "%2e%2e/secret",    "..%2fsecret",       "%2e%2e%2fsecret",  "a.txt/../../secret",
        "%252e%252e/secret", "..\\secret",       "..%5csecret",       "%2fetc%2fpasswd",  "/etc/passwd",
        "a.txt%00.png",      "%c0%ae%c0%ae/secret", ".%00./secret",    "....//secret",     "a.txt/",
    }) |path| {
        const got = try exchange(io, a, r.port, try a.print("GET /e/file/{s} HTTP/1.1\r\nHost: a\r\n\r\n", .{path}));
        if (std.mem.indexOf(u8, got, "SECRET") != null or std.mem.indexOf(u8, got, "root:") != null) fail("static: {s} left the directory", .{path});
    }

    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "bytes=0-");
    for (0..1000) |_| try many.appendSlice(a, ",0-");
    for ([_]Bytes{
        "bytes=0-",                        "bytes=-0",                 "bytes=9999999999999999999999-", "bytes=0-18446744073709551615",
        "bytes=18446744073709551615-",     "bytes=-18446744073709551615", "bytes=5-2",                  "bytes=a-b",
        "bytes=",                          "bytes=,,,,",               "bytes=0-0,0-0,0-0",             many.items,
    }) |range| {
        for ([_]Bytes{ "a.txt", "large.bin" }) |name| {
            const request = try a.print("GET /e/file/{s} HTTP/1.1\r\nHost: a\r\nConnection: close\r\nRange: {s}\r\n\r\n", .{ name, range });
            const got = exchange(io, a, r.port, request) catch |err| {
                fail("static range {s}: {t}", .{ range[0..@min(range.len, 40)], err });
                continue;
            };
            const parsed = answers(got) catch |err| {
                fail("static range {s} of {s}: answer {t}", .{ range[0..@min(range.len, 40)], name, err });
                continue;
            };
            if (parsed.len != 1 or (parsed.status[0] != 200 and parsed.status[0] != 206 and parsed.status[0] != 416)) fail("static range {s}: {any}", .{ range[0..@min(range.len, 40)], parsed.slice() });
            // Ranges may not ask for more than the file has.
            if (got.len > large.len + 4096) fail("static range {s}: {d} bytes", .{ range[0..@min(range.len, 40)], got.len });
        }
    }
}

/// Counts what is allocated and not yet freed.
const Counting = struct {
    live: std.atomic.Value(usize) = .init(0),
    child: Allocator,

    fn allocator(c: *Counting) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// The other side of `allocator`.
    fn from(ctx: *anyopaque) *Counting {
        return @ptrCast(@alignCast(ctx));
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c = from(ctx);
        const out = c.child.rawAlloc(len, alignment, ra) orelse return null;
        _ = c.live.fetchAdd(len, .monotonic);
        return out;
    }

    fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const c = from(ctx);
        if (!c.child.rawResize(bytes, alignment, len, ra)) return false;
        c.moved(bytes.len, len);
        return true;
    }

    fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const c = from(ctx);
        const out = c.child.rawRemap(bytes, alignment, len, ra) orelse return null;
        c.moved(bytes.len, len);
        return out;
    }

    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const c = from(ctx);
        c.child.rawFree(bytes, alignment, ra);
        _ = c.live.fetchSub(bytes.len, .monotonic);
    }

    fn moved(c: *Counting, old: usize, new: usize) void {
        if (new > old) _ = c.live.fetchAdd(new - old, .monotonic) else _ = c.live.fetchSub(old - new, .monotonic);
    }
};

/// The resident memory of the process, in KiB. Linux only.
fn resident(io: Io) !usize {
    // A file of /proc says it is empty, so it is read until it ends.
    const file = try Io.Dir.cwd().openFile(io, "/proc/self/status", .{});
    defer file.close(io);
    var buffer: [256]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var all: [8192]u8 = undefined;
    const text = all[0..try reader.interface.readSliceShort(&all)];
    const at = std.mem.indexOf(u8, text, "VmRSS:") orelse return error.NoRss;
    var words = std.mem.tokenizeAny(u8, text[at + 6 ..], " \t\n");
    return std.fmt.parseInt(usize, words.next() orelse return error.NoRss, 10);
}

const Load = struct {
    name: Bytes,
    requests: []const Bytes,
    /// So many "a" follow each request.
    fill: usize = 0,
    /// What each answer ends with.
    until: Bytes,
    /// Dusty's own settings instead of the shipped ones.
    defaults: bool = false,
};

const big_post = post ++ "Content-Length: 900000\r\n\r\n";

const loads = [_]Load{
    .{ .name = "keep-alive, one request", .requests = &.{get ++ "\r\n"}, .until = "\r\n\r\n0 " },
    .{ .name = "keep-alive, two quick requests", .requests = &.{ get ++ "\r\n", get ++ "\r\n" }, .until = "\r\n\r\n0 " },
    .{ .name = "keep-alive, two quick requests, Dusty's defaults", .requests = &.{ get ++ "\r\n", get ++ "\r\n" }, .until = "\r\n\r\n0 ", .defaults = true },
    .{ .name = "keep-alive, two of 900 kB", .requests = &.{ big_post, big_post }, .fill = 900_000, .until = "\r\n\r\n900000 " },
    .{ .name = "SSE through Event", .requests = &.{"GET /e/sse HTTP/1.1\r\nHost: a\r\n\r\n"}, .until = "hello\n\n" },
};

fn memory(io: Io, connections: usize) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const peers = try arena.allocator().alloc(Peer, connections);
    const filler = try arena.allocator().alloc(u8, 900_000);
    @memset(filler, 'a');
    std.debug.print("{d} connections; heap = live bytes of the server's allocator, rss = the process (KiB per connection)\n", .{connections});
    for (loads) |load| {
        // Memory a test needs before the next one can be measured is returned first.
        var counting: Counting = .{ .child = std.heap.c_allocator };
        var r: Running = undefined;
        r = .{};
        var config = shipped.config(.{ .listeners = &.{}, .max_connections = null, .head_timeout = .fromSeconds(3600), .idle_timeout = .fromSeconds(3600) });
        if (load.defaults) config.request = .{};
        if (load.defaults) config.response = .{};
        try r.start(counting.allocator(), io, config);
        defer r.stop(io);
        _ = malloc_trim(0);
        const before = try resident(io);
        for (peers) |*peer| {
            peer.* = try Peer.connect(io, r.port);
            var buf: [2048]u8 = undefined;
            for (load.requests) |request| {
                peer.send(request);
                peer.send(filler[0..load.fill]);
                _ = try peer.until(&buf, load.until);
            }
        }
        // Past the half second after which a quiet connection gives its buffers back.
        try io.sleep(.fromSeconds(2), .awake);
        const open_heap = counting.live.load(.monotonic);
        const open_rss = try resident(io);
        for (peers) |peer| peer.close();
        for (0..1000) |_| {
            if (r.server.active_connections.load(.monotonic) == 0) break;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        if (r.server.active_connections.load(.monotonic) != 0) fail("{s}: connections stay after close", .{load.name});
        const closed_heap = counting.live.load(.monotonic);
        _ = malloc_trim(0);
        const closed_rss = try resident(io);
        std.debug.print("{s}: open heap {d} KiB ({d}/conn) rss +{d} KiB ({d}/conn); closed heap {d} KiB rss +{d} KiB\n", .{
            load.name,            open_heap / 1024,                   open_heap / 1024 / connections,
            open_rss -| before,   (open_rss -| before) / connections, closed_heap / 1024,
            closed_rss -| before,
        });
    }
}

extern "c" fn malloc_trim(pad: usize) c_int;

pub fn main(init: std.process.Init.Minimal) !void {
    var debug: std.heap.DebugAllocator(.{}) = .init;
    defer if (debug.deinit() == .leak) std.process.exit(1);
    const gpa = debug.allocator();

    var args: std.process.Args.Iterator = .init(init.args);
    _ = args.skip();
    const first = args.next();
    const second = args.next();

    var limit = try std.posix.getrlimit(.NOFILE);
    limit.cur = limit.max;
    try std.posix.setrlimit(.NOFILE, limit);

    const runtime = try zio.Runtime.init(std.heap.c_allocator, .{ .executors = .exact(4) });
    defer runtime.deinit();
    const io = runtime.io();

    if (first != null and std.mem.eql(u8, first.?, "memory")) {
        try memory(io, if (second) |n| try std.fmt.parseInt(usize, n, 10) else 2000);
    } else {
        const seed = if (first) |s| try std.fmt.parseInt(u64, s, 10) else 1;
        const count = if (second) |n| try std.fmt.parseInt(usize, n, 10) else 10_000;
        const start = Io.Clock.Timestamp.now(io, .awake);
        {
            var r: Running = undefined;
            r = .{};
            try r.start(gpa, io, shipped.config(.{ .listeners = &.{} }));
            defer r.stop(io);
            try attacks(io, gpa, &r);
            std.debug.print("{d} attacks done\n", .{cases.len});

            var group: Io.Group = .init;
            defer group.cancel(io);
            const fibers = 16;
            for (0..fibers) |n| try group.concurrent(io, fuzzer, .{ io, gpa, r.port, seed, n, fibers, count });
            try group.await(io);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const canary = try exchange(io, arena.allocator(), r.port, get ++ "\r\n");
            if (!std.mem.startsWith(u8, canary, "HTTP/1.1 200")) fail("the server does not answer after the mutations", .{});
            std.debug.print("{d} mutations with seed {d} done, {d} requests served\n", .{ count, seed, r.app.served.load(.monotonic) });
        }
        try tlsAttacks(io, gpa);
        try staticAttacks(io, gpa);
        try slowClients(io, gpa);
        try cleanStop(io, gpa);
        std.debug.print("{d} s\n", .{start.durationTo(Io.Clock.Timestamp.now(io, .awake)).raw.toSeconds()});
    }
    const failed = failures.load(.monotonic);
    std.debug.print("{d} failures\n", .{failed});
    if (failed != 0) std.process.exit(1);
}
