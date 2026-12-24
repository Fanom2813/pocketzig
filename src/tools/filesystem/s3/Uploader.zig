// Ported from: tools/filesystem/internal/s3blob/s3/uploader.go
//! An upload of a stream of unknown length: one PUT when it is shorter than a part, else a multipart upload
//! with up to `max_concurrency` parts on the way. Each worker has one part buffer that it uses again, so
//! the memory is at most `max_concurrency * min_part_size`.
const Uploader = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const S3 = @import("S3.zig");
const escape = @import("escape.zig");
const xml = @import("xml.zig");
const Header = S3.http.Header;
const Bytes = []const u8;

const default_concurrency = 5;
const default_part_size = 6 << 20;

s3: *const S3,
/// Must be thread safe. Holds the part buffers and the requests of the workers.
gpa: Allocator,
key: Bytes,
payload: *std.Io.Reader,
/// The names without "x-amz-meta-".
metadata: []const Header = &.{},
/// 0 or less: 5.
max_concurrency: i32 = 0,
/// 0: 6 MiB.
min_part_size: usize = 0,
used: bool = false,

const Part = struct { number: u32, etag: Bytes };

/// `call.headers` go on every request. The caller does not use `call` elsewhere meanwhile.
pub fn upload(u: *Uploader, call: *S3.Call) !void {
    if (u.used) return error.UsedUploader;
    if (u.key.len == 0) return error.MissingKey;
    if (u.max_concurrency <= 0) u.max_concurrency = default_concurrency;
    if (u.min_part_size == 0) u.min_part_size = default_part_size;

    // The first part grows up to a whole one, so that a small upload needs a small buffer.
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(u.gpa);
    while (buffer.items.len < u.min_part_size) {
        const wanted = @min(u.min_part_size, @max(buffer.items.len *| 2, 64 * 1024));
        try buffer.ensureTotalCapacityPrecise(u.gpa, wanted);
        const free = buffer.allocatedSlice()[buffer.items.len..wanted];
        const len = try u.payload.readSliceShort(free);
        buffer.items.len += len;
        if (len < free.len) return u.single(call, buffer.items);
    }

    call.stage = "multipart init error: ";
    const id = try u.init(call);
    call.stage = "multipart upload error: ";
    var shared: Shared = .{ .uploader = u, .call = call, .id = id };
    defer shared.parts.deinit(u.gpa);
    shared.run(buffer.items);
    if (shared.failure) |err| return u.abort(call, id, err);
    call.stage = "multipart complete error: ";
    u.complete(call, id, shared.parts.items) catch |err| return u.abort(call, id, err);
    call.stage = "";
}

/// The metadata and the length as headers.
fn headers(u: *Uploader, arena: Allocator, length: ?usize) ![]const Header {
    var list: std.ArrayList(Header) = .empty;
    if (length) |len| try list.append(arena, .{ .name = "Content-Length", .value = try arena.print("{d}", .{len}) });
    for (u.metadata) |item| {
        try list.append(arena, .{ .name = try arena.print("x-amz-meta-{s}", .{item.name}), .value = item.value });
    }
    return list.items;
}

fn single(u: *Uploader, call: *S3.Call, content: Bytes) !void {
    var body: std.Io.Reader = .fixed(content);
    const response = try u.s3.signAndSend(call, .{
        .method = .PUT,
        .url = try u.s3.url(call.arena, u.key),
        .headers = try u.headers(call.arena, content.len),
        .body = &body,
        .content_length = content.len,
    });
    response.close();
}

fn init(u: *Uploader, call: *S3.Call) !Bytes {
    const arena = call.arena;
    const response = try u.s3.signAndSend(call, .{
        .method = .POST,
        .url = try u.s3.url(arena, try arena.print("{s}?uploads", .{u.key})),
        .headers = try u.headers(arena, null),
    });
    defer response.close();
    var reader: xml.Reader = .{ .arena = arena, .rest = try response.body.allocRemaining(arena, .limited(64 * 1024)) };
    if (!std.mem.eql(u8, try reader.root(), "InitiateMultipartUploadResult")) return error.XmlSyntax;
    var id: Bytes = "";
    while (try reader.child()) |name| {
        if (std.mem.eql(u8, name, "UploadId")) id = try reader.text() else try reader.skip();
    }
    return id;
}

/// What the workers share. Everything below `mutex` is guarded by it, and so is the arena of the call.
const Shared = struct {
    uploader: *Uploader,
    call: *S3.Call,
    id: Bytes,
    mutex: std.Io.Mutex = .init,
    parts: std.ArrayList(Part) = .empty,
    last_number: u32 = 1,
    /// The payload has ended.
    ended: bool = false,
    failure: ?anyerror = null,
    /// A worker was canceled.
    canceled: bool = false,

    /// Sends the first part and all that follow. Returns when every worker is done.
    fn run(shared: *Shared, first: []u8) void {
        const u = shared.uploader;
        const io = u.s3.io;
        var group: std.Io.Group = .init;
        var workers: i32 = 1;
        while (workers < u.max_concurrency) : (workers += 1) {
            // Without threads the one worker here does it all.
            group.concurrent(io, work, .{ shared, null }) catch break;
        }
        shared.work(first);
        // A cancellation that reached the worker of this task is used up: `await` would not pass it on.
        shared.mutex.lockUncancelable(io);
        const canceled = shared.canceled;
        shared.mutex.unlock(io);
        if (canceled) group.cancel(io) else group.await(io) catch |err| shared.fail(err, null);
    }

    fn work(shared: *Shared, first: ?[]u8) void {
        const u = shared.uploader;
        var arena: std.heap.ArenaAllocator = .init(u.gpa);
        defer arena.deinit();
        var own: ?[]u8 = null;
        defer if (own) |buffer| u.gpa.free(buffer);
        const buffer = first orelse buffer: {
            if (shared.finished()) return;
            own = u.gpa.alloc(u8, u.min_part_size) catch |err| return shared.fail(err, null);
            break :buffer own.?; // Set in the line above.
        };
        var number: u32 = 1;
        var len: usize = if (first != null) buffer.len else 0;
        while (true) {
            if (len == 0) {
                const next = shared.read(buffer) orelse return;
                number = next.number;
                len = next.len;
            }
            _ = arena.reset(.retain_capacity);
            var call: S3.Call = .{ .arena = arena.allocator(), .headers = shared.call.headers };
            shared.send(&call, number, buffer[0..len]) catch |err| return shared.fail(err, call);
            len = 0;
        }
    }

    fn finished(shared: *Shared) bool {
        const io = shared.uploader.s3.io;
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        return shared.ended or shared.failure != null;
    }

    /// The next part of the payload; null when there is none or another worker failed.
    fn read(shared: *Shared, buffer: []u8) ?struct { number: u32, len: usize } {
        const u = shared.uploader;
        shared.mutex.lockUncancelable(u.s3.io);
        defer shared.mutex.unlock(u.s3.io);
        if (shared.ended or shared.failure != null) return null;
        const len = u.payload.readSliceShort(buffer) catch |err| {
            shared.failure = err;
            return null;
        };
        shared.ended = len < buffer.len;
        if (len == 0) return null;
        shared.last_number += 1;
        return .{ .number = shared.last_number, .len = len };
    }

    fn send(shared: *Shared, call: *S3.Call, number: u32, content: []const u8) !void {
        const u = shared.uploader;
        const arena = call.arena;
        var target: std.ArrayList(u8) = .empty;
        try target.print(arena, "{s}?partNumber={d}&uploadId=", .{ u.key, number });
        try escape.append(&target, arena, shared.id, .query);
        var body: std.Io.Reader = .fixed(content);
        const response = try u.s3.signAndSend(call, .{
            .method = .PUT,
            .url = try u.s3.url(arena, target.items),
            .headers = &.{.{ .name = "Content-Length", .value = try arena.print("{d}", .{content.len}) }},
            .body = &body,
            .content_length = content.len,
        });
        defer response.close();

        shared.mutex.lockUncancelable(u.s3.io);
        defer shared.mutex.unlock(u.s3.io);
        const etag = try shared.call.arena.dupe(u8, response.header("ETag") orelse "");
        try shared.parts.append(u.gpa, .{ .number = number, .etag = etag });
    }

    /// The first failure is the one that is reported.
    fn fail(shared: *Shared, err: anyerror, call: ?S3.Call) void {
        const io = shared.uploader.s3.io;
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        if (err == error.Canceled) shared.canceled = true;
        if (shared.failure != null) return;
        shared.failure = err;
        const from = call orelse return;
        const response = from.response_error orelse return;
        // Out of the arena of the worker.
        const arena = shared.call.arena;
        shared.call.response_error = .{
            .status = response.status,
            .code = arena.dupe(u8, response.code) catch "",
            .message = arena.dupe(u8, response.message) catch "",
            .request_id = arena.dupe(u8, response.request_id) catch "",
            .resource = arena.dupe(u8, response.resource) catch "",
            .raw = arena.dupe(u8, response.raw) catch "",
        };
        shared.call.xml_error = arena.dupe(u8, from.xml_error) catch "";
    }
};

fn complete(u: *Uploader, call: *S3.Call, id: Bytes, parts: []Part) !void {
    u.used = true;
    const arena = call.arena;
    std.mem.sort(Part, parts, {}, struct {
        fn less(_: void, a: Part, b: Part) bool {
            return a.number < b.number;
        }
    }.less);
    var document: std.ArrayList(u8) = .empty;
    try document.appendSlice(arena, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<CompleteMultipartUpload>");
    for (parts) |part| {
        try document.appendSlice(arena, "<Part><ETag>");
        try xml.escape(&document, arena, part.etag);
        try document.print(arena, "</ETag><PartNumber>{d}</PartNumber></Part>", .{part.number});
    }
    try document.appendSlice(arena, "</CompleteMultipartUpload>");

    var body: std.Io.Reader = .fixed(document.items);
    const response = try u.s3.signAndSend(call, .{
        .method = .POST,
        .url = try u.s3.url(arena, try u.withId(arena, id)),
        .body = &body,
        .content_length = document.items.len,
    });
    defer response.close();
    // S3 may answer 200 and say in the body that it failed.
    const buffer = try arena.alloc(u8, 64 * 1024);
    const raw = buffer[0..try response.body.readSliceShort(buffer)];
    if (raw.len == 0) return;
    var failed: S3.ResponseError = .{ .status = response.status, .raw = raw };
    const root = S3.readError(arena, raw, &failed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (root != null) return;
    call.response_error = failed;
    call.xml_error = "";
    return error.S3Response;
}

fn withId(u: *Uploader, arena: Allocator, id: Bytes) !Bytes {
    var target: std.ArrayList(u8) = .empty;
    try target.print(arena, "{s}?uploadId=", .{u.key});
    try escape.append(&target, arena, id, .query);
    return target.items;
}

/// Tells S3 to drop the parts, also when the upload was canceled. Gives back `cause`.
fn abort(u: *Uploader, call: *S3.Call, id: Bytes, cause: anyerror) anyerror {
    u.used = true;
    const io = u.s3.io;
    const before = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(before);
    var other: S3.Call = .{ .arena = call.arena, .headers = call.headers };
    u.delete(&other, id) catch |err| {
        call.abort_error = other.message(err) catch @errorName(err);
    };
    return cause;
}

fn delete(u: *Uploader, call: *S3.Call, id: Bytes) !void {
    const response = try u.s3.signAndSend(call, .{ .method = .DELETE, .url = try u.s3.url(call.arena, try u.withId(call.arena, id)) });
    response.close();
}
