// Ported from: tools/types/datetime.go
const std = @import("std");
const Self = @This();
const Bytes = []const u8;
const second = 1_000_000_000;
const day = 86400 * second;
const epoch = std.time.epoch;
ns: i128 = -62135596800 * second,
offset_seconds: i64 = 0,

pub fn now(io: std.Io) Self {
    return .{ .ns = std.Io.Timestamp.now(io, .real).toNanoseconds() };
}
pub fn fromUnix(source: i64) Self {
    return .{ .ns = @as(i128, source) * second };
}
pub fn unix(self: Self) i64 {
    // Saturates: a time read from a huge number may be moved past the range.
    return std.math.lossyCast(i64, @divFloor(self.ns, second));
}
pub fn isZero(self: Self) bool {
    return self.ns == (Self{}).ns;
}
pub fn add(self: Self, nanos: i64) Self {
    return .{ .ns = self.ns + nanos, .offset_seconds = self.offset_seconds };
}
pub fn sub(self: Self, other: Self) i128 {
    return self.ns - other.ns;
}
pub fn compare(self: Self, other: Self) i8 {
    return if (self.ns < other.ns) -1 else if (self.ns > other.ns) 1 else 0;
}
fn yearStart(year: i64) i64 {
    const p = year - 1;
    return p * 365 + @divFloor(p, 4) - @divFloor(p, 100) + @divFloor(p, 400) - 719162;
}
/// month is 1 to 12: match checks it first, the others count it.
fn monthDays(year: i64, month: i64) i64 {
    return epoch.getDaysInMonth(@intCast(@mod(year, 400)), @fromBackingInt(@intCast(month)));
}
fn midnight(year: i64, month: i64, date: i64) i128 {
    var days = yearStart(year) + date - 1;
    var i: i64 = 1;
    while (i < month) : (i += 1) days += monthDays(year, i);
    return @as(i128, days) * day;
}
const Civil = struct { year: i64, month: i64, date: i64 };
fn civil(self: Self) Civil {
    // The casts hold: ns comes from at most an i64 of seconds and what is added to it, far below 2^63 days.
    const days: i64 = @intCast(@divFloor(self.ns, day));
    var year: i64 = @intCast(1970 + @divFloor(@as(i128, days) * 400, 146097));
    while (yearStart(year) > days) year -= 1;
    while (yearStart(year + 1) <= days) year += 1;
    var left = days - yearStart(year);
    var month: i64 = 1;
    while (left >= monthDays(year, month)) : (month += 1) left -= monthDays(year, month);
    return .{ .year = year, .month = month, .date = left + 1 };
}
pub fn addDate(self: Self, years: i32, months: i32, days: i32) Self {
    const local = self.add(self.offset_seconds * second);
    const c = local.civil();
    const m = c.month - 1 + months;
    return .{ .ns = midnight(c.year + years + @divFloor(m, 12), @mod(m, 12) + 1, c.date + days) + @mod(local.ns, day) - self.offset_seconds * second, .offset_seconds = self.offset_seconds };
}
/// The days since 1970, by the count of 400 year eras that start in March (days_from_civil of Howard Hinnant).
fn daysOf(year: i64, month: i64, date: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const of_era = y - era * 400;
    const of_year = @divTrunc(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + date - 1;
    return era * 146097 + of_era * 365 + @divTrunc(of_era, 4) - @divTrunc(of_era, 100) + of_year - 719468;
}
fn writeDigits(out: []u8, number: u64) void {
    var left = number;
    var i = out.len;
    while (i > 0) {
        i -= 1;
        out[i] = '0' + @as(u8, @intCast(left % 10));
        left /= 10;
    }
}
/// `string` for the years 1677 to 2262, whose nanoseconds fit an i64 (civil_from_days of Howard Hinnant).
fn usual(ns: i64, buf: *[48]u8) Bytes {
    const z = @divFloor(ns, day) + 719468;
    const era = @divFloor(z, 146097);
    const of_era = z - era * 146097;
    const year_of_era = @divTrunc(of_era - @divTrunc(of_era, 1460) + @divTrunc(of_era, 36524) - @divTrunc(of_era, 146096), 365);
    const of_year = of_era - (365 * year_of_era + @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100));
    const m = @divTrunc(5 * of_year + 2, 153);
    const month = if (m < 10) m + 3 else m - 9;
    const year = year_of_era + era * 400 + @intFromBool(month <= 2);
    const ms: u64 = @intCast(@divFloor(@mod(ns, day), 1000000));
    const out = buf[0..24];
    out.* = "0000-00-00 00:00:00.000Z".*;
    writeDigits(out[0..4], @intCast(year));
    writeDigits(out[5..7], @intCast(month));
    writeDigits(out[8..10], @intCast(of_year - @divTrunc(153 * m + 2, 5) + 1));
    writeDigits(out[11..13], ms / 3600000);
    writeDigits(out[14..16], ms / 60000 % 60);
    writeDigits(out[17..19], ms / 1000 % 60);
    writeDigits(out[20..23], ms % 1000);
    return out;
}
/// Borrows buf.
pub fn string(self: Self, buf: *[48]u8) Bytes {
    if (self.isZero()) return "";
    if (std.math.cast(i64, self.ns)) |ns| return usual(ns, buf);
    const c = self.civil();
    const ms: u64 = @intCast(@divFloor(@mod(self.ns, day), 1000000));
    return std.fmt.bufPrint(buf, "{s}{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        if (c.year < 0) "-" else "", @abs(c.year), @abs(c.month), @abs(c.date), ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000,
    }) catch unreachable; // The year is an i64, so at most 40 bytes.
}
pub fn scan(value: @import("../json.zig").Value) Self {
    return switch (value) {
        .string => parse(value.string),
        .integer => fromUnix(value.integer),
        else => .{},
    };
}
pub fn parse(source: Bytes) Self {
    if (source.len == 0) return .{};
    if (stored(source)) |date| return date;
    const iso = "Y-m-d";
    for ([_]Bytes{
        iso ++ " H:M:SZ",   iso ++ "TH:M:SZ",   iso,               iso ++ "TH:M:S",   iso ++ " H:M:S",
        iso ++ "TH:M:So",   iso ++ " H:M:So",   iso ++ " H:M:S o", iso ++ " H:M:S z", iso ++ " H:M:S o N",
        "w, d b Y H:M:S o", "w, d b Y H:M:S N", "d b y H:M o",     "d b y H:M N",     "W, d-b-y H:M:S N",
        "w b D H:M:S Y",    "w b D H:M:S N Y",  "w b d H:M:S o Y", "d b Y",           "h:MP",
        "b D H:M:S",
    }) |layout| if (match(source, layout)) |v| return v;
    return .{};
}
/// The form that the database has, "2006-01-02 15:04:05.000Z". Null for others, also for what is no date.
fn stored(source: Bytes) ?Self {
    const form = "0000-00-00 00:00:00.000Z";
    if (source.len != form.len) return null;
    // All characters at once: what differs from the form, which is 0 to 9 where it has a 0 and else nothing.
    const Text = @Vector(form.len, u8);
    const most: Text = comptime most: {
        var most: [form.len]u8 = undefined;
        for (&most, form) |*to, b| to.* = if (b == '0') 9 else 0;
        break :most most;
    };
    const digits = @as(Text, source[0..form.len].*) -% @as(Text, form.*);
    if (@reduce(.Or, digits > most)) return null;
    const d: [form.len]u8 = digits;
    const year = @as(i64, d[0]) * 1000 + @as(i64, d[1]) * 100 + d[2] * 10 + d[3];
    const month: i64 = d[5] * 10 + d[6];
    const date: i64 = d[8] * 10 + d[9];
    const hour: i64 = d[11] * 10 + d[12];
    const minute: i64 = d[14] * 10 + d[15];
    const seconds: i64 = d[17] * 10 + d[18];
    const ms = @as(i64, d[20]) * 100 + d[21] * 10 + d[22];
    if (month < 1 or month > 12 or date < 1 or date > monthDays(year, month) or hour > 23 or minute > 59 or seconds > 59) return null;
    const total = daysOf(year, month, date) * 86400 + hour * 3600 + minute * 60 + seconds;
    return .{ .ns = @as(i128, total) * second + ms * 1000000 };
}
const Cursor = struct {
    rest: Bytes,
    fn take(cursor: *Cursor, b: u8) bool {
        if (cursor.rest.len == 0 or cursor.rest[0] != b) return false;
        cursor.rest = cursor.rest[1..];
        return true;
    }
    fn digits(cursor: *Cursor, n: usize) ?i64 {
        if (cursor.rest.len < n) return null;
        var v: i64 = 0;
        for (cursor.rest[0..n]) |b| {
            if (!std.ascii.isDigit(b)) return null;
            v = v * 10 + (b - '0');
        }
        cursor.rest = cursor.rest[n..];
        return v;
    }
    fn name(cursor: *Cursor, names: Bytes) ?i64 {
        var it = std.mem.splitScalar(u8, names, ' ');
        var i: i64 = 1;
        while (it.next()) |word| : (i += 1) {
            if (cursor.rest.len >= word.len and std.ascii.eqlIgnoreCase(word, cursor.rest[0..word.len])) {
                cursor.rest = cursor.rest[word.len..];
                return i;
            }
        }
        return null;
    }
};
fn match(source: Bytes, layout: Bytes) ?Self {
    var cursor: Cursor = .{ .rest = source };
    var year: i64 = 0;
    var month: i64 = 1;
    var date: i64 = 1;
    var hour: i64 = 0;
    var minute: i64 = 0;
    var seconds: i64 = 0;
    var offset: i64 = 0;
    var fraction: i64 = 0;
    for (layout) |part| switch (part) {
        'Y' => year = cursor.digits(4) orelse return null,
        'y' => {
            // Go reads it with atoi, so "-5" is a year too.
            const negative = std.mem.startsWith(u8, cursor.rest, "-");
            const signed = negative or std.mem.startsWith(u8, cursor.rest, "+");
            if (signed) cursor.rest = cursor.rest[1..];
            year = cursor.digits(if (signed) 1 else 2) orelse return null;
            if (negative) year = -year;
            year += if (year >= 69) @as(i64, 1900) else 2000;
        },
        'm' => month = cursor.digits(2) orelse return null,
        'b' => month = cursor.name("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec") orelse return null,
        'w' => _ = cursor.name("Mon Tue Wed Thu Fri Sat Sun") orelse return null,
        'W' => _ = cursor.name("Monday Tuesday Wednesday Thursday Friday Saturday Sunday") orelse return null,
        'd' => date = cursor.digits(2) orelse return null,
        'D' => date = cursor.digits(2) orelse cursor.digits(1) orelse return null,
        'H', 'h' => hour = cursor.digits(2) orelse cursor.digits(1) orelse return null,
        'P' => {
            if (hour > 12) return null;
            hour = @mod(hour, 12);
            if (cursor.take('P')) hour += 12 else if (!cursor.take('A')) return null;
            if (!cursor.take('M')) return null;
        },
        'M' => minute = cursor.digits(2) orelse return null,
        'S' => {
            seconds = cursor.digits(2) orelse return null;
            if (cursor.take('.') or cursor.take(',')) {
                var scale: i64 = 100000000;
                if (cursor.rest.len == 0 or !std.ascii.isDigit(cursor.rest[0])) return null;
                while (cursor.digits(1)) |digit| {
                    fraction += digit * scale;
                    scale = @divTrunc(scale, 10);
                }
            }
        },
        'N' => {
            const zone = cursor.rest[0 .. std.mem.findScalar(u8, cursor.rest, ' ') orelse cursor.rest.len];
            if (!zoneName(zone)) return null;
            // Go sets the location directly for UTC before applying numeric offsets.
            if (std.mem.eql(u8, zone, "UTC")) offset = 0;
            cursor.rest = cursor.rest[zone.len..];
        },
        'o', 'z', 'Z' => {
            if (part == 'Z' and cursor.take('Z')) continue;
            const negative = cursor.take('-');
            if (!negative and !cursor.take('+')) return null;
            const h = cursor.digits(2) orelse return null;
            if (part != 'o' and !cursor.take(':')) return null;
            const min = cursor.digits(2) orelse return null;
            if (h > 24 or min > 60) return null;
            offset = h * 3600 + min * 60;
            if (negative) offset = -offset;
        },
        ' ' => {
            if (!cursor.take(' ')) return null;
            while (cursor.take(' ')) {}
        },
        else => if (!cursor.take(part)) return null,
    };
    if (cursor.rest.len != 0 or month < 1 or month > 12 or date < 1 or date > monthDays(year, month) or hour > 23 or minute > 59 or seconds > 59) return null;
    return .{ .ns = midnight(year, month, date) + (hour * 3600 + minute * 60 + seconds - offset) * second + fraction, .offset_seconds = offset };
}

test "Scan, Unix, String and Value" {
    var buf: [48]u8 = undefined;
    for ([_]Bytes{ "", "invalid", "1.0", "2023-02-29" }) |s| try std.testing.expect(parse(s).isZero());
    try std.testing.expect(parse("").unix() == -62135596800);
    try std.testing.expectEqualStrings("2022-01-01 08:00:40.000Z", fromUnix(1641024040).string(&buf));
    for ([_]Bytes{ "2022-01-01 11:23:45.678", "2022-01-01 11:23:45.678Z", "2022-01-01T13:23:45.678+02:00" }) |s| {
        const date = parse(s);
        try std.testing.expect(date.unix() == 1641036225);
        try std.testing.expect(date.ns == 1641036225678000000);
        try std.testing.expectEqualStrings("2022-01-01 11:23:45.678Z", date.string(&buf));
    }
    const before = std.Io.Timestamp.now(std.testing.io, .real).toNanoseconds();
    const current = now(std.testing.io);
    const after = std.Io.Timestamp.now(std.testing.io, .real).toNanoseconds();
    try std.testing.expect(before <= current.ns and current.ns <= after);
    try std.testing.expect(parse(current.string(&buf)).unix() == current.unix());
}
test "the short ways for stored dates equal the general ones" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);
    var buf: [48]u8 = undefined;
    var other: [48]u8 = undefined;
    for (0..20_000) |_| {
        // Whole milliseconds of the years 1677 to 2262, and before 1970 too.
        const ms = random.random().intRangeAtMost(i64, -9_223_372_036_854, 9_223_372_036_854);
        const date: Self = .{ .ns = @as(i128, ms) * 1000000 };
        const c = date.civil();
        const rest: u64 = @intCast(@divFloor(@mod(date.ns, day), 1000000));
        const expected = try std.fmt.bufPrint(&other, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
            @abs(c.year), @abs(c.month), @abs(c.date), rest / 3600000, rest / 60000 % 60, rest / 1000 % 60, rest % 1000,
        });
        const text = date.string(&buf);
        try std.testing.expectEqualStrings(expected, text);
        try std.testing.expectEqual(date.ns, stored(text).?.ns);
        try std.testing.expectEqual(date.ns, match(text, "Y-m-d H:M:SZ").?.ns);
    }
    for ([_]Bytes{ "0000-02-29 00:00:00.000Z", "0001-01-01 00:00:00.000Z", "9999-12-31 23:59:59.999Z", "1900-02-28 10:00:00.120Z" }) |text| {
        try std.testing.expectEqual(match(text, "Y-m-d H:M:SZ").?.ns, stored(text).?.ns);
    }
    for ([_]Bytes{ "1900-02-29 10:00:00.120Z", "2024-13-01 10:00:00.120Z", "2024-01-01 24:00:00.120Z", "2024-01-01T10:00:00.120Z" }) |text| {
        try std.testing.expectEqual(null, stored(text));
    }
}
test "Add, Sub, AddDate and comparisons" {
    var buf: [48]u8 = undefined;
    const date = parse("2024-01-01 10:00:00.123Z");
    try std.testing.expectEqualStrings("2024-01-01 11:00:00.123Z", date.add(3600 * second).string(&buf));
    try std.testing.expectEqualStrings("2025-03-04 10:00:00.123Z", date.addDate(1, 2, 3).string(&buf));
    try std.testing.expectEqualStrings("2024-01-01 10:00:00.123Z", date.string(&buf));
    try std.testing.expect(parse("2024-01-01 10:30:00.123Z").sub(date) == 1800 * second);
    const dates = [_]Self{ date, parse("2024-01-02 10:00:00.123Z"), parse("2024-01-03 10:00:00.123Z") };
    for (dates, 0..) |l, i| for (dates, 0..) |r, j| {
        try std.testing.expect((l.compare(r) < 0) == (i < j));
        try std.testing.expect((l.compare(r) > 0) == (i > j));
        try std.testing.expect((l.compare(r) == 0) == (i == j));
    };
}

pub fn write(self: Self, writer: *std.Io.Writer) !void {
    var buf: [48]u8 = undefined;
    try @import("../json.zig").writeString(writer, self.string(&buf));
}
pub fn unmarshal(self: *Self, allocator: std.mem.Allocator, source: Bytes) !void {
    const value = try @import("../json.zig").parse(allocator, source, .strict);
    if (value != .null and value != .string) return error.InvalidDate;
    self.* = scan(value);
}
test "DateTime JSON, scan and equality" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Self = .{};
    for ([_]Bytes{ "", "invalid_json", "'123'", "2022-01-01 11:23:45.678" }) |s| {
        if (d.unmarshal(arena.allocator(), s)) |_| {
            return error.ExpectedInvalidJson;
        } else |_| {}
        try std.testing.expect(d.isZero());
    }
    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try d.write(&writer);
    try std.testing.expectEqualStrings("\"\"", writer.buffered());
    try d.unmarshal(arena.allocator(), "\"2022-01-01 11:23:45.678\"");
    writer = .fixed(&buf);
    try d.write(&writer);
    try std.testing.expectEqualStrings("\"2022-01-01 11:23:45.678Z\"", writer.buffered());
    try std.testing.expect(scan(.null).isZero());
    try std.testing.expect(scan(.{ .float = 1.0 }).isZero());
    try std.testing.expect(scan(.{ .integer = 1641024040 }).unix() == 1641024040);
    const first = parse("2024-01-01 10:00:00.123Z");
    try std.testing.expect(first.compare(first) == 0);
    try std.testing.expect(first.compare(parse("2024-01-01 10:00:00.123Z")) == 0);
    try std.testing.expect(first.compare(parse("2024-01-01 10:00:00.124Z")) != 0);
}

test "cast date layouts" {
    var buf: [48]u8 = undefined;
    for ([_]Bytes{
        "Mon, 02 Jan 2006 15:04:05 -0700", "2006-01-02T15:04:05-0700",
        "2006-01-02 15:04:05 -0700 MST",   "2006-01-02 15:04:05-0700",
        "2006-01-02 15:04:05 -07:00",      "2006-01-02 15:04:05 -0700",
        "Mon Jan 02 15:04:05 -0700 2006",
    }) |s| try std.testing.expectEqualStrings("2006-01-02 22:04:05.000Z", parse(s).string(&buf));
    for ([_]Bytes{
        "Mon, 02 Jan 2006 15:04:05 UTC", "Monday, 02-Jan-06 15:04:05 MST",
        "Mon Jan  2 15:04:05 2006",      "Mon Jan  2 15:04:05 MST 2006",
        "2006-01-02T15:04:05",           "2006-01-02 15:04:05Z",
    }) |s| try std.testing.expectEqualStrings("2006-01-02 15:04:05.000Z", parse(s).string(&buf));
    try std.testing.expectEqualStrings("2006-01-02 00:00:00.000Z", parse("02 Jan 2006").string(&buf));
    try std.testing.expectEqualStrings("2006-01-02 22:04:00.000Z", parse("02 Jan 06 15:04 -0700").string(&buf));
    try std.testing.expectEqualStrings("2006-01-02 15:04:00.000Z", parse("02 Jan 06 15:04 MST").string(&buf));
    try std.testing.expectEqualStrings("0000-01-01 15:04:00.000Z", parse("3:04PM").string(&buf));
    try std.testing.expectEqualStrings("0000-01-02 15:04:05.123Z", parse("Jan  2 15:04:05.123456789").string(&buf));
}

// cast interprets named zones without a numeric offset in UTC.
fn zoneName(zone: Bytes) bool {
    if (zone.len < 3) return false;
    for ([_]Bytes{ "ChST", "MeST", "WITA", "GMT" }) |special|
        if (std.mem.eql(u8, zone, special)) return true;
    const signed = if (std.mem.startsWith(u8, zone, "GMT")) zone[3..] else zone;
    if (signed[0] == '+' or signed[0] == '-') {
        for (signed[1..]) |byte| if (!std.ascii.isDigit(byte)) return false;
        return (std.fmt.parseInt(u8, signed[1..], 10) catch return false) <= 23;
    }
    if (signed.len != zone.len or zone.len > 5) return false;
    for (zone) |byte| if (!std.ascii.isUpper(byte)) return false;
    return zone.len == 3 or zone[zone.len - 1] == 'T';
}
test "named zones" {
    for ([_]Bytes{ "ChST", "MeST", "GMT+3", "WITA", "CEST", "UTC", "-07" }) |zone| {
        const input = try std.mem.concat(std.testing.allocator, u8, &.{ "02 Jan 06 15:04 ", zone });
        defer std.testing.allocator.free(input);
        try std.testing.expect(parse(input).compare(parse("2006-01-02 15:04:00")) == 0);
    }
    try std.testing.expect(parse("02 Jan 06 15:04 ABCD").isZero());
}
