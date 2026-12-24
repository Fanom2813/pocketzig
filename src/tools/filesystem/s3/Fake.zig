//! For tests: an S3 that keeps one bucket in memory, behind the HTTP client interface. It answers what the
//! driver asks for short uploads: PUT, copy, GET with a range, HEAD, DELETE and ListObjectsV2 with paging.
//! The exact requests are tested with mock.zig.
const Fake = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const http = @import("http.zig");
const escape = @import("escape.zig");
const xml = @import("xml.zig");
const Header = http.Header;
const Bytes = []const u8;

const Object = struct { content: Bytes, content_type: Bytes, metadata: []const Header };

/// Holds the objects; nothing is freed before `deinit`.
arena: std.heap.ArenaAllocator,
objects: std.StringArrayHashMapUnmanaged(Object) = .empty,
/// The most entries of one page of a list.
page_size: usize = 1000,
requests: usize = 0,
/// Responses that were not closed.
open: i32 = 0,
/// Fails every request with this status.
status: ?u16 = null,

pub fn init(gpa: Allocator) Fake {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(fake: *Fake) void {
    fake.arena.deinit();
}

pub fn client(fake: *Fake) http.Client {
    return .{ .ctx = fake, .send = send };
}

pub fn put(fake: *Fake, key: Bytes, content: Bytes, content_type: Bytes, metadata: []const Header) !void {
    const a = fake.arena.allocator();
    const copied = try a.alloc(Header, metadata.len);
    for (metadata, copied) |from, *to| to.* = .{ .name = try a.dupe(u8, from.name), .value = try a.dupe(u8, from.value) };
    try fake.objects.put(a, try a.dupe(u8, key), .{ .content = try a.dupe(u8, content), .content_type = try a.dupe(u8, content_type), .metadata = copied });
}

fn send(ctx: *anyopaque, arena: Allocator, request: http.Request) anyerror!http.Response {
    const fake: *Fake = @ptrCast(@alignCast(ctx));
    fake.requests += 1;
    const body: Bytes = if (request.body) |reader| try reader.allocRemaining(arena, .unlimited) else "";
    if (fake.status) |status| return fake.answer(arena, status, &.{}, "<Error><Code>Broken</Code></Error>");

    const after_scheme = request.url[std.mem.find(u8, request.url, "://").? + 3 ..]; // Signed, so it has one.
    const slash = std.mem.findScalar(u8, after_scheme, '/') orelse return error.InvalidUrl;
    const path, const query = std.mem.cutScalar(u8, after_scheme[slash + 1 ..], '?') orelse .{ after_scheme[slash + 1 ..], "" };
    const key = try escape.unescape(arena, path, false);
    if (key.len == 0 and request.method == .GET) return fake.list(arena, query);

    switch (request.method) {
        .PUT => {
            if (http.find(request.headers, "x-amz-copy-source")) |source| {
                const from = try escape.unescape(arena, source, false);
                const source_key = from[(std.mem.findScalar(u8, from, '/') orelse return error.InvalidUrl) + 1 ..];
                const found = fake.objects.get(source_key) orelse return fake.answer(arena, 404, &.{}, "<Error><Code>NoSuchKey</Code></Error>");
                try fake.put(key, found.content, found.content_type, found.metadata);
                return fake.answer(arena, 200, &.{}, "<CopyObjectResult></CopyObjectResult>");
            }
            var metadata: std.ArrayList(Header) = .empty;
            for (request.headers) |header| {
                if (std.ascii.startsWithIgnoreCase(header.name, "x-amz-meta-")) try metadata.append(arena, .{ .name = header.name["x-amz-meta-".len..], .value = header.value });
            }
            try fake.put(key, body, http.find(request.headers, "content-type") orelse "", metadata.items);
            return fake.answer(arena, 200, &.{}, "");
        },
        .DELETE => {
            _ = fake.objects.orderedRemove(key);
            return fake.answer(arena, 204, &.{}, "");
        },
        .GET, .HEAD => {
            const found = fake.objects.get(key) orelse
                return fake.answer(arena, 404, &.{}, if (request.method == .HEAD) "" else "<Error><Code>NoSuchKey</Code></Error>");
            var digest: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(found.content, &digest, .{});
            var content = found.content;
            var headers: std.ArrayList(Header) = .empty;
            var status: u16 = 200;
            if (http.find(request.headers, "range")) |range| {
                const from, const to = std.mem.cutScalar(u8, range["bytes=".len..], '-') orelse return error.InvalidRange;
                const start = try std.fmt.parseInt(usize, from, 10);
                if (start >= found.content.len) return fake.answer(arena, 416, &.{}, "");
                const end = if (to.len == 0) found.content.len else @min(found.content.len, try std.fmt.parseInt(usize, to, 10) + 1);
                content = found.content[start..end];
                status = 206;
                try headers.append(arena, .{ .name = "Content-Range", .value = try arena.print("bytes {d}-{d}/{d}", .{ start, end - 1, found.content.len }) });
            }
            try headers.appendSlice(arena, &.{
                .{ .name = "Content-Type", .value = try arena.dupe(u8, found.content_type) },
                .{ .name = "Content-Length", .value = try arena.print("{d}", .{content.len}) },
                .{ .name = "ETag", .value = try arena.print("\"{x}\"", .{&digest}) },
                .{ .name = "Last-Modified", .value = "Mon, 01 Feb 2025 03:04:05 GMT" },
            });
            for (found.metadata) |item| {
                try headers.append(arena, .{ .name = try arena.print("x-amz-meta-{s}", .{item.name}), .value = try arena.dupe(u8, item.value) });
            }
            return fake.answer(arena, status, headers.items, if (request.method == .HEAD) "" else try arena.dupe(u8, content));
        },
        else => return error.UnknownRequest,
    }
}

fn list(fake: *Fake, arena: Allocator, query: Bytes) !http.Response {
    var prefix: Bytes = "";
    var after: Bytes = "";
    var limit = fake.page_size;
    var parts = std.mem.splitScalar(u8, query, '&');
    while (parts.next()) |part| {
        const name, const raw = std.mem.cutScalar(u8, part, '=') orelse .{ part, "" };
        const value = try escape.unescape(arena, raw, true);
        if (std.mem.eql(u8, name, "prefix")) prefix = value;
        if (std.mem.eql(u8, name, "continuation-token")) after = value;
        if (std.mem.eql(u8, name, "max-keys")) limit = @min(limit, try std.fmt.parseInt(usize, value, 10));
    }
    var keys: std.ArrayList(Bytes) = .empty;
    for (fake.objects.keys()) |key| {
        if (std.mem.startsWith(u8, key, prefix) and (after.len == 0 or std.mem.lessThan(u8, after, key))) try keys.append(arena, key);
    }
    std.mem.sort(Bytes, keys.items, {}, struct {
        fn less(_: void, a: Bytes, b: Bytes) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "<ListBucketResult>");
    for (keys.items[0..@min(limit, keys.items.len)]) |key| {
        try out.appendSlice(arena, "<Contents><Key>");
        try xml.escape(&out, arena, key);
        try out.print(arena, "</Key><LastModified>2025-02-01T03:04:05.000Z</LastModified><Size>{d}</Size></Contents>", .{fake.objects.get(key).?.content.len}); // One of its keys.
    }
    if (keys.items.len > limit) {
        try out.appendSlice(arena, "<NextContinuationToken>");
        try xml.escape(&out, arena, keys.items[limit - 1]);
        try out.appendSlice(arena, "</NextContinuationToken>");
    }
    try out.appendSlice(arena, "</ListBucketResult>");
    return fake.answer(arena, 200, &.{}, out.items);
}

fn answer(fake: *Fake, arena: Allocator, status: u16, headers: []const Header, body: Bytes) !http.Response {
    const reader = try arena.create(std.Io.Reader);
    reader.* = .fixed(body);
    fake.open += 1;
    return .{ .status = status, .headers = headers, .body = reader, .ctx = fake, .release = release };
}

fn release(ctx: ?*anyopaque) void {
    const fake: *Fake = @ptrCast(@alignCast(ctx.?)); // `answer` sets it.
    fake.open -= 1;
}
