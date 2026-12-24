// Ported from: tools/filesystem/blob/hex.go
// Partial port of: tools/filesystem/internal/s3blob/s3/s3.go (only escapePath, escapeQuery and escape; with the parts of net/url that they rest on)
//! Escaping of URLs and keys. Every function writes into a list or gives a new string in the arena.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const List = std.ArrayList(u8);

/// What stays as it is.
pub const Safe = enum {
    /// AWS: only the unreserved characters.
    aws,
    /// url.PathEscape.
    segment,
    /// The fragment of a URL.
    fragment,
    /// url.QueryEscape; a space becomes "+".
    query,

    fn has(safe: Safe, c: u8) bool {
        if (std.ascii.isAlphanumeric(c)) return true;
        return std.mem.findScalar(u8, switch (safe) {
            .aws, .query => "-._~",
            .segment => "-._~$&+=:@",
            .fragment => "-._~!$&()*+,/:;=?@",
        }, c) != null;
    }
};

pub fn append(out: *List, arena: Allocator, text: Bytes, safe: Safe) !void {
    const digits = "0123456789ABCDEF";
    for (text) |c| {
        if (safe.has(c)) {
            try out.append(arena, c);
        } else if (safe == .query and c == ' ') {
            try out.append(arena, '+');
        } else {
            try out.appendSlice(arena, &.{ '%', digits[c >> 4], digits[c & 15] });
        }
    }
}

pub fn escape(arena: Allocator, text: Bytes, safe: Safe) !Bytes {
    var out: List = try .initCapacity(arena, text.len);
    try append(&out, arena, text, safe);
    return out.items;
}

/// Every part between the slashes escaped for AWS.
pub fn path(arena: Allocator, text: Bytes) !Bytes {
    var out: List = try .initCapacity(arena, text.len);
    var parts = std.mem.splitScalar(u8, text, '/');
    var first = true;
    while (parts.next()) |part| : (first = false) {
        if (!first) try out.append(arena, '/');
        try append(&out, arena, part, .aws);
    }
    return out.items;
}

pub const Pair = struct { key: Bytes, value: Bytes };

/// escapeQuery: sorted by key, the values of one key in the order given.
pub fn query(arena: Allocator, pairs: []Pair) !Bytes {
    std.mem.sort(Pair, pairs, {}, struct {
        fn less(_: void, a: Pair, b: Pair) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.less);
    var out: List = .empty;
    for (pairs) |pair| {
        if (out.items.len > 0) try out.append(arena, '&');
        try append(&out, arena, pair.key, .aws);
        try out.append(arena, '=');
        try append(&out, arena, pair.value, .aws);
    }
    return out.items;
}

/// url.PathUnescape, or url.QueryUnescape with `plus`. error.InvalidEscape for a "%" without two hex digits.
pub fn unescape(arena: Allocator, text: Bytes, plus: bool) error{ OutOfMemory, InvalidEscape }!Bytes {
    var out: List = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        var c = text[i];
        if (c == '%') {
            if (text.len - i < 3) return error.InvalidEscape;
            const high = std.fmt.charToDigit(text[i + 1], 16) catch return error.InvalidEscape;
            const low = std.fmt.charToDigit(text[i + 2], 16) catch return error.InvalidEscape;
            c = high * 16 + low;
            i += 2;
        } else if (plus and c == '+') {
            c = ' ';
        }
        // Never longer than the text.
        out.appendAssumeCapacity(c);
    }
    return out.items;
}

/// blob.HexEscape: the bytes that `should` picks become "__0x..__". Only ASCII is ever picked, so bytes do
/// as well as runes.
pub fn hex(arena: Allocator, text: Bytes, comptime should: fn (text: Bytes, i: usize) bool) !Bytes {
    var out: List = try .initCapacity(arena, text.len);
    for (text, 0..) |c, i| {
        if (should(text, i)) {
            try out.print(arena, "__0x{x}__", .{c});
        } else {
            try out.append(arena, c);
        }
    }
    return out.items;
}

/// blob.HexUnescape.
pub fn unhex(arena: Allocator, text: Bytes) !Bytes {
    if (std.mem.find(u8, text, "__0x") == null) return text;
    var out: List = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], "__0x")) {
            const start = i + 4;
            const end = std.mem.findScalarPos(u8, text, start, '_') orelse text.len;
            if (std.mem.startsWith(u8, text[end..], "__")) {
                if (std.fmt.parseInt(i32, text[start..end], 16)) |number| {
                    // Go writes U+FFFD for what is no rune.
                    var rune = std.math.cast(u21, number) orelse 0xfffd;
                    if (!std.unicode.utf8ValidCodepoint(rune)) rune = 0xfffd;
                    var encoded: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(rune, &encoded) catch unreachable; // A valid code point.
                    // An escape is at least as long as the rune it stands for.
                    out.appendSliceAssumeCapacity(encoded[0..len]);
                    i = end + 2;
                    continue;
                } else |_| {}
            }
        }
        out.appendAssumeCapacity(text[i]);
        i += 1;
    }
    return out.items;
}

const testing = std.testing;

test "EscapePath" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~%20%21%40%23%24%25%5E%26%2A%28%29%2B%3D%7B%7D%5B%5D%3F%3E%3C%5C%7C%2C%60%27%22/%40sub1/%40sub2/a/b/c/1/2/3",
        try path(arena.allocator(), "/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~ !@#$%^&*()+={}[]?><\\|,`'\"/@sub1/@sub2/a/b/c/1/2/3"),
    );
}

test "EscapeQuery" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const special = "/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~ !@#$%^&*()+={}[]?><\\|,`'\"";
    const escaped = "%2FABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~%20%21%40%23%24%25%5E%26%2A%28%29%2B%3D%7B%7D%5B%5D%3F%3E%3C%5C%7C%2C%60%27%22";
    var pairs = [_]Pair{ .{ .key = "abc", .value = "123" }, .{ .key = special, .value = special } };
    try testing.expectEqualStrings(escaped ++ "=" ++ escaped ++ "&abc=123", try query(arena.allocator(), &pairs));
}

test "hex and unhex" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a/é_b", try unhex(a, "a__0x2f____0xe9___b"));
    try testing.expectEqualStrings("__0xzz__ __0x41_", try unhex(a, "__0xzz__ __0x41_"));
    try testing.expectEqualStrings("\u{fffd}", try unhex(a, "__0x7fffffff__"));
}
