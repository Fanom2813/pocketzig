// Partial port of: apis/serve.go (the route of the Admin UI), apis/base.go (Static, for embedded files;
// missing: range requests)
//! The Admin UI under `/_/`, from the table that `pack.zig` makes. A file is sent as it lies in the program:
//! compressed to who accepts gzip, else decompressed while it is written. Unlike PocketBase there is an ETag.
const std = @import("std");
const flate = std.compress.flate;
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const Bytes = []const u8;

pub const route = "/_/{path...}";

const content_security_policy = "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' http://127.0.0.1:* https://tile.openstreetmap.org data: blob:; connect-src 'self' http://127.0.0.1:* https://nominatim.openstreetmap.org; script-src 'self' http://127.0.0.1:*; frame-ancestors 'none'";

/// The file `assets/index*.css`, "" unless there is exactly one.
pub fn stylesheet(files: anytype) Bytes {
    var found: Bytes = "";
    for (files) |file| {
        if (!std.mem.startsWith(u8, file.path, "assets/index") or !std.mem.endsWith(u8, file.path, ".css")) continue;
        if (found.len != 0) return "";
        found = file.path;
    }
    return found;
}

/// The handler of `route`. `files` is `files` of the generated module.
pub fn handler(comptime files: anytype) Router.Handler {
    return struct {
        fn serve(e: *Event) Event.Error!void {
            try e.set("__skipSuccessActivityLogger", .{ .bool = true });
            const path = try e.pathValue("path");
            const dev = if (e.api) |a| a.app.shared.dev else false;
            if (!dev and path.len != 0 and e.responseHeader("Cache-Control").len == 0)
                try e.header("Cache-Control", "max-age=1209600, stale-while-revalidate=86400");
            if (e.responseHeader("Content-Security-Policy").len == 0)
                try e.header("Content-Security-Policy", content_security_policy);
            try e.addHeader("Vary", "Accept-Encoding");

            const trimmed = std.mem.trim(u8, path, "/");
            const slash = std.mem.endsWith(u8, e.path, "/");
            var directory = trimmed.len == 0;
            var found: ?usize = null;
            for (&files, 0..) |*file, i| {
                if (std.mem.eql(u8, file.path, trimmed)) found = i;
                if (!directory and file.path.len > trimmed.len and file.path[trimmed.len] == '/' and
                    std.mem.startsWith(u8, file.path, trimmed)) directory = true;
            }
            if (found == null and !directory) return e.notFoundError("File not found", .none);
            if (directory and !slash) return redirect(e, try e.arena.print("{s}/", .{e.path}));
            if (!directory and slash) return redirect(e, std.mem.trimEnd(u8, e.path, "/"));
            if (!directory and std.mem.endsWith(u8, e.path, "index.html"))
                return redirect(e, e.path[0 .. e.path.len - "index.html".len]);
            if (directory) {
                const index = if (trimmed.len == 0) "index.html" else try e.arena.print("{s}/index.html", .{trimmed});
                for (&files, 0..) |*file, i| {
                    if (std.mem.eql(u8, file.path, index)) found = i;
                }
            }
            const file = &files[found orelse return e.notFoundError("File not found", .none)];
            return send(e, file.mime, file.etag, file.bytes, file.gzip);
        }
    }.serve;
}

fn redirect(e: *Event, path: Bytes) Event.Error!void {
    // Never to another host.
    try e.redirect(301, try e.arena.print("/{s}", .{std.mem.trimStart(u8, path, "/\\")}));
}

fn send(e: *Event, mime: Bytes, etag: Bytes, bytes: Bytes, gzip: bool) Event.Error!void {
    const encoded = gzip and std.mem.find(u8, e.requestHeader("Accept-Encoding"), "gzip") != null;
    // The two forms of a file are two entities.
    const tag = if (encoded) try e.arena.print("{s}-gzip\"", .{etag[0 .. etag.len - 1]}) else etag;
    try e.header("ETag", tag);
    if (std.mem.find(u8, e.requestHeader("If-None-Match"), tag) != null) return e.noContent(304);
    if (encoded) try e.header("Content-Encoding", "gzip");
    if (encoded or !gzip) return e.blob(200, mime, bytes);

    if (e.responseHeader("Content-Type").len == 0) try e.header("Content-Type", mime);
    e.noContent(200);
    if (std.mem.eql(u8, e.method, "HEAD")) return;
    var input: std.Io.Reader = .fixed(bytes);
    var stream: flate.Decompress = .init(&input, .gzip, try e.arena.alloc(u8, flate.max_window_len));
    // Without a connection, as in tests, the answer is collected.
    if (e.response != null) try e.flush();
    if (e.sink) |sink| {
        _ = stream.reader.streamRemaining(sink) catch return error.WriteFailed;
    } else try e.write(stream.reader.allocRemaining(e.arena, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Internal,
    });
}

// A table as pack.zig writes it. `hello` is "hello" in gzip.
const testing = std.testing;
const hello = [_]u8{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00, 0x86, 0xa6, 0x10, 0x36, 5, 0, 0, 0 };
const TestFile = struct { path: Bytes, mime: Bytes, etag: Bytes, bytes: Bytes, gzip: bool };
const test_files = [_]TestFile{
    .{ .path = "assets/a.js", .mime = "text/javascript; charset=utf-8", .etag = "\"aa\"", .bytes = &hello, .gzip = true },
    .{ .path = "index.html", .mime = "text/html; charset=utf-8", .etag = "\"bb\"", .bytes = "<html>", .gzip = false },
};

test "the files of the Admin UI, their headers, redirects and encodings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var router: Router = .{ .arena = a };
    _ = try router.get(route, handler(test_files));
    const mux = try router.buildMux();
    const Case = struct { path: Bytes, header: [2]Bytes = .{ "", "" }, status: u10, body: Bytes = "", location: Bytes = "" };
    for ([_]Case{
        .{ .path = "/_/", .status = 200, .body = "<html>" },
        .{ .path = "/_/index.html", .status = 301, .location = "/_/" },
        .{ .path = "/_/assets", .status = 301, .location = "/_/assets/" },
        .{ .path = "/_/assets/a.js/", .status = 301, .location = "/_/assets/a.js" },
        .{ .path = "/_/assets/a.js", .status = 200, .body = "hello" },
        .{ .path = "/_/assets/a.js", .header = .{ "Accept-Encoding", "br, gzip" }, .status = 200, .body = &hello },
        .{ .path = "/_/assets/a.js", .header = .{ "If-None-Match", "\"aa\"" }, .status = 304 },
        .{ .path = "/_/missing", .status = 404 },
    }) |case| {
        errdefer std.debug.print("case {s} {s}\n", .{ case.path, case.header[0] });
        var e: Event = .{ .arena = a, .method = "GET", .path = case.path, .incoming = try a.dupe(Event.Pair, &.{.{ .key = case.header[0], .value = case.header[1] }}) };
        try mux.serve(&e, null);
        try testing.expectEqual(case.status, e.status());
        if (case.status != 404) try testing.expectEqualStrings(case.body, e.output);
        try testing.expectEqualStrings(case.location, e.responseHeader("Location"));
    }
}
