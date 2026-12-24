//! The HTTP client and the SMTP transport against small servers on 127.0.0.1.
const std = @import("std");
const zio = @import("zio");
const tls = @import("tls");
const certs = @import("test_certs.zig");
const conn_module = @import("conn.zig");
const addresses = @import("address.zig");
const http = @import("http_client.zig");
const smtp_transport = @import("smtp_transport.zig");
const smtp = @import("../mailer/smtp.zig");
const mime = @import("../mailer/mime.zig");
const Client = http.Client;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

fn onZio(comptime body: fn (Io, Allocator) anyerror!void) !void {
    const runtime = try zio.Runtime.init(testing.allocator, .{ .executors = .exact(1) });
    defer runtime.deinit();
    const io = runtime.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var task = try io.concurrent(body, .{ io, arena.allocator() });
    try task.await(io);
}

/// What the server does with one request.
const Reply = struct {
    data: Bytes = "",
    then: enum { keep, close, hang } = .keep,
};

const Handler = *const fn (connection: usize, number: usize, request: Bytes) Reply;

/// A certificate and its key for a server with TLS.
const Identity = struct { cert: Bytes, key: Bytes };

const Server = struct {
    io: Io,
    listener: Io.net.Server,
    handler: Handler,
    identity: ?Identity = null,
    group: Io.Group = .init,
    accepted: usize = 0,
    /// Every request, head and body.
    heard: std.ArrayList(u8) = .empty,

    /// The server must not move.
    fn start(self: *Server, io: Io, handler: Handler, identity: ?Identity) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.* = .{ .io = io, .listener = try address.listen(io, .{}), .handler = handler, .identity = identity };
        try self.group.concurrent(io, acceptAll, .{self});
    }

    fn stop(self: *Server) void {
        self.group.cancel(self.io);
        self.listener.deinit(self.io);
        self.heard.deinit(testing.allocator);
    }

    fn url(self: *Server, arena: Allocator, scheme: Bytes, host: Bytes, path: Bytes) !Bytes {
        return std.fmt.allocPrint(arena, "{s}://{s}:{d}{s}", .{ scheme, host, self.listener.socket.address.getPort(), path });
    }

    fn acceptAll(self: *Server) Io.Cancelable!void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            const number = self.accepted;
            self.accepted += 1;
            self.group.concurrent(self.io, serve, .{ self, stream, number }) catch return stream.close(self.io);
        }
    }

    fn serve(self: *Server, stream: Io.net.Stream, connection: usize) Io.Cancelable!void {
        defer stream.close(self.io);
        // A broken connection is what some tests are about.
        self.talk(stream, connection) catch {};
    }

    fn talk(self: *Server, stream: Io.net.Stream, connection: usize) !void {
        var in: [tls.input_buffer_len]u8 = undefined;
        var out: [tls.output_buffer_len]u8 = undefined;
        var net_reader = stream.reader(self.io, &in);
        var net_writer = stream.writer(self.io, &out);
        var reader: *Io.Reader = &net_reader.interface;
        var writer: *Io.Writer = &net_writer.interface;

        var pair: tls.config.CertKeyPair = undefined;
        var session: tls.Connection = undefined;
        var tls_reader: tls.Connection.Reader = undefined;
        var tls_writer: tls.Connection.Writer = undefined;
        var clear_in: [8192]u8 = undefined;
        var clear_out: [1024]u8 = undefined;
        if (self.identity) |identity| pair = try .fromSlice(testing.allocator, identity.cert, identity.key);
        defer if (self.identity != null) pair.deinit(testing.allocator);
        if (self.identity != null) session = try tls.server(reader, writer, .{ .io = self.io, .gpa = testing.allocator, .auth = &pair });
        defer if (self.identity != null) session.deinit();
        if (self.identity != null) {
            tls_reader = session.reader(&clear_in);
            tls_writer = session.writer(&clear_out);
            reader = &tls_reader.interface;
            writer = &tls_writer.interface;
        }

        var request: std.ArrayList(u8) = .empty;
        defer request.deinit(testing.allocator);
        var number: usize = 0;
        while (true) : (number += 1) {
            request.clearRetainingCapacity();
            var length: usize = 0;
            var chunked = false;
            while (true) {
                const line = try reader.takeDelimiterInclusive('\n');
                try request.appendSlice(testing.allocator, line);
                if (std.ascii.startsWithIgnoreCase(line, "content-length:")) length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \r\n"), 10);
                if (std.ascii.startsWithIgnoreCase(line, "transfer-encoding: chunked")) chunked = true;
                if (line.len <= 2) break;
            }
            while (chunked) {
                const line = try reader.takeDelimiterInclusive('\n');
                try request.appendSlice(testing.allocator, line);
                if (std.mem.eql(u8, line, "0\r\n")) {
                    try request.appendSlice(testing.allocator, try reader.take(2));
                    break;
                }
            }
            while (length > 0) {
                const piece = try reader.take(@min(length, 1024));
                try request.appendSlice(testing.allocator, piece);
                length -= piece.len;
            }
            try self.heard.appendSlice(testing.allocator, request.items);
            const reply = self.handler(connection, number, request.items);
            try writer.writeAll(reply.data);
            try writer.flush();
            switch (reply.then) {
                .keep => {},
                .close => {
                    if (self.identity != null) try tls_writer.close();
                    return;
                },
                .hang => try self.io.sleep(.fromSeconds(60), .awake),
            }
        }
    }
};

fn ok(comptime body: Bytes) Bytes {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

/// `gzip -n` of "hello hello hello\n".
const gzipped = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x13\xcb\x48\xcd\xc9\xc9\x57\xc8\x40\x90\x5c\x00\x3b\x7c\x8a\xdf\x12\x00\x00\x00";

fn routes(_: usize, _: usize, request: Bytes) Reply {
    var words = std.mem.splitScalar(u8, request, ' ');
    _ = words.next();
    const path = words.next() orelse "";
    const table = [_]struct { Bytes, Reply }{
        .{ "/plain?a=%20b", .{ .data = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nSet-Cookie: a=1; Path=/; HttpOnly; Max-Age=60\r\nSet-Cookie: b=\"2\"; SameSite=Lax; Secure\r\nContent-Length: 5\r\n\r\nhello" } },
        .{ "/chunked", .{ .data = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 Created\r\nTransfer-Encoding: chunked\r\n\r\n3;x=y\r\nabc\r\nA\r\n0123456789\r\n0\r\nX-T: 1\r\n\r\n" } },
        .{ "/gzip", .{ .data = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{gzipped.len}) ++ gzipped } },
        .{ "/gzip-cut", .{ .data = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{gzipped.len - 9}) ++ gzipped[0 .. gzipped.len - 9] } },
        .{ "/until-close", .{ .data = "HTTP/1.0 200 OK\r\n\r\nall of it", .then = .close } },
        .{ "/short", .{ .data = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npart", .then = .close } },
        .{ "/short-chunk", .{ .data = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n10\r\npart", .then = .close } },
        .{ "/huge-chunk", .{ .data = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nffffffffffffffff\r\nx", .then = .close } },
        .{ "/bad-chunk", .{ .data = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-1\r\n", .then = .close } },
        .{ "/bad-status", .{ .data = "HTTP/1.1 9x9 ?\r\n\r\n", .then = .close } },
        .{ "/two-lengths", .{ .data = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nab", .then = .close } },
        .{ "/nothing", .{ .then = .close } },
        .{ "/silent", .{ .then = .hang } },
        .{ "/stall", .{ .data = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc", .then = .hang } },
        .{ "/empty", .{ .data = "HTTP/1.1 204 No Content\r\n\r\n" } },
        .{ "/loop", .{ .data = "HTTP/1.1 302 Found\r\nLocation: /loop\r\nContent-Length: 0\r\n\r\n" } },
        .{ "/a/see-other", .{ .data = "HTTP/1.1 303 See Other\r\nLocation: ../target?q=1\r\nContent-Length: 4\r\n\r\ngone" } },
        .{ "/keep-method", .{ .data = "HTTP/1.1 307 Temporary Redirect\r\nLocation: /target\r\nContent-Length: 0\r\n\r\n" } },
        .{ "/no-location", .{ .data = "HTTP/1.1 302 Found\r\nContent-Length: 0\r\n\r\n" } },
        .{ "/target?q=1", .{ .data = ok("arrived") } },
        .{ "/target", .{ .data = ok("arrived") } },
    };
    for (table) |route| {
        if (std.mem.eql(u8, path, route[0])) return route[1];
    }
    return .{ .data = ok("?") };
}

fn get(client: *Client, arena: Allocator, request: http.Request) !struct { u16, Bytes } {
    const r = try client.send(arena, request);
    defer r.close();
    return .{ r.status, try r.readAll(arena, 1 << 20) };
}

test "plain HTTP: headers, cookies, chunks, gzip and connection reuse" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            var server: Server = undefined;
            try server.start(io, routes, null);
            defer server.stop();
            var client: Client = .init(testing.allocator, io, .{});
            defer client.deinit();

            {
                const r = try client.send(a, .{ .url = try server.url(a, "http", "127.0.0.1", "/plain?a= b#frag"), .headers = &.{ .{ .name = "X-A", .value = "1" }, .{ .name = "Host", .value = "evil" } } });
                defer r.close();
                try expectEqual(200, r.status);
                try expectEqualStrings("text/plain", r.header("content-type").?);
                const cookies = try r.cookies(a);
                try expectEqual(2, cookies.len);
                try expect(cookies[0].http_only and cookies[0].max_age == 60 and std.mem.eql(u8, cookies[0].path, "/"));
                try expect(cookies[1].secure and cookies[1].quoted and cookies[1].same_site == .lax);
                try expectEqualStrings("2", cookies[1].value);
                try expectEqualStrings("hello", try r.readAll(a, 5));
            }
            try expect(std.mem.startsWith(u8, server.heard.items, "GET /plain?a=%20b HTTP/1.1\r\nHost: 127.0.0.1:"));
            try expect(std.mem.find(u8, server.heard.items, "\r\nUser-Agent: Go-http-client/1.1\r\nX-A: 1\r\nAccept-Encoding: gzip\r\n\r\n") != null);

            const chunked = try get(&client, a, .{ .url = try server.url(a, "http", "localhost", "/chunked") });
            try expectEqual(201, chunked[0]);
            try expectEqualStrings("abc0123456789", chunked[1]);
            const before = client.dialed.load(.monotonic);
            {
                const r = try client.send(a, .{ .url = try server.url(a, "http", "localhost", "/gzip") });
                defer r.close();
                try expectEqualStrings("hello hello hello\n", try r.readAll(a, 100));
                try expect(r.header("content-encoding") == null and r.header("content-length") == null);
            }
            _ = try get(&client, a, .{ .url = try server.url(a, "http", "localhost", "/empty") });
            // The last three went over one connection.
            try expectEqual(before, client.dialed.load(.monotonic));
            {
                // Who asks for an encoding gets it as it is.
                const r = try client.send(a, .{ .url = try server.url(a, "http", "localhost", "/gzip"), .headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }} });
                defer r.close();
                try expectEqualStrings(gzipped, try r.readAll(a, 100));
            }
            const until_close = try get(&client, a, .{ .url = try server.url(a, "http", "localhost", "/until-close") });
            try expectEqualStrings("all of it", until_close[1]);
            const api = client.interface();
            const answer = try api.send(api.ctx, a, .{ .method = .GET, .url = try server.url(a, "http", "localhost", "/target") });
            defer answer.close();
            try expectEqualStrings("arr", try answer.readHead(a, 3));
        }
    }.run);
}

test "request bodies, also over the shared interface" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            var server: Server = undefined;
            try server.start(io, routes, null);
            defer server.stop();
            var client: Client = .init(testing.allocator, io, .{});
            defer client.deinit();
            const url = try server.url(a, "http", "127.0.0.1", "/up");

            _ = try get(&client, a, .{ .method = "PUT", .url = url, .body = .{ .bytes = "slice" } });
            try expect(std.mem.endsWith(u8, server.heard.items, "\r\n\r\nslice"));
            var unknown: Io.Reader = .fixed("stream");
            _ = try get(&client, a, .{ .method = "POST", .url = url, .body = .{ .stream = .{ .reader = &unknown } } });
            try expect(std.mem.endsWith(u8, server.heard.items, "\r\n\r\n6\r\nstream\r\n0\r\n\r\n"));
            var short: Io.Reader = .fixed("abc");
            try expectError(error.BodyTooShort, client.send(a, .{ .method = "PUT", .url = url, .body = .{ .stream = .{ .reader = &short, .length = 4 } } }));

            const api = client.interface();
            var part: Io.Reader = .fixed("0123456789 and more");
            const answer = try api.send(api.ctx, a, .{ .method = .PUT, .url = url, .headers = &.{.{ .name = "Content-Length", .value = "10" }}, .body = &part, .content_length = 10 });
            defer answer.close();
            try expectEqual(200, answer.status);
            try expectEqualStrings("1", answer.header("content-length").?);
            try expectEqualStrings("?", try answer.body.allocRemaining(a, .limited(10)));
            try expect(std.mem.endsWith(u8, server.heard.items, "\r\nContent-Length: 10\r\nAccept-Encoding: gzip\r\n\r\n0123456789"));
        }
    }.run);
}

test "broken answers are errors" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            var server: Server = undefined;
            try server.start(io, routes, null);
            defer server.stop();
            var client: Client = .init(testing.allocator, io, .{});
            defer client.deinit();
            for ([_]struct { Bytes, anyerror }{
                .{ "/short", error.TruncatedBody },
                .{ "/short-chunk", error.TruncatedBody },
                .{ "/huge-chunk", error.TruncatedBody },
                .{ "/bad-chunk", error.InvalidChunk },
                .{ "/bad-status", error.InvalidResponse },
                .{ "/two-lengths", error.InvalidResponse },
                .{ "/nothing", error.EndOfStream },
            }) |case| {
                try expectError(case[1], get(&client, a, .{ .url = try server.url(a, "http", "127.0.0.1", case[0]) }));
            }
            // What is cut inside the compression fails too.
            try expect(std.meta.isError(get(&client, a, .{ .url = try server.url(a, "http", "127.0.0.1", "/gzip-cut") })));
            for ([_]struct { Bytes, anyerror }{
                .{ "ftp://127.0.0.1/", error.UnsupportedScheme },
                .{ "http://a b/", error.InvalidUrl },
                .{ "http://127.0.0.1:99999/", error.InvalidUrl },
                .{ "http://127.0.0.1/a\r\nX: 1", error.InvalidUrl },
            }) |case| try expectError(case[1], client.send(a, .{ .url = case[0] }));
            try expectError(error.InvalidHeader, client.send(a, .{ .url = "http://127.0.0.1/", .headers = &.{.{ .name = "A", .value = "b\r\nC: d" }} }));
            try expectError(error.InvalidMethod, client.send(a, .{ .url = "http://127.0.0.1/", .method = "GET /x" }));
        }
    }.run);
}

test "a server that stops answering hits the time limit, and a task can be canceled" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            var server: Server = undefined;
            try server.start(io, routes, null);
            defer server.stop();
            var client: Client = .init(testing.allocator, io, .{});
            defer client.deinit();
            const silent = try server.url(a, "http", "127.0.0.1", "/silent");
            const stall = try server.url(a, "http", "127.0.0.1", "/stall");
            try expectError(error.Timeout, client.send(a, .{ .url = silent, .timeout = .fromMilliseconds(100) }));
            try expectError(error.Timeout, get(&client, a, .{ .url = stall, .timeout = .fromMilliseconds(200) }));
            // Without a total limit, the limit of one read ends it.
            client.config.stall_timeout = .fromMilliseconds(100);
            try expectError(error.Timeout, get(&client, a, .{ .url = stall, .timeout = null }));
            client.config.stall_timeout = null;

            var task = try io.concurrent(get, .{ &client, a, http.Request{ .url = silent, .timeout = null } });
            try io.sleep(.fromMilliseconds(20), .awake);
            try expectError(error.Canceled, task.cancel(io));
            // The client works on.
            const after = try get(&client, a, .{ .url = try server.url(a, "http", "127.0.0.1", "/target") });
            try expectEqualStrings("arrived", after[1]);
        }
    }.run);
}

/// The first request on the first connection is answered, the connection then dies on the next.
fn dies(connection: usize, number: usize, _: Bytes) Reply {
    if (connection == 0 and number == 1) return .{ .then = .close };
    return .{ .data = ok("hi") };
}

test "a dead idle connection is replaced, only for what may be sent twice" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            for ([_]Bytes{ "GET", "POST" }) |method| {
                var server: Server = undefined;
                try server.start(io, dies, null);
                defer server.stop();
                var client: Client = .init(testing.allocator, io, .{});
                defer client.deinit();
                const url = try server.url(a, "http", "127.0.0.1", "/");
                _ = try get(&client, a, .{ .url = url });
                const second = get(&client, a, .{ .url = url, .method = method });
                if (std.mem.eql(u8, method, "GET")) {
                    try expectEqualStrings("hi", (try second)[1]);
                    try expectEqual(2, client.dialed.load(.monotonic));
                } else try expectError(error.EndOfStream, second);
            }
        }
    }.run);
}

var other_port: u16 = 0;
var location: [128]u8 = undefined;

fn away(_: usize, _: usize, request: Bytes) Reply {
    if (std.mem.startsWith(u8, request, "GET /go")) {
        // "localhost" is another host than "127.0.0.1".
        const data = std.fmt.bufPrint(&location, "HTTP/1.1 301 Moved\r\nLocation: http://localhost:{d}/target\r\nContent-Length: 0\r\n\r\n", .{other_port}) catch return .{ .then = .close };
        return .{ .data = data };
    }
    return .{ .data = ok("?") };
}

test "redirects as Go follows them" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            var server: Server = undefined;
            try server.start(io, routes, null);
            defer server.stop();
            var client: Client = .init(testing.allocator, io, .{});
            defer client.deinit();
            const secrets: []const http.Header = &.{ .{ .name = "Authorization", .value = "secret" }, .{ .name = "Content-Type", .value = "a/b" }, .{ .name = "X-A", .value = "1" } };

            {
                // 303: the method becomes GET and the body and what describes it go.
                const r = try client.send(a, .{ .method = "POST", .url = try server.url(a, "http", "127.0.0.1", "/a/see-other"), .headers = secrets, .body = .{ .bytes = "data" } });
                defer r.close();
                try expectEqualStrings("arrived", try r.readAll(a, 100));
                try expect(std.mem.endsWith(u8, r.url, "/target?q=1"));
                const second = server.heard.items[std.mem.find(u8, server.heard.items, "GET /target?q=1").?..];
                try expect(std.mem.find(u8, second, "Authorization: secret") != null);
                try expect(std.mem.find(u8, second, "Content-Type") == null and std.mem.find(u8, second, "data") == null);
                try expect(std.mem.find(u8, second, "Referer: http://127.0.0.1:") != null);
            }
            {
                // 307 keeps both.
                server.heard.clearRetainingCapacity();
                const kept = try get(&client, a, .{ .method = "DELETE", .url = try server.url(a, "http", "127.0.0.1", "/keep-method"), .headers = secrets, .body = .{ .bytes = "data" } });
                try expectEqualStrings("arrived", kept[1]);
                const second = server.heard.items[std.mem.find(u8, server.heard.items, "DELETE /target").?..];
                try expect(std.mem.find(u8, second, "Content-Type: a/b") != null and std.mem.endsWith(u8, second, "data"));
                // A stream can not be sent again, so the answer itself is given.
                var once: Io.Reader = .fixed("data");
                const given = try get(&client, a, .{ .method = "PUT", .url = try server.url(a, "http", "127.0.0.1", "/keep-method"), .body = .{ .stream = .{ .reader = &once, .length = 4 } } });
                try expectEqual(307, given[0]);
            }
            try expectEqual(302, (try get(&client, a, .{ .url = try server.url(a, "http", "127.0.0.1", "/no-location") }))[0]);
            try expectError(error.TooManyRedirects, client.send(a, .{ .url = try server.url(a, "http", "127.0.0.1", "/loop") }));
            server.heard.clearRetainingCapacity();
            try expectError(error.TooManyRedirects, client.send(a, .{ .url = try server.url(a, "http", "127.0.0.1", "/loop") }));
            try expectEqual(11, std.mem.count(u8, server.heard.items, "GET /loop"));

            // Another host does not get the secrets.
            var first: Server = undefined;
            try first.start(io, away, null);
            defer first.stop();
            other_port = server.listener.socket.address.getPort();
            server.heard.clearRetainingCapacity();
            _ = try get(&client, a, .{ .url = try first.url(a, "http", "127.0.0.1", "/go"), .headers = secrets });
            try expect(std.mem.find(u8, first.heard.items, "Authorization: secret") != null);
            try expect(std.mem.find(u8, server.heard.items, "Authorization") == null);
            try expect(std.mem.find(u8, server.heard.items, "X-A: 1") != null);
        }
    }.run);
}

fn trustOf(pem: Bytes) !conn_module.Trust {
    var trust: conn_module.Trust = try .init();
    errdefer trust.deinit();
    try trust.addPem(testing.allocator, pem);
    return trust;
}

const good: Identity = .{ .cert = certs.good_cert, .key = certs.good_key };

fn onlyFirstLoopback(a: Io.net.IpAddress) bool {
    return a == .ip4 and std.mem.eql(u8, &a.ip4.bytes, &.{ 127, 0, 0, 1 });
}

fn redirectsAway(_: usize, _: usize, _: Bytes) Reply {
    return .{ .data = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.2:1/\r\nContent-Length: 0\r\n\r\n" };
}

test "only allowed addresses are connected to, also after a redirect" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            {
                var client: Client = .init(testing.allocator, io, .{ .allow = addresses.isPublic });
                defer client.deinit();
                // Refused before anything is sent, so nothing has to listen. "localhost" is judged by what it resolves to.
                for ([_]Bytes{ "http://127.0.0.1:1/", "http://[::1]:1/", "http://[::ffff:127.0.0.1]:1/", "http://localhost:1/", "http://169.254.169.254/latest/", "https://10.0.0.1/" }) |url| {
                    try expectError(error.DisallowedAddress, client.send(a, .{ .url = url }));
                }
                try expectEqual(0, client.dialed.load(.monotonic));
            }
            var server: Server = undefined;
            try server.start(io, redirectsAway, null);
            defer server.stop();
            var client: Client = .init(testing.allocator, io, .{ .allow = onlyFirstLoopback });
            defer client.deinit();
            try expectError(error.DisallowedAddress, client.send(a, .{ .url = try server.url(a, "http", "127.0.0.1", "/") }));
            try expectEqual(1, client.dialed.load(.monotonic));
        }
    }.run);
}

test "TLS: its own root, and refused: another name, expired, unknown root" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            var trust = try trustOf(certs.root);
            defer trust.deinit();
            var other = try trustOf(certs.other_root);
            defer other.deinit();
            for ([_]struct { Identity, *conn_module.Trust, Bytes, ?anyerror }{
                .{ good, &trust, "localhost", null },
                .{ good, &trust, "127.0.0.1", null },
                .{ .{ .cert = certs.wrong_cert, .key = certs.wrong_key }, &trust, "localhost", error.CertificateHostMismatch },
                .{ .{ .cert = certs.wrong_cert, .key = certs.wrong_key }, &trust, "127.0.0.1", error.CertificateHostMismatch },
                .{ .{ .cert = certs.old_cert, .key = certs.old_key }, &trust, "localhost", error.CertificateExpired },
                .{ good, &other, "localhost", error.CertificateIssuerNotFound },
            }) |case| {
                var server: Server = undefined;
                try server.start(io, routes, case[0]);
                defer server.stop();
                var client: Client = .init(testing.allocator, io, .{});
                defer client.deinit();
                client.trust = case[1];
                const url = try server.url(a, "https", case[2], "/target");
                if (case[3]) |refused| {
                    try expectError(refused, client.send(a, .{ .url = url }));
                    try expectEqual(0, server.heard.items.len);
                } else {
                    for (0..2) |_| try expectEqualStrings("arrived", (try get(&client, a, .{ .url = url }))[1]);
                    try expectEqual(1, client.dialed.load(.monotonic));
                    const chunked = try get(&client, a, .{ .url = try server.url(a, "https", case[2], "/chunked") });
                    try expectEqualStrings("abc0123456789", chunked[1]);
                }
            }
            // The roots of the system do not know the root of the tests.
            var server: Server = undefined;
            try server.start(io, routes, good);
            defer server.stop();
            var client: Client = .init(testing.allocator, io, .{});
            defer client.deinit();
            try expectError(error.CertificateIssuerNotFound, client.send(a, .{ .url = try server.url(a, "https", "localhost", "/") }));
        }
    }.run);
}

const MailServer = struct {
    io: Io,
    listener: Io.net.Server,
    implicit: bool,
    /// Slip a reply in behind the answer to STARTTLS.
    inject: bool = false,
    silent: bool = false,
    heard: std.ArrayList(u8) = .empty,

    fn serve(self: *MailServer) Io.Cancelable!void {
        const stream = self.listener.accept(self.io) catch return;
        defer stream.close(self.io);
        self.talk(stream) catch {};
    }

    fn talk(self: *MailServer, stream: Io.net.Stream) !void {
        if (self.silent) try self.io.sleep(.fromSeconds(60), .awake);
        var in: [tls.input_buffer_len]u8 = undefined;
        var out: [tls.output_buffer_len]u8 = undefined;
        var net_reader = stream.reader(self.io, &in);
        var net_writer = stream.writer(self.io, &out);
        var reader: *Io.Reader = &net_reader.interface;
        var writer: *Io.Writer = &net_writer.interface;
        var pair: tls.config.CertKeyPair = try .fromSlice(testing.allocator, certs.good_cert, certs.good_key);
        defer pair.deinit(testing.allocator);
        var session: ?tls.Connection = null;
        defer if (session) |*s| s.deinit();
        var tls_reader: tls.Connection.Reader = undefined;
        var tls_writer: tls.Connection.Writer = undefined;
        var clear_in: [4096]u8 = undefined;
        var clear_out: [1024]u8 = undefined;
        var start = self.implicit;
        var greet = true;
        var data = false;
        while (true) {
            if (start) {
                start = false;
                session = try tls.server(&net_reader.interface, &net_writer.interface, .{ .io = self.io, .gpa = testing.allocator, .auth = &pair });
                tls_reader = session.?.reader(&clear_in);
                tls_writer = session.?.writer(&clear_out);
                reader = &tls_reader.interface;
                writer = &tls_writer.interface;
            }
            if (greet) {
                greet = false;
                try writer.writeAll("220 hi\r\n");
                try writer.flush();
            }
            const line = try reader.takeDelimiterInclusive('\n');
            try self.heard.appendSlice(testing.allocator, line);
            if (data) {
                if (!std.mem.eql(u8, line, ".\r\n")) continue;
                data = false;
                try writer.writeAll("250 queued\r\n");
            } else if (std.mem.startsWith(u8, line, "EHLO")) {
                try writer.writeAll(if (session == null) "250-x\r\n250 STARTTLS\r\n" else "250-x\r\n250 AUTH PLAIN\r\n");
            } else if (std.mem.startsWith(u8, line, "STARTTLS")) {
                try writer.writeAll(if (self.inject) "220 go\r\n250 injected\r\n" else "220 go\r\n");
                start = true;
            } else if (std.mem.startsWith(u8, line, "AUTH")) {
                try writer.writeAll("235 ok\r\n");
            } else if (std.mem.startsWith(u8, line, "DATA")) {
                data = true;
                try writer.writeAll("354 go\r\n");
            } else try writer.writeAll("250 ok\r\n");
            try writer.flush();
        }
    }
};

fn mail(io: Io, a: Allocator, server: *MailServer, trust: *const conn_module.Trust, host: Bytes, timeout: Io.Duration, diag: *smtp.Smtp.Diagnostic) !void {
    var task = try io.concurrent(MailServer.serve, .{server});
    defer task.cancel(io) catch {};
    try smtp_transport.send(testing.allocator, io, a, trust, .{ .host = host, .username = "u", .password = "p" }, .{
        .port = server.listener.socket.address.getPort(),
        .implicit_tls = server.implicit,
        .timeout = timeout,
    }, .{ .from = .{ .address = "s@example.com" }, .to = &.{.{ .address = "r@example.com" }}, .text = "body" }, .{ .date = "d", .boundaries = .{ @splat('m'), @splat('a') }, .id = @splat('i') }, diag);
}

test "SMTP with implicit TLS and with STARTTLS, and what is refused" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            var trust = try trustOf(certs.root);
            defer trust.deinit();
            var other = try trustOf(certs.other_root);
            defer other.deinit();
            const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
            const Case = struct { implicit: bool, inject: bool = false, silent: bool = false, trust: *const conn_module.Trust, fails: ?anyerror = null, message: Bytes = "" };
            for ([_]Case{
                .{ .implicit = true, .trust = &trust },
                .{ .implicit = false, .trust = &trust },
                .{ .implicit = true, .trust = &other, .fails = error.CertificateIssuerNotFound },
                .{ .implicit = false, .trust = &other, .fails = error.Smtp, .message = "smtp: CertificateIssuerNotFound" },
                .{ .implicit = false, .inject = true, .trust = &trust, .fails = error.Smtp, .message = "smtp: data before the TLS handshake" },
                .{ .implicit = false, .silent = true, .trust = &trust, .fails = error.Timeout },
            }) |case| {
                var server: MailServer = .{ .io = io, .listener = try address.listen(io, .{}), .implicit = case.implicit, .inject = case.inject, .silent = case.silent };
                defer server.listener.deinit(io);
                defer server.heard.deinit(testing.allocator);
                var diag: smtp.Smtp.Diagnostic = .{};
                const timeout: Io.Duration = if (case.silent) .fromMilliseconds(100) else .fromSeconds(60);
                const result = mail(io, a, &server, case.trust, "localhost", timeout, &diag);
                if (case.fails) |wanted| {
                    try expectError(wanted, result);
                    if (case.message.len > 0) try expectEqualStrings(case.message, diag.message);
                    try expect(std.mem.find(u8, server.heard.items, "AUTH") == null);
                } else {
                    result catch |err| {
                        std.debug.print("{s}\n", .{diag.message});
                        return err;
                    };
                    try expect(std.mem.find(u8, server.heard.items, "AUTH PLAIN AHUAcA==\r\n") != null);
                    try expect(std.mem.find(u8, server.heard.items, "DATA\r\n") != null);
                }
            }
        }
    }.run);
}

fn twice(gpa: Allocator, io: Io, url: Bytes) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var client: Client = .init(gpa, io, .{});
    defer client.deinit();
    for (0..2) |_| _ = try get(&client, arena.allocator(), .{ .url = url });
}

test "no leak when an allocation fails" {
    try onZio(struct {
        fn run(io: Io, a: Allocator) !void {
            var server: Server = undefined;
            try server.start(io, routes, null);
            defer server.stop();
            const url = try server.url(a, "http", "127.0.0.1", "/gzip");
            try testing.checkAllAllocationFailures(testing.allocator, twice, .{ io, url });
        }
    }.run);
}
