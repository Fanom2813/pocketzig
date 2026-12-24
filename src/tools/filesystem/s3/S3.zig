// Ported from: tools/filesystem/internal/s3blob/s3/s3.go
// Ported from: tools/filesystem/internal/s3blob/s3/error.go
// Ported from: tools/filesystem/internal/s3blob/s3/get_object.go
// Ported from: tools/filesystem/internal/s3blob/s3/head_object.go
// Ported from: tools/filesystem/internal/s3blob/s3/delete_object.go
// Ported from: tools/filesystem/internal/s3blob/s3/copy_object.go
// Ported from: tools/filesystem/internal/s3blob/s3/list_objects.go
//! The requests of S3 that PocketBase makes, signed with AWS signature version 4. Nothing is sent twice:
//! the Go code has no retry either. It is only read, so one value serves every thread.
const S3 = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = @import("../../security/sha256.zig").Sha256;
const Hmac = @import("../../security/sha256.zig").HmacSha256;
const DateTime = @import("../../types/DateTime.zig");
const escape = @import("escape.zig");
const xml = @import("xml.zig");
const Bytes = []const u8;

pub const http = @import("http.zig");
const Header = http.Header;

/// What is kept of the body of an answer that says what went wrong.
const max_error_body = 64 * 1024;
/// A list has at most 1000 entries of at most some kilobytes.
const max_document = 16 * 1024 * 1024;
const metadata_prefix = "x-amz-meta-";

client: http.Client,
/// For the time of a request without an "x-amz-date" header.
io: std.Io,
bucket: Bytes = "",
region: Bytes = "",
/// With or without "https://" or "http://".
endpoint: Bytes = "",
access_key: Bytes = "",
secret_key: Bytes = "",
use_path_style: bool = false,

pub const ResponseError = struct {
    code: Bytes = "",
    message: Bytes = "",
    request_id: Bytes = "",
    resource: Bytes = "",
    raw: Bytes = "",
    status: u16 = 0,

    pub fn format(e: ResponseError, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d} {s}", .{ e.status, if (e.code.len > 0) e.code else "S3ResponseError" });
        if (e.message.len > 0) try writer.print(": {s}", .{e.message});
        if (e.raw.len > 0) try writer.print("\n(RAW: {s})", .{e.raw});
    }
};

/// One operation: where its results live and what went wrong.
pub const Call = struct {
    arena: Allocator,
    /// Set on every request of the operation, over its own headers.
    headers: []const Header = &.{},
    /// Set with error.S3Response.
    response_error: ?ResponseError = null,
    /// What was wrong with the XML of an error answer.
    xml_error: Bytes = "",
    /// What the uploader was doing, and why its abort failed too.
    stage: Bytes = "",
    abort_error: Bytes = "",

    /// The text of Go's error.
    pub fn message(call: Call, err: anyerror) !Bytes {
        var out: std.Io.Writer.Allocating = .init(call.arena);
        const writer = &out.writer;
        if (call.abort_error.len > 0) try writer.print("{s}\n", .{call.abort_error});
        try writer.writeAll(call.stage);
        if (err == error.S3Response and call.response_error != null) {
            if (call.xml_error.len > 0) try writer.print("{s}\n", .{call.xml_error});
            try writer.print("{f}", .{call.response_error.?}); // Checked in the line above.
        } else try writer.writeAll(@errorName(err));
        return out.written();
    }
};

/// The address of a path with its query and fragment, the path escaped for AWS.
pub fn url(s3: S3, arena: Allocator, target: Bytes) !Bytes {
    var scheme: Bytes = "https";
    var endpoint = std.mem.trimEnd(u8, s3.endpoint, "/");
    if (std.mem.cutPrefix(u8, endpoint, "https://")) |rest| {
        endpoint = rest;
    } else if (std.mem.cutPrefix(u8, endpoint, "http://")) |rest| {
        endpoint = rest;
        scheme = "http";
    }
    const path = std.mem.trimStart(u8, try parsedPath(arena, target), "/");
    if (s3.use_path_style) return arena.print("{s}://{s}/{s}/{s}", .{ scheme, endpoint, s3.bucket, path });
    return arena.print("{s}://{s}.{s}/{s}", .{ scheme, s3.bucket, endpoint, path });
}

const Parts = struct { path: Bytes, query: Bytes, fragment: Bytes };

fn split(target: Bytes) Parts {
    const hash = std.mem.findScalar(u8, target, '#');
    const before = target[0 .. hash orelse target.len];
    const question = std.mem.findScalar(u8, before, '?');
    return .{
        .path = before[0 .. question orelse before.len],
        .query = if (question) |i| before[i + 1 ..] else "",
        .fragment = if (hash) |i| target[i + 1 ..] else "",
    };
}

/// What Go makes of `target` with url.Parse: the path is read and escaped again, query and fragment stay.
/// A target that Go can not parse stays as a whole.
fn parsedPath(arena: Allocator, target: Bytes) !Bytes {
    for (target) |c| if (c < ' ' or c == 0x7f) return target;
    var parts = split(target);
    if (std.mem.startsWith(u8, parts.path, "//")) {
        // An authority.
        const rest = parts.path[2..];
        parts.path = rest[std.mem.findScalar(u8, rest, '/') orelse rest.len ..];
    } else if (std.mem.findScalar(u8, parts.path[0 .. std.mem.findScalar(u8, parts.path, '/') orelse parts.path.len], ':')) |colon| {
        // "a:b" has a scheme and no path; other names with ":" in front are refused.
        for (parts.path[0..colon], 0..) |c, i| {
            if (std.ascii.isAlphabetic(c)) continue;
            if (i == 0 or !(std.ascii.isDigit(c) or std.mem.findScalar(u8, "+-.", c) != null)) return target;
        }
        if (colon == 0) return target;
        parts.path = "";
    }
    const path = escape.unescape(arena, parts.path, false) catch |err| switch (err) {
        error.InvalidEscape => return target,
        else => |e| return e,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, try escape.path(arena, path));
    if (parts.query.len > 0) try out.print(arena, "?{s}", .{parts.query});
    if (parts.fragment.len > 0) {
        const fragment = escape.unescape(arena, parts.fragment, false) catch |err| switch (err) {
            error.InvalidEscape => return target,
            else => |e| return e,
        };
        // Go keeps a fragment only when it is not written the usual way.
        if (!std.mem.eql(u8, try escape.escape(arena, fragment, .fragment), parts.fragment)) {
            try out.print(arena, "#{s}", .{parts.fragment});
        }
    }
    return out.items;
}

fn set(headers: *std.ArrayList(Header), arena: Allocator, name: Bytes, value: Bytes) !void {
    for (headers.items) |*header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) {
            header.value = value;
            return;
        }
    }
    try headers.append(arena, .{ .name = name, .value = value });
}

/// Adds "Accept-Encoding", "x-amz-content-sha256", "x-amz-date", "host" and "authorization".
fn sign(s3: S3, arena: Allocator, headers: *std.ArrayList(Header), method: std.http.Method, address: Bytes) !void {
    if (http.find(headers.items, "accept-encoding") == null) try set(headers, arena, "Accept-Encoding", "identity");
    const payload_hash = http.find(headers.items, "x-amz-content-sha256") orelse "UNSIGNED-PAYLOAD";
    try set(headers, arena, "x-amz-content-sha256", payload_hash);

    var date_time = http.find(headers.items, "x-amz-date") orelse "";
    if (!isDateTime(date_time)) {
        date_time = try formatDateTime(arena, DateTime.now(s3.io).unix());
        try set(headers, arena, "x-amz-date", date_time);
    }
    const date = date_time[0..8];

    const after_scheme = if (std.mem.find(u8, address, "://")) |i| address[i + 3 ..] else address;
    const slash = std.mem.findAny(u8, after_scheme, "/?#") orelse after_scheme.len;
    try set(headers, arena, "host", after_scheme[0..slash]);
    const parts = split(after_scheme[slash..]);

    var pairs: std.ArrayList(escape.Pair) = .empty;
    var query = std.mem.splitScalar(u8, parts.query, '&');
    while (query.next()) |item| {
        // url.Query leaves out what it can not read.
        if (item.len == 0 or std.mem.findScalar(u8, item, ';') != null) continue;
        const key, const value = std.mem.cutScalar(u8, item, '=') orelse .{ item, "" };
        try pairs.append(arena, .{
            .key = escape.unescape(arena, key, true) catch |err| if (err == error.InvalidEscape) continue else return err,
            .value = escape.unescape(arena, value, true) catch |err| if (err == error.InvalidEscape) continue else return err,
        });
    }

    var signed: std.ArrayList(Header) = .empty;
    for (headers.items) |header| {
        const name = try std.ascii.allocLowerString(arena, header.name);
        if (!std.mem.eql(u8, name, "host") and !std.mem.eql(u8, name, "content-type") and !std.mem.startsWith(u8, name, "x-amz-")) continue;
        const trimmed = std.mem.trim(u8, header.value, " \t\r\n");
        try signed.append(arena, .{ .name = name, .value = try std.mem.replaceOwned(u8, arena, trimmed, "  ", " ") });
    }
    std.mem.sort(Header, signed.items, {}, struct {
        fn less(_: void, a: Header, b: Header) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    var canonical_headers: std.ArrayList(u8) = .empty;
    var signed_names: std.ArrayList(u8) = .empty;
    for (signed.items, 0..) |header, i| {
        try canonical_headers.print(arena, "{s}:{s}\n", .{ header.name, header.value });
        if (i > 0) try signed_names.append(arena, ';');
        try signed_names.appendSlice(arena, header.name);
    }

    const path = escape.unescape(arena, parts.path, false) catch |err| if (err == error.InvalidEscape) parts.path else return err;
    const canonical = try arena.print("{t}\n{s}\n{s}\n{s}\n{s}\n{s}", .{
        method, try escape.path(arena, path), try escape.query(arena, pairs.items), canonical_headers.items, signed_names.items, payload_hash,
    });
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(canonical, &digest, .{});

    const scope = try arena.print("{s}/{s}/s3/aws4_request", .{ date, s3.region });
    const string_to_sign = try arena.print("AWS4-HMAC-SHA256\n{s}\n{s}\n{x}", .{ date_time, scope, &digest });

    var key: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&key, date, try arena.print("AWS4{s}", .{s3.secret_key}));
    for ([_]Bytes{ s3.region, "s3", "aws4_request", string_to_sign }) |part| {
        var next: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&next, part, &key);
        key = next;
    }
    try set(headers, arena, "authorization", try arena.print("AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={x}", .{
        s3.access_key, scope, signed_names.items, &key,
    }));
}

/// "20060102T150405Z"
fn isDateTime(text: Bytes) bool {
    if (text.len != 16 or text[8] != 'T' or text[15] != 'Z') return false;
    for (text, 0..) |c, i| if (i != 8 and i != 15 and !std.ascii.isDigit(c)) return false;
    return true;
}

fn formatDateTime(arena: Allocator, seconds: i64) !Bytes {
    const time: std.time.epoch.EpochSeconds = .{ .secs = std.math.cast(u64, seconds) orelse 0 };
    const year = time.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const clock = time.getDaySeconds();
    return arena.print("{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year.year,               month.month.numeric(),      month.day_index + 1,
        clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
    });
}

/// Signs and sends. A status of 400 or more is error.S3Response and `call.response_error`.
/// The caller closes the response.
pub fn signAndSend(s3: S3, call: *Call, request: http.Request) !http.Response {
    const arena = call.arena;
    var headers: std.ArrayList(Header) = .empty;
    for (request.headers) |header| try set(&headers, arena, header.name, header.value);
    for (call.headers) |header| try set(&headers, arena, header.name, header.value);
    try s3.sign(arena, &headers, request.method, request.url);

    // The fragment as Go writes it; a client does not send it.
    var address = request.url;
    if (std.mem.findScalar(u8, address, '#')) |i| {
        const fragment = escape.unescape(arena, address[i + 1 ..], false) catch |err| if (err == error.InvalidEscape) address[i + 1 ..] else return err;
        address = try arena.print("{s}#{s}", .{ address[0..i], try escape.escape(arena, fragment, .fragment) });
    }

    var sent = request;
    sent.url = address;
    sent.headers = headers.items;
    const response = try s3.client.send(s3.client.ctx, arena, sent);
    if (response.status < 400) return response;
    defer response.close();

    call.response_error = .{ .status = response.status };
    call.xml_error = "";
    const buffer = try arena.alloc(u8, max_error_body);
    const len = try response.body.readSliceShort(buffer);
    const raw = buffer[0..len];
    call.response_error.?.raw = raw; // Set just above.
    if (raw.len > 0) {
        var parsed = call.response_error.?; // Set just above.
        if (readError(arena, raw, &parsed)) |root| {
            if (root) |name| call.xml_error = try arena.print("expected element type <Error> but have <{s}>", .{name});
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.XmlEnd => call.xml_error = "EOF",
            error.XmlSyntax => call.xml_error = "XML syntax error",
        }
        call.response_error = parsed;
    }
    return error.S3Response;
}

/// Reads an "<Error>" document into `into`. Gives the name of another root element instead.
pub fn readError(arena: Allocator, document: Bytes, into: *ResponseError) xml.Error!?Bytes {
    var reader: xml.Reader = .{ .arena = arena, .rest = document };
    const root = try reader.root();
    if (!std.mem.eql(u8, root, "Error")) return root;
    while (try reader.child()) |name| {
        if (std.mem.eql(u8, name, "Code")) {
            into.code = try reader.text();
        } else if (std.mem.eql(u8, name, "Message")) {
            into.message = try reader.text();
        } else if (std.mem.eql(u8, name, "RequestId")) {
            into.request_id = try reader.text();
        } else if (std.mem.eql(u8, name, "Resource")) {
            into.resource = try reader.text();
        } else try reader.skip();
    }
    return null;
}

pub const Head = struct {
    /// The names without "x-amz-meta-", in small letters.
    metadata: []const Header = &.{},
    last_modified: DateTime = .{},
    cache_control: Bytes = "",
    content_disposition: Bytes = "",
    content_encoding: Bytes = "",
    content_language: Bytes = "",
    content_type: Bytes = "",
    content_range: Bytes = "",
    etag: Bytes = "",
    content_length: i64 = 0,

    fn load(arena: Allocator, response: http.Response) !Head {
        var metadata: std.ArrayList(Header) = .empty;
        for (response.headers) |header| {
            if (!std.ascii.startsWithIgnoreCase(header.name, metadata_prefix)) continue;
            const name = try std.ascii.allocLowerString(arena, header.name[metadata_prefix.len..]);
            if (http.find(metadata.items, name) == null) try metadata.append(arena, .{ .name = name, .value = header.value });
        }
        return .{
            .metadata = metadata.items,
            .last_modified = .parse(response.header("Last-Modified") orelse ""),
            .cache_control = response.header("Cache-Control") orelse "",
            .content_disposition = response.header("Content-Disposition") orelse "",
            .content_encoding = response.header("Content-Encoding") orelse "",
            .content_language = response.header("Content-Language") orelse "",
            .content_type = response.header("Content-Type") orelse "",
            .content_range = response.header("Content-Range") orelse "",
            .etag = response.header("ETag") orelse "",
            .content_length = std.fmt.parseInt(i64, response.header("Content-Length") orelse "", 10) catch 0,
        };
    }
};

pub const Object = struct {
    head: Head,
    response: http.Response,

    /// The content, to be streamed.
    pub fn body(object: Object) *std.Io.Reader {
        return object.response.body;
    }

    pub fn close(object: Object) void {
        object.response.close();
    }
};

pub fn getObject(s3: S3, call: *Call, key: Bytes, headers: []const Header) !Object {
    const response = try s3.signAndSend(call, .{ .method = .GET, .url = try s3.url(call.arena, key), .headers = headers });
    errdefer response.close();
    return .{ .head = try Head.load(call.arena, response), .response = response };
}

pub fn headObject(s3: S3, call: *Call, key: Bytes) !Head {
    const response = try s3.signAndSend(call, .{ .method = .HEAD, .url = try s3.url(call.arena, key) });
    defer response.close();
    return Head.load(call.arena, response);
}

pub fn deleteObject(s3: S3, call: *Call, key: Bytes) !void {
    const response = try s3.signAndSend(call, .{ .method = .DELETE, .url = try s3.url(call.arena, key) });
    response.close();
}

pub const Copied = struct {
    etag: Bytes = "",
    last_modified: DateTime = .{},
    checksum_type: Bytes = "",
    checksum_crc32: Bytes = "",
    checksum_crc32c: Bytes = "",
    checksum_crc64nvme: Bytes = "",
    checksum_sha1: Bytes = "",
    checksum_sha256: Bytes = "",
};

pub fn copyObject(s3: S3, call: *Call, source: Bytes, destination: Bytes) !Copied {
    const arena = call.arena;
    const from = try arena.print("{s}/{s}", .{ s3.bucket, std.mem.trimStart(u8, source, "/") });
    const response = try s3.signAndSend(call, .{
        .method = .PUT,
        .url = try s3.url(arena, destination),
        .headers = &.{.{ .name = "x-amz-copy-source", .value = try escape.escape(arena, from, .segment) }},
    });
    defer response.close();
    var reader: xml.Reader = .{ .arena = arena, .rest = try response.body.allocRemaining(arena, .limited(max_error_body)) };
    _ = try reader.root();
    var result: Copied = .{};
    while (try reader.child()) |name| {
        inline for (.{
            .{ "ETag", "etag" },                            .{ "ChecksumType", "checksum_type" },
            .{ "ChecksumCRC32", "checksum_crc32" },         .{ "ChecksumCRC32C", "checksum_crc32c" },
            .{ "ChecksumCRC64NVME", "checksum_crc64nvme" }, .{ "ChecksumSHA1", "checksum_sha1" },
            .{ "ChecksumSHA256", "checksum_sha256" },
        }) |field| {
            if (std.mem.eql(u8, name, field[0])) {
                @field(result, field[1]) = try reader.text();
                break;
            }
        } else if (std.mem.eql(u8, name, "LastModified")) {
            result.last_modified = .parse(try reader.text());
        } else try reader.skip();
    }
    return result;
}

pub const ListParams = struct {
    continuation_token: Bytes = "",
    delimiter: Bytes = "",
    prefix: Bytes = "",
    encoding_type: Bytes = "",
    start_after: Bytes = "",
    max_keys: i64 = 0,
    fetch_owner: bool = false,

    /// The query, its keys in the order of url.Values.Encode.
    pub fn encode(params: ListParams, arena: Allocator) !Bytes {
        var out: std.ArrayList(u8) = .empty;
        const pairs = [_]struct { Bytes, Bytes }{
            .{ "continuation-token", params.continuation_token },
            .{ "delimiter", params.delimiter },
            .{ "encoding-type", params.encoding_type },
            .{ "fetch-owner", if (params.fetch_owner) "true" else "" },
            .{ "list-type", "2" },
            .{ "max-keys", if (params.max_keys > 0) try arena.print("{d}", .{params.max_keys}) else "" },
            .{ "prefix", params.prefix },
            .{ "start-after", params.start_after },
        };
        for (pairs) |pair| {
            if (pair[1].len == 0) continue;
            if (out.items.len > 0) try out.append(arena, '&');
            try out.print(arena, "{s}=", .{pair[0]});
            try escape.append(&out, arena, pair[1], .query);
        }
        return out.items;
    }
};

pub const Content = struct {
    owner: struct { display_name: Bytes = "", id: Bytes = "" } = .{},
    checksum_algorithm: Bytes = "",
    etag: Bytes = "",
    key: Bytes = "",
    storage_class: Bytes = "",
    last_modified: DateTime = .{},
    restore_status: struct { restore_expiry_date: DateTime = .{}, is_restore_in_progress: bool = false } = .{},
    size: i64 = 0,
};

pub const ListResult = struct {
    encoding_type: Bytes = "",
    name: Bytes = "",
    prefix: Bytes = "",
    delimiter: Bytes = "",
    continuation_token: Bytes = "",
    next_continuation_token: Bytes = "",
    start_after: Bytes = "",
    common_prefixes: []const Bytes = &.{},
    contents: []const Content = &.{},
    key_count: i64 = 0,
    max_keys: i64 = 0,
    is_truncated: bool = false,
};

pub fn listObjects(s3: S3, call: *Call, params: ListParams) !ListResult {
    const arena = call.arena;
    const target = try arena.print("?{s}", .{try params.encode(arena)});
    const response = try s3.signAndSend(call, .{ .method = .GET, .url = try s3.url(arena, target) });
    defer response.close();
    var reader: xml.Reader = .{ .arena = arena, .rest = try response.body.allocRemaining(arena, .limited(max_document)) };
    if (!std.mem.eql(u8, try reader.root(), "ListBucketResult")) return error.XmlSyntax;
    var result: ListResult = .{};
    var prefixes: std.ArrayList(Bytes) = .empty;
    var contents: std.ArrayList(Content) = .empty;
    while (try reader.child()) |name| {
        if (std.mem.eql(u8, name, "CommonPrefixes")) {
            var prefix: Bytes = "";
            while (try reader.child()) |inner| {
                if (std.mem.eql(u8, inner, "Prefix")) prefix = try reader.text() else try reader.skip();
            }
            try prefixes.append(arena, prefix);
        } else if (std.mem.eql(u8, name, "Contents")) {
            try contents.append(arena, try readFields(Content, &reader));
        } else try readField(ListResult, &reader, name, &result);
    }
    result.common_prefixes = prefixes.items;
    result.contents = contents.items;
    return result;
}

fn readFields(comptime T: type, reader: *xml.Reader) !T {
    var result: T = .{};
    while (try reader.child()) |name| try readField(T, reader, name, &result);
    return result;
}

/// Reads the element `name` into the field of that name: "NextContinuationToken" is next_continuation_token,
/// "ID" is id and "ETag" is etag. An element without a field is passed over.
fn readField(comptime T: type, reader: *xml.Reader, name: Bytes, into: *T) anyerror!void {
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field, Field| {
        if (Field != []const Bytes and Field != []const Content and sameName(name, field)) {
            if (Field == Bytes) {
                @field(into, field) = try reader.text();
            } else if (Field == DateTime) {
                @field(into, field) = .parse(try reader.text());
            } else if (Field == i64) {
                @field(into, field) = try std.fmt.parseInt(i64, std.mem.trim(u8, try reader.text(), " \t\r\n"), 10);
            } else if (Field == bool) {
                @field(into, field) = std.mem.eql(u8, std.mem.trim(u8, try reader.text(), " \t\r\n"), "true");
            } else {
                @field(into, field) = try readFields(Field, reader);
            }
            return;
        }
    }
    try reader.skip();
}

/// The element names of S3 and the field names differ only in the "_" and in capitals.
fn sameName(element: Bytes, field: Bytes) bool {
    var i: usize = 0;
    for (field) |c| {
        if (c == '_') continue;
        if (i == element.len or std.ascii.toLower(element[i]) != c) return false;
        i += 1;
    }
    return i == element.len;
}
