// Partial port of: tools/filesystem/internal/s3blob/s3blob.go (missing: the writer with its pipe, `upload` reads the content itself; Close, there is nothing to close)
//! S3 as the blob driver of PocketBase: the keys and metadata are escaped as gocloud.dev does it.
const Driver = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const DateTime = @import("../../types/DateTime.zig");
const S3 = @import("S3.zig");
const Uploader = @import("Uploader.zig");
const escape = @import("escape.zig");
const Header = S3.http.Header;
const Bytes = []const u8;

const default_page_size = 1000;

s3: *const S3,

pub fn init(s3: *const S3) !Driver {
    if (s3.bucket.len == 0) return error.MissingBucket;
    if (s3.endpoint.len == 0) return error.MissingEndpoint;
    if (s3.region.len == 0) return error.MissingRegion;
    return .{ .s3 = s3 };
}

/// NormalizeError: every "there is no such thing" of S3 is error.NotFound.
pub fn normalizeError(err: anyerror, response: ?S3.ResponseError) anyerror {
    if (err != error.S3Response) return err;
    const found = response orelse return err;
    if (found.status == 404) return error.NotFound;
    for ([_]Bytes{ "NoSuchBucket", "NoSuchKey", "NotFound" }) |code| {
        if (std.mem.eql(u8, found.code, code)) return error.NotFound;
    }
    return err;
}

fn isControlOrUpDir(text: Bytes, i: usize) bool {
    if (text[i] < 32) return true;
    return i > 1 and text[i] == '/' and text[i - 1] == '.' and text[i - 2] == '.';
}

fn escapeKey(arena: Allocator, key: Bytes) !Bytes {
    return escape.hex(arena, key, isControlOrUpDir);
}

pub const ListOptions = struct {
    prefix: Bytes = "",
    delimiter: Bytes = "",
    /// 0: 1000.
    page_size: i64 = 0,
    page_token: Bytes = "",
};

pub const Entry = struct {
    key: Bytes,
    /// Zero for a directory.
    mod_time: DateTime = .{},
    size: i64 = 0,
    md5: ?[16]u8 = null,
    is_dir: bool = false,
};

pub const Page = struct {
    objects: []const Entry,
    /// Empty: this was the last page.
    next_page_token: Bytes,
};

pub fn listPaged(driver: Driver, call: *S3.Call, options: ListOptions) !Page {
    const arena = call.arena;
    const result = try driver.s3.listObjects(call, .{
        .max_keys = if (options.page_size == 0) default_page_size else options.page_size,
        .continuation_token = options.page_token,
        .prefix = try escapeKey(arena, options.prefix),
        .delimiter = try escapeKey(arena, options.delimiter),
    });
    const objects = try arena.alloc(Entry, result.contents.len + result.common_prefixes.len);
    for (result.contents, objects[0..result.contents.len]) |content, *object| {
        object.* = .{
            .key = try escape.unhex(arena, content.key),
            .mod_time = content.last_modified,
            .size = content.size,
            .md5 = etagMd5(content.etag),
        };
    }
    for (result.common_prefixes, objects[result.contents.len..]) |prefix, *object| {
        object.* = .{ .key = try escape.unhex(arena, prefix), .is_dir = true };
    }
    if (result.contents.len > 0 and result.common_prefixes.len > 0) {
        std.mem.sort(Entry, objects, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.less);
    }
    return .{ .objects = objects, .next_page_token = result.next_continuation_token };
}

pub const Attributes = struct {
    cache_control: Bytes,
    content_disposition: Bytes,
    content_encoding: Bytes,
    content_language: Bytes,
    content_type: Bytes,
    metadata: []const Header,
    mod_time: DateTime,
    size: i64,
    md5: ?[16]u8,
    etag: Bytes,
};

pub fn attributes(driver: Driver, call: *S3.Call, key: Bytes) !Attributes {
    const arena = call.arena;
    const head = try driver.s3.headObject(call, try escapeKey(arena, key));
    const metadata = try arena.alloc(Header, head.metadata.len);
    for (head.metadata, metadata) |from, *to| {
        to.* = .{ .name = try escape.unhex(arena, try urlUnescape(arena, from.name)), .value = try urlUnescape(arena, from.value) };
    }
    return .{
        .cache_control = head.cache_control,
        .content_disposition = head.content_disposition,
        .content_encoding = head.content_encoding,
        .content_language = head.content_language,
        .content_type = head.content_type,
        .metadata = metadata,
        .mod_time = head.last_modified,
        .size = head.content_length,
        .md5 = etagMd5(head.etag),
        .etag = head.etag,
    };
}

pub const Reader = struct {
    object: S3.Object,
    content_type: Bytes,
    mod_time: DateTime,
    /// Of the whole file, also when only a part of it is read.
    size: i64,
    /// Read instead of the body when nothing was asked for.
    empty: ?std.Io.Reader,

    pub fn interface(reader: *Reader) *std.Io.Reader {
        if (reader.empty) |*empty| return empty;
        return reader.object.body();
    }

    pub fn close(reader: Reader) void {
        reader.object.close();
    }
};

/// The bytes from `offset` on, `length` of them; all the rest when `length` is negative.
pub fn newRangeReader(driver: Driver, call: *S3.Call, key: Bytes, offset: i64, length: i64) !Reader {
    const arena = call.arena;
    var range: Bytes = "";
    if (offset > 0 and length < 0) {
        range = try arena.print("bytes={d}-", .{offset});
    } else if (length == 0) {
        range = try arena.print("bytes={d}-{d}", .{ offset, offset });
    } else if (length >= 0) {
        range = try arena.print("bytes={d}-{d}", .{ offset, try std.math.add(i64, offset, length - 1) });
    }
    const headers: []const Header = if (range.len > 0) &.{.{ .name = "Range", .value = range }} else &.{};
    const object = try driver.s3.getObject(call, try escapeKey(arena, key), headers);
    return .{
        .object = object,
        .content_type = object.head.content_type,
        .mod_time = object.head.last_modified,
        .size = wholeSize(object.head.content_length, object.head.content_range),
        .empty = if (length == 0) .fixed("") else null,
    };
}

pub const WriterOptions = struct {
    /// The size of a part; 0: 6 MiB.
    buffer_size: usize = 0,
    /// 0: 5.
    max_concurrency: i32 = 0,
    cache_control: Bytes = "",
    content_disposition: Bytes = "",
    content_encoding: Bytes = "",
    content_language: Bytes = "",
    content_md5: Bytes = "",
    metadata: []const Header = &.{},
};

fn isMetadataMark(text: Bytes, i: usize) bool {
    return text[i] == '@' or text[i] == ':' or text[i] == '=';
}

/// NewTypedWriter with what is written to it: streams `content` to `key`. `gpa` must be thread safe.
pub fn upload(driver: Driver, call: *S3.Call, gpa: Allocator, key: Bytes, content: *std.Io.Reader, content_type: Bytes, options: WriterOptions) !void {
    const arena = call.arena;
    const metadata = try arena.alloc(Header, options.metadata.len);
    for (options.metadata, metadata) |from, *to| {
        to.* = .{
            .name = try escape.hex(arena, try escape.escape(arena, from.name, .segment), isMetadataMark),
            .value = try escape.escape(arena, from.value, .segment),
        };
    }
    var headers: std.ArrayList(Header) = .empty;
    try headers.appendSlice(arena, call.headers);
    try headers.append(arena, .{ .name = "Content-Type", .value = content_type });
    for ([_]struct { Bytes, Bytes }{
        .{ "Cache-Control", options.cache_control },
        .{ "Content-Disposition", options.content_disposition },
        .{ "Content-Encoding", options.content_encoding },
        .{ "Content-Language", options.content_language },
    }) |item| {
        if (item[1].len > 0) try headers.append(arena, .{ .name = item[0], .value = item[1] });
    }
    if (options.content_md5.len > 0) {
        const encoder = std.base64.standard.Encoder;
        const encoded = try arena.alloc(u8, encoder.calcSize(options.content_md5.len));
        try headers.append(arena, .{ .name = "Content-MD5", .value = encoder.encode(encoded, options.content_md5) });
    }
    var uploader: Uploader = .{
        .s3 = driver.s3,
        .gpa = gpa,
        .key = try escapeKey(arena, key),
        .payload = content,
        .metadata = metadata,
        .max_concurrency = options.max_concurrency,
        .min_part_size = options.buffer_size,
    };
    const before = call.headers;
    call.headers = headers.items;
    defer call.headers = before;
    try uploader.upload(call);
}

pub fn copy(driver: Driver, call: *S3.Call, destination: Bytes, source: Bytes) !void {
    const to = try escapeKey(call.arena, destination);
    _ = try driver.s3.copyObject(call, try escapeKey(call.arena, source), to);
}

pub fn delete(driver: Driver, call: *S3.Call, key: Bytes) !void {
    try driver.s3.deleteObject(call, try escapeKey(call.arena, key));
}

/// The MD5 of an ETag like "ce5be8b6f53645c596306c4572ece521" with its quotes.
fn etagMd5(etag: Bytes) ?[16]u8 {
    if (etag.len != 34 or etag[0] != '"' or etag[33] != '"') return null;
    var md5: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&md5, etag[1..33]) catch return null;
    return md5;
}

fn wholeSize(content_length: i64, content_range: Bytes) i64 {
    _, const total = std.mem.cutScalar(u8, content_range, '/') orelse return content_length;
    return std.fmt.parseInt(i64, total, 10) catch content_length;
}

fn urlUnescape(arena: Allocator, text: Bytes) !Bytes {
    return escape.unescape(arena, text, false) catch |err| switch (err) {
        error.InvalidEscape => text,
        else => |e| return e,
    };
}
