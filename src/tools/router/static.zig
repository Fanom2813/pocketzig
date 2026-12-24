// Ported from: tools/router/event.go FileFS (net/http ServeContent through tools/filesystem/serve.zig)
const std = @import("std");
const Io = std.Io;
const Event = @import("Event.zig");
const content = @import("../filesystem/serve.zig");
const mimetype = @import("../filesystem/mimetype.zig");
const worker = @import("../worker.zig");
const S = []const u8;
const m = std.mem;
const chunk = 32 << 10;
const Open = struct { file: Io.File, size: u64, mod_time: i64, name: S };

/// Go's fs.ValidPath: no leading, trailing or double slash, no "." or ".." element.
pub fn valid(path: S) bool {
    if (m.eql(u8, path, ".")) return true;
    if (m.findScalar(u8, path, 0) != null) return false;
    var it = m.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or m.eql(u8, part, ".") or m.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Runs on the worker. A directory gives its index.html. Links are followed, as by Go's os.DirFS.
fn open(a: m.Allocator, io: Io, root: Io.Dir, path: S) error{ FileNotFound, OutOfMemory }!Open {
    var name = path;
    var stat = root.statFile(io, name, .{}) catch return error.FileNotFound;
    if (stat.kind == .directory) {
        name = try m.concat(a, u8, &.{ path, "/index.html" });
        stat = root.statFile(io, name, .{}) catch return error.FileNotFound;
    }
    // Opening a pipe or a device could hang.
    if (stat.kind != .file) return error.FileNotFound;
    const file = root.openFile(io, name, .{ .allow_directory = false }) catch return error.FileNotFound;
    errdefer file.close(io);
    stat = file.stat(io) catch return error.FileNotFound;
    return .{ .file = file, .size = stat.size, .mod_time = @truncate(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_s)), .name = name };
}

/// Go's mime.TypeByExtension, for what a web app ships.
const types = std.StaticStringMapWithEql(S, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ ".avif", "image/avif" },
    .{ ".css", "text/css; charset=utf-8" },
    .{ ".gif", "image/gif" },
    .{ ".htm", "text/html; charset=utf-8" },
    .{ ".html", "text/html; charset=utf-8" },
    .{ ".ico", "image/vnd.microsoft.icon" },
    .{ ".jpeg", "image/jpeg" },
    .{ ".jpg", "image/jpeg" },
    .{ ".js", "text/javascript; charset=utf-8" },
    .{ ".json", "application/json" },
    .{ ".mjs", "text/javascript; charset=utf-8" },
    .{ ".pdf", "application/pdf" },
    .{ ".png", "image/png" },
    .{ ".svg", "image/svg+xml" },
    .{ ".ttf", "font/ttf" },
    .{ ".txt", "text/plain; charset=utf-8" },
    .{ ".wasm", "application/wasm" },
    .{ ".webp", "image/webp" },
    .{ ".woff", "font/woff" },
    .{ ".woff2", "font/woff2" },
    .{ ".xml", "text/xml; charset=utf-8" },
});

fn readAll(source: Open, io: Io, pool: Io, buf: []u8, offset: u64) Event.Error!void {
    var read = pool.concurrent(Io.File.readPositionalAll, .{ source.file, io, buf, offset }) catch return error.Internal;
    if ((read.await(pool) catch return error.ReadFailed) != buf.len) return error.ReadFailed;
}

/// Appends a part of the file to the answer. `buf` holds all of it, or the answer goes to `e.sink`.
fn copy(e: *Event, source: Open, io: Io, pool: Io, buf: []u8, start: u64, length: u64) Event.Error!void {
    var done: u64 = 0;
    while (done < length) {
        const n: usize = @truncate(@min(buf.len, length - done)); // no more than buf.len
        try readAll(source, io, pool, buf[0..n], start + done);
        try e.write(buf[0..n]);
        done += n;
    }
}

pub fn serve(e: *Event, dir: Io.Dir, path: S) Event.Error!void {
    return serveWith(e, dir, path, null);
}

fn confined(a: m.Allocator, io: Io, root: Io.Dir, path: S, comptime resolver: type) error{ FileNotFound, OutOfMemory }!Open {
    var name = path;
    var file = resolver.open(a, io, root, name) catch return error.FileNotFound;
    var stat = file.stat(io) catch {
        file.close(io);
        return error.FileNotFound;
    };
    if (stat.kind == .directory) {
        file.close(io);
        name = try m.concat(a, u8, &.{ path, "/index.html" });
        file = resolver.open(a, io, root, name) catch return error.FileNotFound;
        stat = file.stat(io) catch {
            file.close(io);
            return error.FileNotFound;
        };
    }
    errdefer file.close(io);
    if (stat.kind != .file) return error.FileNotFound;
    return .{ .file = file, .size = stat.size, .mod_time = @truncate(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_s)), .name = name };
}

pub fn serveWith(e: *Event, dir: Io.Dir, path: S, comptime resolver: ?type) Event.Error!void {
    const OpenFile = struct {
        fn run(a: m.Allocator, io_: Io, root: Io.Dir, name: S) error{ FileNotFound, OutOfMemory }!Open {
            if (resolver) |r| return confined(a, io_, root, name, r);
            return open(a, io_, root, name);
        }
    };
    const io = e.io orelse return error.Internal;
    const pool = worker.io(io);
    if (!valid(path)) return e.notFoundError("File not found", .none);
    var task = pool.concurrent(OpenFile.run, .{ e.arena, io, dir, path }) catch return error.Internal;
    const source = task.await(pool) catch |err| switch (err) {
        error.FileNotFound => return e.notFoundError("File not found", .none),
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer source.file.close(io);

    var content_type = e.responseHeader("Content-Type");
    if (content_type.len == 0) content_type = types.get(std.fs.path.extension(source.name)) orelse blk: {
        const head = try e.arena.alloc(u8, @truncate(@min(source.size, mimetype.read_limit))); // at most read_limit
        try readAll(source, io, pool, head, 0);
        break :blk mimetype.detect(head).mime;
    };
    var request: content.Request = .{
        .head = m.eql(u8, e.method, "HEAD"),
        .range = e.requestHeader("Range"),
        .if_range = e.requestHeader("If-Range"),
        .if_match = e.requestHeader("If-Match"),
        .if_none_match = e.requestHeader("If-None-Match"),
        .if_modified_since = e.requestHeader("If-Modified-Since"),
        .if_unmodified_since = e.requestHeader("If-Unmodified-Since"),
    };
    if (m.findScalar(u8, request.range, ',') != null) io.random(&request.boundary_random);
    const answer = content.serve(e.arena, .{ .content_type = content_type, .size = source.size, .mod_time = source.mod_time }, "", "", request) catch return error.OutOfMemory;
    for (answer.headers) |h| {
        // Those of stored uploads, which FileFS does not send.
        if (m.eql(u8, h.name, "Content-Disposition") or m.eql(u8, h.name, "Content-Security-Policy") or m.eql(u8, h.name, "Cache-Control")) continue;
        if (h.if_missing and e.responseHeader(h.name).len != 0) continue;
        try e.header(h.name, h.value);
    }
    // ServeContent replaces the type for several ranges and for its error text.
    e.noContent(@truncate(answer.status)); // 200 to 416
    if (answer.message.len != 0) return if (request.head) {} else e.write(answer.message);
    if (request.head or (answer.status != 200 and answer.status != 206)) return;

    var total = answer.length;
    // A large answer of a real request goes out piece by piece; anything else is collected.
    if (e.response != null and total > chunk) try e.flush();
    if (e.sink == null) {
        var out: std.Io.Writer.Allocating = try .initCapacity(e.arena, std.math.cast(usize, total) orelse return error.TooLarge);
        e.sink = &out.writer;
        defer e.sink = null;
        try body(e, source, io, pool, answer, @truncate(@min(total, chunk))); // at most chunk
        e.sink = null;
        return e.write(out.written());
    }
    total = @min(total, chunk);
    try body(e, source, io, pool, answer, @truncate(total)); // at most chunk
}

fn body(e: *Event, source: Open, io: Io, pool: Io, answer: content.Response, size: usize) Event.Error!void {
    const buf = try e.arena.alloc(u8, size);
    if (answer.parts.len == 0) return copy(e, source, io, pool, buf, answer.start, answer.length);
    for (answer.parts) |part| {
        try e.write(part.head);
        try copy(e, source, io, pool, buf, part.start, part.length);
    }
    try e.write(answer.tail);
}

test "EventFileFS" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "sub1", .default_dir);
    try tmp.dir.createDir(io, "sub2", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "index" });
    try tmp.dir.writeFile(io, .{ .sub_path = "test.txt", .data = "test" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub1/index.html", .data = "sub1 index" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub2/test.txt", .data = "sub2 test" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { S, S }{
        .{ "", "" },               .{ "missing", "" }, .{ "test.txt", "test" },
        .{ "sub1", "sub1 index" }, .{ "sub2", "" },    .{ "sub2/test.txt", "sub2 test" },
    }) |tc| {
        var e: Event = .{ .arena = arena.allocator(), .io = io };
        if (tc[1].len == 0) {
            try std.testing.expectError(error.Api, e.fileFS(tmp.dir, tc[0]));
        } else {
            try e.fileFS(tmp.dir, tc[0]);
            try std.testing.expectEqualStrings(try e.arena.print("{d}", .{tc[1].len}), e.responseHeader("Content-Length"));
        }
        try std.testing.expectEqualStrings(tc[1], e.output);
    }
}

test "EventFileFS: types, ranges, conditions and paths" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.css", .data = "0123456789" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { S, S, S, u10, S }{
        .{ "GET", "", "", 200, "0123456789" },
        .{ "HEAD", "", "", 200, "" },
        .{ "GET", "Range", "bytes=2-4", 206, "234" },
        .{ "GET", "Range", "bytes=-3", 206, "789" },
        .{ "GET", "Range", "bytes=20-", 416, "invalid range: failed to overlap\n" },
        .{ "GET", "If-Modified-Since", "Fri, 01 Jan 2100 00:00:00 GMT", 304, "" },
        .{ "GET", "If-Unmodified-Since", "Thu, 01 Jan 1980 00:00:00 GMT", 412, "" },
    }) |tc| {
        var e: Event = .{ .arena = a, .io = io, .method = tc[0], .incoming = try a.dupe(Event.Pair, &.{.{ .key = tc[1], .value = tc[2] }}) };
        try e.fileFS(tmp.dir, "a.css");
        try std.testing.expectEqual(tc[3], e.status());
        try std.testing.expectEqualStrings(tc[4], e.output);
        if (tc[3] == 200) try std.testing.expectEqualStrings("text/css; charset=utf-8", e.responseHeader("Content-Type"));
        try std.testing.expectEqualStrings("", e.responseHeader("Content-Disposition"));
    }
    var e: Event = .{ .arena = a, .io = io, .incoming = &.{.{ .key = "Range", .value = "bytes=0-1,5-6" }} };
    try e.fileFS(tmp.dir, "a.css");
    try std.testing.expect(m.startsWith(u8, e.responseHeader("Content-Type"), "multipart/byteranges; boundary="));
    try std.testing.expectEqualStrings(try a.print("{d}", .{e.output.len}), e.responseHeader("Content-Length"));
    try std.testing.expect(m.find(u8, e.output, "Content-Range: bytes 5-6/10\r\nContent-Type: text/css; charset=utf-8\r\n\r\n56\r\n--") != null);
    for ([_]S{ "../a.css", "/a.css", "a.css/", "x//a.css", "a.css\x00" }) |path| {
        var other: Event = .{ .arena = a, .io = io };
        try std.testing.expectError(error.Api, other.fileFS(tmp.dir, path));
    }
}
