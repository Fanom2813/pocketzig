// Ported from: encoding/json/v2 as far as the options of fields and collections use it
//! JSON of option structs: the names are the snake_case names in camelCase, read on top of the old value.
const std = @import("std");
const json = @import("../tools/json.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const ReadError = Allocator.Error || error{InvalidJson};

/// "only_int" -> "onlyInt"; "url" words are written in capitals where Go does.
pub fn jsonName(comptime name: Bytes) Bytes {
    comptime {
        for ([_][2]Bytes{
            .{ "convert_urls", "convertURLs" }, .{ "auth_url", "authURL" }, .{ "token_url", "tokenURL" },
            .{ "user_info_url", "userInfoURL" }, .{ "avatar_url", "avatarURL" },
        }) |special| if (std.mem.eql(u8, special[0], name)) return special[1];
        var out: Bytes = "";
        var up = false;
        for (name) |c| {
            if (c == '_') {
                up = true;
                continue;
            }
            out = out ++ &[_]u8{if (up) std.ascii.toUpper(c) else c};
            up = false;
        }
        return out;
    }
}

/// Fields of the struct that `source` does not name keep their value; unknown names are ignored.
pub fn read(comptime T: type, arena: Allocator, target: *T, source: json.Value) ReadError!void {
    if (source == .null) return;
    if (source != .object) return error.InvalidJson;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        const key = comptime jsonName(name);
        if (source.object.get(key)) |item| try readValue(Field, arena, &@field(target, name), item);
    }
}

pub fn readValue(comptime T: type, arena: Allocator, target: *T, source: json.Value) ReadError!void {
    if (T == json.Value) {
        if (source != .object and source != .null) return error.InvalidJson;
        target.* = source;
    } else if (T == bool) {
        target.* = switch (source) {
            .null => false,
            .bool => |x| x,
            else => return error.InvalidJson,
        };
    } else if (T == Bytes) {
        target.* = switch (source) {
            .null => "",
            .string => |x| x,
            else => return error.InvalidJson,
        };
    } else if (T == i64) {
        target.* = switch (source) {
            .null => 0,
            .integer => |x| x,
            else => return error.InvalidJson,
        };
    } else if (T == f64) {
        target.* = if (source == .null) 0 else source.number() orelse return error.InvalidJson;
    } else if (T == DateTime) {
        target.* = switch (source) {
            .null => .{},
            .string => |x| .parse(x),
            else => return error.InvalidJson,
        };
    } else switch (@typeInfo(T)) {
        .optional => |optional| {
            if (source == .null) {
                target.* = null;
                return;
            }
            var child: optional.child = target.* orelse if (optional.child == Bytes) "" else std.mem.zeroes(optional.child);
            try readValue(optional.child, arena, &child, source);
            target.* = child;
        },
        .pointer => |pointer| {
            if (source == .null) {
                target.* = &.{};
                return;
            }
            if (source != .array) return error.InvalidJson;
            const items = try arena.alloc(pointer.child, source.array.len);
            for (items, source.array) |*item, from| {
                item.* = if (pointer.child == Bytes) "" else .{};
                try readValue(pointer.child, arena, item, from);
            }
            target.* = items;
        },
        .@"struct" => if (source == .null) {
            target.* = .{};
        } else try read(T, arena, target, source),
        else => @compileError("no JSON reading for " ++ @typeName(T)),
    }
}

/// Names of the struct in byte order, as Go writes a map.
pub fn sortedNames(comptime T: type) []const Bytes {
    comptime {
        @setEvalBranchQuota(100_000);
        const names = @typeInfo(T).@"struct".field_names;
        var sorted: [names.len]Bytes = undefined;
        for (names, 0..) |name, i| {
            var at = i;
            while (at > 0 and std.mem.lessThan(u8, jsonName(name), jsonName(sorted[at - 1]))) : (at -= 1) sorted[at] = sorted[at - 1];
            sorted[at] = name;
        }
        const final = sorted;
        return &final;
    }
}

/// A struct in the order of its declaration, as Go writes a struct. An empty `secret` or `client_secret` is left out.
/// With `redact` those two are left out always.
pub fn write(value: anytype, arena: Allocator, writer: *Writer, redact: bool) !void {
    try writer.writeByte('{');
    var first = true;
    try writeMembers(value, arena, writer, redact, &first);
    try writer.writeByte('}');
}

/// The members without the braces, so that two structs can share one object.
pub fn writeMembers(value: anytype, arena: Allocator, writer: *Writer, redact: bool, first: *bool) !void {
    const T = @TypeOf(value);
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const secret = comptime std.mem.eql(u8, name, "secret") or std.mem.eql(u8, name, "client_secret");
        const skip = if (secret) redact or @field(value, name).len == 0 else false;
        if (!skip) {
            try writeKey(writer, comptime jsonName(name), first);
            try writeValue(@field(value, name), arena, writer, redact);
        }
    }
}

pub fn writeKey(writer: *Writer, key: Bytes, first: *bool) !void {
    if (!first.*) try writer.writeByte(',');
    first.* = false;
    try json.writeString(writer, key);
    try writer.writeByte(':');
}

pub fn writeValue(value: anytype, arena: Allocator, writer: *Writer, redact: bool) anyerror!void {
    const T = @TypeOf(value);
    if (T == json.Value) {
        if (value == .null) return writer.writeAll("{}");
        return value.writeOrdered(arena, writer, true);
    } else if (T == bool) {
        try writer.writeAll(if (value) "true" else "false");
    } else if (T == Bytes) {
        try json.writeString(writer, value);
    } else if (T == i64) {
        try writer.print("{d}", .{value});
    } else if (T == f64) {
        try (json.Value{ .float = value }).write(arena, writer);
    } else if (T == DateTime) {
        try value.write(writer);
    } else switch (@typeInfo(T)) {
        .optional => if (value) |child| try writeValue(child, arena, writer, redact) else try writer.writeAll("null"),
        .pointer => {
            try writer.writeByte('[');
            for (value, 0..) |item, i| {
                if (i > 0) try writer.writeByte(',');
                try writeValue(item, arena, writer, redact);
            }
            try writer.writeByte(']');
        },
        .@"struct" => try write(value, arena, writer, redact),
        else => @compileError("no JSON writing for " ++ @typeName(T)),
    }
}
