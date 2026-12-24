// Ported from: net/url/url.go
//! The query strings of Go's `net/url`, as far as OAuth2 needs them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const Param = struct { name: Bytes, value: Bytes };

/// Go's `url.QueryEscape`.
pub fn escape(w: *Writer, text: Bytes) Writer.Error!void {
    for (text) |b| switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => try w.writeByte(b),
        ' ' => try w.writeByte('+'),
        else => try w.print("%{X:0>2}", .{b}),
    };
}

/// Puts `param` in `list`, replacing one of the same name.
pub fn set(arena: Allocator, list: *std.ArrayList(Param), param: Param) Allocator.Error!void {
    for (list.items) |*item| {
        if (std.mem.eql(u8, item.name, param.name)) {
            item.value = param.value;
            return;
        }
    }
    try list.append(arena, param);
}

fn lessThan(_: void, a: Param, b: Param) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Go's `url.Values.Encode`: sorted by name. Sorts `params` in place.
pub fn encode(w: *Writer, params: []Param) Writer.Error!void {
    std.mem.sort(Param, params, {}, lessThan);
    for (params, 0..) |param, i| {
        if (i > 0) try w.writeByte('&');
        try escape(w, param.name);
        try w.writeByte('=');
        try escape(w, param.value);
    }
}

fn unescape(arena: Allocator, text: Bytes) ![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '+' => out.appendAssumeCapacity(' '),
        '%' => {
            if (text.len - i < 3) return error.InvalidEscape;
            const high = std.fmt.charToDigit(text[i + 1], 16) catch return error.InvalidEscape;
            const low = std.fmt.charToDigit(text[i + 2], 16) catch return error.InvalidEscape;
            out.appendAssumeCapacity(high * 16 + low);
            i += 2;
        },
        else => |b| out.appendAssumeCapacity(b),
    };
    return out.items;
}

/// Go's `url.ParseQuery`, where the first value of a name counts.
pub fn parseQuery(arena: Allocator, query: Bytes) ![]const Param {
    var list: std.ArrayList(Param) = .empty;
    var parts = std.mem.splitScalar(u8, query, '&');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (std.mem.findScalar(u8, part, ';') != null) return error.InvalidSemicolon;
        const at = std.mem.findScalar(u8, part, '=') orelse part.len;
        const name = try unescape(arena, part[0..at]);
        const value = try unescape(arena, part[@min(at + 1, part.len)..]);
        for (list.items) |item| {
            if (std.mem.eql(u8, item.name, name)) break;
        } else try list.append(arena, .{ .name = name, .value = value });
    }
    return list.items;
}
