// Partial port of: tools/filesystem/filesystem.go Serve and what it takes from Go's net/http/fs.go serveContent
// and from mime/multipart writer.go (BSD license, Copyright The Go Authors) (missing: the two old date formats in
// request headers; the type of a part is that of the file also when a hook set another "Content-Type")
//! The status, headers and byte ranges of an answer with a stored file. No I/O and no HTTP library: the caller
//! writes the body with `Filesystem.writeBody`, unless the method is HEAD.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Request = struct {
    head: bool = false,
    /// The "download" query parameter, "" without it.
    download: Bytes = "",
    range: Bytes = "",
    if_range: Bytes = "",
    if_match: Bytes = "",
    if_none_match: Bytes = "",
    if_modified_since: Bytes = "",
    if_unmodified_since: Bytes = "",
    /// Random bytes for the boundary between several ranges (`Filesystem.serve` fills them in).
    boundary_random: [30]u8 = @splat(0),
};

pub const Stored = struct {
    content_type: Bytes,
    size: u64,
    /// Seconds since 1970; 0 when unknown.
    mod_time: i64,
};

pub const Header = struct {
    name: Bytes,
    value: Bytes,
    /// A header that a hook or route already set stays.
    if_missing: bool = false,
};

/// One of several ranges: `head`, then `length` bytes of the file from `start`.
pub const Part = struct {
    head: Bytes = "",
    start: u64,
    length: u64,
};

pub const Response = struct {
    status: u16,
    headers: []const Header,
    start: u64 = 0,
    /// Of the body.
    length: u64 = 0,
    /// Not empty for several ranges: the body is these and then `tail`, and `start` is not used.
    parts: []const Part = &.{},
    tail: Bytes = "",
    /// Sent instead of the file.
    message: Bytes = "",

    pub fn header(response: Response, name: Bytes) ?Bytes {
        for (response.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

const inline_types = [_]Bytes{
    "image/png",       "image/jpg",         "image/jpeg", "image/jxl",       "image/gif",      "image/webp",   "image/x-icon", "image/bmp",
    "video/webm",      "video/mp4",         "video/3gpp", "video/quicktime", "video/x-ms-wmv", "audio/basic",  "audio/aiff",   "audio/mpeg",
    "audio/midi",      "audio/mp3",         "audio/wave", "audio/wav",       "audio/x-wav",    "audio/x-mpeg", "audio/x-m4a",  "audio/aac",
    "application/pdf", "application/x-pdf",
};

const by_extension = std.StaticStringMap(Bytes).initComptime(.{
    .{ ".svg", "image/svg+xml" },
    .{ ".css", "text/css" },
    .{ ".js", "text/javascript" },
    .{ ".mjs", "text/javascript" },
    .{ ".xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" },
    .{ ".docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document" },
    .{ ".pptx", "application/vnd.openxmlformats-officedocument.presentationml.presentation" },
});

/// `name` is the file name that the client is told. Everything lives in `arena`.
pub fn serve(arena: Allocator, stored: Stored, key: Bytes, name: Bytes, request: Request) !Response {
    // strconv.ParseBool
    const download = for ([_]Bytes{ "1", "t", "T", "TRUE", "true", "True" }) |yes| {
        if (std.mem.eql(u8, request.download, yes)) break true;
    } else false;
    const is_inline = !download and for (inline_types) |one| {
        if (std.mem.eql(u8, stored.content_type, one)) break true;
    } else false;

    var headers: std.ArrayList(Header) = .empty;
    const disposition = try std.mem.concat(arena, u8, &.{ if (is_inline) "inline" else "attachment", "; filename=", try quote(arena, name) });
    const content_type = by_extension.get(std.fs.path.extension(key)) orelse stored.content_type;
    try headers.appendSlice(arena, &.{
        .{ .name = "Content-Disposition", .value = disposition, .if_missing = true },
        .{ .name = "Content-Security-Policy", .value = "default-src 'none'; media-src 'self'; style-src 'unsafe-inline'; sandbox", .if_missing = true },
    });
    const cache: Header = .{ .name = "Cache-Control", .value = "max-age=2592000, stale-while-revalidate=86400", .if_missing = true };

    // The preconditions, in the order of checkPreconditions. A stored file has no ETag.
    var last_modified: ?Header = null;
    if (stored.mod_time != 0) last_modified = .{ .name = "Last-Modified", .value = try httpDate(arena, stored.mod_time) };
    var precondition_failed = false;
    if (request.if_match.len > 0) {
        precondition_failed = !std.mem.eql(u8, std.mem.trim(u8, request.if_match, " \t"), "*");
    } else if (parseDate(request.if_unmodified_since)) |since| {
        precondition_failed = stored.mod_time != 0 and stored.mod_time > since;
    }
    var not_modified = false;
    if (request.if_none_match.len > 0) {
        // Only GET and HEAD reach a file.
        not_modified = std.mem.startsWith(u8, std.mem.trim(u8, request.if_none_match, " \t"), "*");
    } else if (parseDate(request.if_modified_since)) |since| {
        not_modified = stored.mod_time != 0 and stored.mod_time <= since;
    }
    if (precondition_failed or not_modified) {
        try headers.append(arena, cache);
        if (last_modified) |h| try headers.append(arena, h);
        return .{ .status = if (precondition_failed) 412 else 304, .headers = headers.items };
    }

    var range = request.range;
    if (range.len > 0 and request.if_range.len > 0) {
        const date = parseDate(request.if_range);
        if (date == null or date.? != stored.mod_time) range = "";
    }

    var response: Response = .{ .status = 200, .headers = &.{}, .length = stored.size };
    var type_header: Header = .{ .name = "Content-Type", .value = content_type, .if_missing = true };
    switch (try parseRange(arena, range, stored.size)) {
        .whole => {},
        .ranges => |ranges| if (ranges.len == 1) {
            response = .{ .status = 206, .headers = &.{}, .start = ranges[0].start, .length = ranges[0].length };
            try headers.append(arena, .{ .name = "Content-Range", .value = try contentRange(arena, ranges[0], stored.size) });
        } else {
            const boundary = try arena.print("{x}", .{&request.boundary_random});
            response = .{ .status = 206, .headers = &.{}, .parts = ranges };
            for (ranges, 0..) |*part, i| {
                part.head = try arena.print("{s}--{s}\r\nContent-Range: {s}\r\nContent-Type: {s}\r\n\r\n", .{
                    if (i == 0) "" else "\r\n", boundary, try contentRange(arena, part.*, stored.size), content_type,
                });
                // The ranges together are not longer than the file.
                response.length += part.head.len + part.length;
            }
            response.tail = try arena.print("\r\n--{s}--\r\n", .{boundary});
            response.length += response.tail.len;
            type_header = .{ .name = "Content-Type", .value = try arena.print("multipart/byteranges; boundary={s}", .{boundary}) };
        },
        .invalid, .no_overlap => |_, tag| {
            try headers.append(arena, .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" });
            if (tag == .no_overlap) try headers.append(arena, .{ .name = "Content-Range", .value = try arena.print("bytes */{d}", .{stored.size}) });
            return .{ .status = 416, .headers = headers.items, .message = if (tag == .no_overlap) "invalid range: failed to overlap\n" else "invalid range\n" };
        },
    }
    try headers.appendSlice(arena, &.{
        type_header,
        cache,
        .{ .name = "Accept-Ranges", .value = "bytes" },
        .{ .name = "Content-Length", .value = try arena.print("{d}", .{response.length}) },
    });
    if (last_modified) |h| try headers.append(arena, h);
    response.headers = headers.items;
    return response;
}

const Range = union(enum) { whole, ranges: []Part, invalid, no_overlap };

fn contentRange(arena: Allocator, part: Part, size: u64) !Bytes {
    // As Go writes it, also for a range without a byte: "bytes 10-9/10".
    const end = @as(i128, part.start) + part.length - 1;
    return arena.print("bytes {d}-{d}/{d}", .{ part.start, end, size });
}

/// http.parseRange and what serveContent does with its result.
fn parseRange(arena: Allocator, header: Bytes, size: u64) !Range {
    if (header.len == 0) return .whole;
    if (!std.mem.startsWith(u8, header, "bytes=")) return .invalid;
    var ranges: std.ArrayList(Part) = .empty;
    var total: u64 = 0;
    var no_overlap = false;
    var parts = std.mem.splitScalar(u8, header["bytes=".len..], ',');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t\r\n");
        if (part.len == 0) continue;
        const dash = std.mem.findScalar(u8, part, '-') orelse return .invalid;
        const from = std.mem.trim(u8, part[0..dash], " \t\r\n");
        const to = std.mem.trim(u8, part[dash + 1 ..], " \t\r\n");
        var start: u64 = 0;
        var length: u64 = 0;
        if (from.len == 0) {
            const suffix = number(to) orelse return .invalid;
            length = @min(suffix, size);
            start = size - length;
        } else {
            start = number(from) orelse return .invalid;
            var end: u64 = std.math.maxInt(u64);
            if (to.len > 0) {
                end = number(to) orelse return .invalid;
                if (start > end) return .invalid;
            }
            if (start >= size) {
                no_overlap = true;
                continue;
            }
            length = @min(end, size - 1) - start + 1;
        }
        try ranges.append(arena, .{ .start = start, .length = length });
        total +|= length;
    }
    if (ranges.items.len == 0) return if (no_overlap and size > 0) .no_overlap else .whole;
    // More bytes than the file has: the whole file.
    if (total > size) return .whole;
    return .{ .ranges = ranges.items };
}

/// A number as Go's ParseInt takes it, without a sign.
fn number(signed: Bytes) ?u64 {
    const text = if (std.mem.startsWith(u8, signed, "+")) signed[1..] else signed;
    if (text.len == 0) return null;
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u63, text, 10) catch return null;
}

/// strconv.Quote, for names: what is not printable is escaped.
fn quote(arena: Allocator, text: Bytes) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.writeByte('"');
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
        const rune: ?u21 = if (len == 0 or len > text.len - i) null else std.unicode.utf8Decode(text[i..][0..len]) catch null;
        const decoded = rune orelse {
            try writer.print("\\x{x:0>2}", .{c});
            i += 1;
            continue;
        };
        switch (decoded) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            0x07 => try writer.writeAll("\\a"),
            0x08 => try writer.writeAll("\\b"),
            0x0C => try writer.writeAll("\\f"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x0B => try writer.writeAll("\\v"),
            0x00...0x06, 0x0E...0x1F, 0x7F => try writer.print("\\x{x:0>2}", .{c}),
            // Spaces and format characters that Go does not take as printable.
            0x80...0xA0, 0xAD, 0x2000...0x200F, 0x2028...0x202F, 0x205F...0x2064, 0x3000, 0xFEFF => |r| try writer.print("\\u{x:0>4}", .{r}),
            else => try writer.writeAll(text[i..][0..len]),
        }
        i += len;
    }
    try writer.writeByte('"');
    return out.written();
}

const days = [_]Bytes{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
const months = [_]Bytes{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// http.TimeFormat.
fn httpDate(arena: Allocator, seconds: i64) !Bytes {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = std.math.cast(u64, seconds) orelse 0 };
    const day = epoch.getEpochDay();
    const year = day.calculateYearDay();
    const month = year.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    return arena.print("{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        days[@intCast(day.day % 7)], // below 7
        month.day_index + 1,
        months[month.month.numeric() - 1],
        year.year,
        clock.getHoursIntoDay(),
        clock.getMinutesIntoHour(),
        clock.getSecondsIntoMinute(),
    });
}

/// The same format read back; null for anything else.
fn parseDate(text: Bytes) ?i64 {
    if (text.len != 29 or !std.mem.endsWith(u8, text, " GMT")) return null;
    const day: i64 = @intCast(number(text[5..7]) orelse return null); // two digits
    const month: i64 = for (months, 1..) |name, i| {
        if (std.mem.eql(u8, name, text[8..11])) break @intCast(i); // 1 to 12
    } else return null;
    var year: i64 = @intCast(number(text[12..16]) orelse return null); // four digits
    const hour: i64 = @intCast(number(text[17..19]) orelse return null);
    const minute: i64 = @intCast(number(text[20..22]) orelse return null);
    const second: i64 = @intCast(number(text[23..25]) orelse return null);
    // The days since 1970 of a date of the calendar, with years that start in March.
    if (month <= 2) year -= 1;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const day_of_year = @divFloor(153 * @mod(month + 9, 12) + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return (era * 146097 + day_of_era - 719468) * 86400 + hour * 3600 + minute * 60 + second;
}

const testing = std.testing;

test "dates, ranges and conditions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stored: Stored = .{ .content_type = "text/plain", .size = 10, .mod_time = 784111777 };
    const date = "Sun, 06 Nov 1994 08:49:37 GMT";
    try testing.expectEqualStrings(date, try httpDate(a, stored.mod_time));
    try testing.expectEqual(stored.mod_time, parseDate(date).?);

    const Case = struct { Request, u16, u64, u64 };
    for ([_]Case{
        .{ .{}, 200, 0, 10 },
        .{ .{ .range = "bytes=2-4" }, 206, 2, 3 },
        .{ .{ .range = "bytes=-3" }, 206, 7, 3 },
        .{ .{ .range = "bytes=8-" }, 206, 8, 2 },
        .{ .{ .range = "bytes=20-" }, 416, 0, 0 },
        .{ .{ .range = "bytes=a" }, 416, 0, 0 },
        .{ .{ .range = "bytes=0-9,0-9" }, 200, 0, 10 },
        .{ .{ .range = "bytes=2-4", .if_range = "Mon, 07 Nov 1994 08:49:37 GMT" }, 200, 0, 10 },
        .{ .{ .range = "bytes=2-4", .if_range = date }, 206, 2, 3 },
        .{ .{ .if_modified_since = date }, 304, 0, 0 },
        .{ .{ .if_none_match = "*" }, 304, 0, 0 },
        .{ .{ .if_match = "\"x\"" }, 412, 0, 0 },
        .{ .{ .if_unmodified_since = "Sat, 05 Nov 1994 08:49:37 GMT" }, 412, 0, 0 },
    }) |case| {
        const got = try serve(a, stored, "a.txt", "a.txt", case[0]);
        try testing.expectEqual(case[1], got.status);
        try testing.expectEqual(case[2], got.start);
        try testing.expectEqual(case[3], got.length);
    }
    try testing.expectEqualStrings("\"a\\\"b\\n\\x01é\\x80\"", try quote(a, "a\"b\n\x01é\x80"));
}

test "Go's range requests" { // TestServeFile of net/http
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = "0123456789\n";
    const stored: Stored = .{ .content_type = "text/plain; charset=utf-8", .size = file.len, .mod_time = 0 };
    const Case = struct { Bytes, u16, []const [2]usize };
    for ([_]Case{
        .{ "", 200, &.{} },
        .{ "bytes=0-4", 206, &.{.{ 0, 5 }} },
        .{ "bytes=2-", 206, &.{.{ 2, 11 }} },
        .{ "bytes=-5", 206, &.{.{ 6, 11 }} },
        .{ "bytes=3-7", 206, &.{.{ 3, 8 }} },
        .{ "bytes=0-0,-2", 206, &.{ .{ 0, 1 }, .{ 9, 11 } } },
        .{ "bytes=0-1,5-8", 206, &.{ .{ 0, 2 }, .{ 5, 9 } } },
        .{ "bytes=0-1,5-", 206, &.{ .{ 0, 2 }, .{ 5, 11 } } },
        .{ "bytes=5-1000", 206, &.{.{ 5, 11 }} },
        .{ "bytes=0-,1-,2-,3-,4-", 200, &.{} },
        .{ "bytes=0-9", 206, &.{.{ 0, 10 }} },
        .{ "bytes=0-10", 206, &.{.{ 0, 11 }} },
        .{ "bytes=0-11", 206, &.{.{ 0, 11 }} },
        .{ "bytes=10-11", 206, &.{.{ 10, 11 }} },
        .{ "bytes=10-", 206, &.{.{ 10, 11 }} },
        .{ "bytes=11-", 416, &.{} },
        .{ "bytes=11-12", 416, &.{} },
        .{ "bytes=12-12", 416, &.{} },
        .{ "bytes=11-100", 416, &.{} },
        .{ "bytes=12-100", 416, &.{} },
        .{ "bytes=100-", 416, &.{} },
        .{ "bytes=100-1000", 416, &.{} },
    }) |case| {
        const got = try serve(a, stored, "file", "file", .{ .range = case[0], .boundary_random = @splat(0xab) });
        try testing.expectEqual(case[1], got.status);
        if (case[1] == 416) continue;
        const content_type = got.header("Content-Type").?;
        if (case[2].len < 2) {
            try testing.expectEqual(0, got.parts.len);
            const range: [2]usize = if (case[2].len == 0) .{ 0, file.len } else case[2][0];
            try testing.expectEqualStrings(file[range[0]..range[1]], file[@intCast(got.start)..][0..@intCast(got.length)]); // Within the file.
            if (case[2].len == 0) {
                try testing.expectEqual(null, got.header("Content-Range"));
            } else {
                try testing.expectEqualStrings(try a.print("bytes {d}-{d}/11", .{ range[0], range[1] - 1 }), got.header("Content-Range").?);
            }
            try testing.expectEqualStrings(stored.content_type, content_type);
            continue;
        }
        try testing.expectEqual(null, got.header("Content-Range"));
        const boundary = "abababababababababababababababababababababababababababababab";
        try testing.expectEqualStrings("multipart/byteranges; boundary=" ++ boundary, content_type);
        var expected: std.ArrayList(u8) = .empty;
        var body: std.ArrayList(u8) = .empty;
        for (case[2], 0..) |range, i| {
            try expected.print(a, "{s}--{s}\r\nContent-Range: bytes {d}-{d}/11\r\nContent-Type: {s}\r\n\r\n{s}", .{
                if (i == 0) "" else "\r\n", boundary, range[0], range[1] - 1, stored.content_type, file[range[0]..range[1]],
            });
        }
        try expected.print(a, "\r\n--{s}--\r\n", .{boundary});
        for (got.parts) |part| {
            try body.appendSlice(a, part.head);
            try body.appendSlice(a, file[@intCast(part.start)..][0..@intCast(part.length)]); // Within the file.
        }
        try body.appendSlice(a, got.tail);
        try testing.expectEqualStrings(expected.items, body.items);
        try testing.expectEqual(body.items.len, got.length);
        try testing.expectEqualStrings(try a.print("{d}", .{body.items.len}), got.header("Content-Length").?);
    }
}

test "ranges without a byte and of an empty file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stored: Stored = .{ .content_type = "text/plain", .size = 10, .mod_time = 0 };
    const none = try serve(a, stored, "a", "a", .{ .range = "bytes=-0" });
    try testing.expectEqual(206, none.status);
    try testing.expectEqualStrings("bytes 10-9/10", none.header("Content-Range").?);
    stored.size = 0;
    try testing.expectEqual(200, (try serve(a, stored, "a", "a", .{ .range = "bytes=0-" })).status);
    try testing.expectEqualStrings("bytes 0--1/0", (try serve(a, stored, "a", "a", .{ .range = "bytes=-5" })).header("Content-Range").?);
}
