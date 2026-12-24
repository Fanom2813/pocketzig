// Partial port of: core/record_model.go (the values of a record and `areValuesEqual`), github.com/spf13/cast v1.10.0
// basic.go, number.go (only the conversions PocketBase uses), tools/list/list.go ToUniqueStringSlice
// (missing: casts of Go types that no record value has)
//! What a record holds. A value owns nothing: its bytes live in the arena of whoever made it.
const std = @import("std");
const json = @import("../tools/json.zig");
const list = @import("../tools/list.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const GeoPoint = @import("../tools/types/json.zig").GeoPoint;
const DbValue = @import("../db/value.zig").Value;
const File = @import("../tools/filesystem/file.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

/// The value of a password field. Shared by pointer between a record and its copies, as in Go.
pub const Password = struct {
    hash: Bytes = "",
    plain: Bytes = "",
    /// Why hashing failed; validation and saving report it.
    last_error: ?anyerror = null,
};

/// One value of a file field that has a new file: the name of a stored one, or the new one.
pub const FileItem = union(enum) {
    name: Bytes,
    file: *const File,

    pub fn fileName(item: FileItem) Bytes {
        return switch (item) {
            .name => |name| name,
            .file => |file| file.name,
        };
    }
};

pub const Value = union(enum) {
    null,
    bool: bool,
    integer: i64,
    float: f64,
    text: Bytes,
    date: DateTime,
    /// Multiple select, relation and file.
    list: []const Bytes,
    geo: GeoPoint,
    /// The raw text of a JSON field, "" for Go's empty JSONRaw (written as null).
    json: Bytes,
    password: *Password,
    /// Arrays and objects from requests and hooks that no field has converted.
    any: json.Value,
    /// A new file, as in the value of a single file field (Go's *filesystem.File).
    file: *const File,
    /// The value of a multiple file field while it has new files.
    files: []const FileItem,

    /// A value of a request body. Numbers become floats, as Go decodes them.
    pub fn fromJson(source: json.Value) Value {
        return switch (source) {
            .null => .null,
            .bool => |x| .{ .bool = x },
            .integer => |x| .{ .float = @floatFromInt(x) },
            .float => |x| .{ .float = x },
            .string => |x| .{ .text = x },
            .array, .object => .{ .any = source },
        };
    }

    /// For hooks and the picker. Allocates in `arena`.
    pub fn toJson(value: Value, arena: Allocator) !json.Value {
        return switch (value) {
            .null => .null,
            .bool => |x| .{ .bool = x },
            .integer => |x| .{ .integer = x },
            .float => |x| .{ .float = x },
            .text => |x| .{ .string = x },
            .date => .{ .string = try value.toString(arena) },
            .list => |items| {
                const array = try arena.alloc(json.Value, items.len);
                for (array, items) |*to, from| to.* = .{ .string = from };
                return .{ .array = array };
            },
            .geo => |x| x.asMap(arena),
            .json => |x| if (x.len == 0) .null else json.parse(arena, x, .{}),
            .password => |x| .{ .string = x.plain },
            .any => |x| x,
            .file => |x| fileObject(arena, x),
            .files => |items| {
                const array = try arena.alloc(json.Value, items.len);
                for (array, items) |*to, item| to.* = switch (item) {
                    .name => |name| .{ .string = name },
                    .file => |file| try fileObject(arena, file),
                };
                return .{ .array = array };
            },
        };
    }

    /// Go's `toSliceValue` of a file field: the new files and the names, without empty and repeated names.
    pub fn fileItems(value: Value, arena: Allocator) Allocator.Error![]const FileItem {
        var result: std.ArrayList(FileItem) = .empty;
        switch (value) {
            .file => |file| try result.append(arena, .{ .file = file }),
            .files => |items| {
                var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
                for (items) |item| {
                    if (item == .name and item.name.len == 0) continue;
                    if (!(try seen.getOrPut(arena, item.fileName())).found_existing) try result.append(arena, item);
                }
            },
            // A list in a list counts when it has one file or name, as toSliceValue of Go does.
            .any => |source| if (source == .array) {
                var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
                for (source.array) |entry| {
                    const inner = try fromJson(entry).fileItems(arena);
                    if (inner.len != 1) continue;
                    if (!(try seen.getOrPut(arena, inner[0].fileName())).found_existing) try result.append(arena, inner[0]);
                }
            } else for (try value.toStringSlice(arena)) |name| try result.append(arena, .{ .name = name }),
            else => for (try value.toStringSlice(arena)) |name| try result.append(arena, .{ .name = name }),
        }
        return result.items;
    }

    /// The value of a file field with these items: names alone are kept as text.
    pub fn ofFiles(arena: Allocator, items: []const FileItem, multiple: bool) Allocator.Error!Value {
        if (!multiple) {
            if (items.len == 0) return .{ .text = "" };
            return switch (items[items.len - 1]) {
                .name => |name| .{ .text = name },
                .file => |file| .{ .file = file },
            };
        }
        for (items) |item| {
            if (item == .file) return .{ .files = items };
        }
        const names = try arena.alloc(Bytes, items.len);
        for (names, items) |*name, item| name.* = item.name;
        return .{ .list = names };
    }

    /// `cast.ToString`.
    pub inline fn toString(value: Value, arena: Allocator) Allocator.Error!Bytes {
        return if (value == .text) value.text else value.otherToString(arena);
    }

    fn otherToString(value: Value, arena: Allocator) Allocator.Error!Bytes {
        return switch (value) {
            .text, .json => |x| if (value == .json and x.len == 0) "null" else x,
            .bool => |x| if (x) "true" else "false",
            .integer => |x| arena.print("{d}", .{x}),
            .float => |x| if (std.math.isNan(x)) "NaN" else if (std.math.isInf(x)) (if (x > 0) "+Inf" else "-Inf") else arena.print("{d}", .{x}),
            .date => |x| {
                var buffer: [48]u8 = undefined;
                return arena.dupe(u8, x.string(&buffer));
            },
            .geo => |x| {
                var out: Writer.Allocating = .init(arena);
                writeGeo(&out.writer, x) catch return error.OutOfMemory;
                return out.written();
            },
            .null, .list, .password, .any, .file, .files => "",
        };
    }

    /// `cast.ToBool`.
    pub fn toBool(value: Value) bool {
        return switch (value) {
            .bool => |x| x,
            .integer => |x| x != 0,
            .float => |x| x != 0,
            .text => |x| for ([_]Bytes{ "1", "t", "T", "TRUE", "true", "True" }) |yes| {
                if (std.mem.eql(u8, x, yes)) break true;
            } else false,
            else => false,
        };
    }

    /// `cast.ToFloat64`.
    pub fn toFloat(value: Value) f64 {
        return switch (value) {
            .bool => |x| @floatFromInt(@intFromBool(x)),
            .integer => |x| @floatFromInt(x),
            .float => |x| x,
            .text => |x| parseFloat(x),
            .any => 0,
            else => 0,
        };
    }

    /// `cast.ToInt`: a text with decimals is cut at the point, other bases follow Go's prefixes.
    pub fn toInt(value: Value) i64 {
        return switch (value) {
            .bool => |x| @intFromBool(x),
            .integer => |x| x,
            .float => |x| if (std.math.isNan(x)) 0 else std.math.lossyCast(i64, x),
            .text => |x| parseInt(x),
            else => 0,
        };
    }

    /// `list.ToUniqueStringSlice`: without empty and repeated items. Items borrow the value.
    pub fn toStringSlice(value: Value, arena: Allocator) Allocator.Error![]const Bytes {
        const source: json.Value = switch (value) {
            // Go can not cast a file to a string, so a list with one gives nothing.
            .null, .date, .geo, .password, .file, .files => return &.{},
            .bool => |x| .{ .bool = x },
            .integer => |x| .{ .integer = x },
            .float => .{ .string = try value.toString(arena) },
            .text => |x| .{ .string = x },
            .any => |x| x,
            .json => |x| blk: {
                const parsed = json.parse(arena, x, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return &.{},
                };
                if (parsed != .array) return &.{};
                for (parsed.array) |item| if (item != .string and item != .null) return &.{};
                break :blk parsed;
            },
            .list => |items| {
                var set: std.StringArrayHashMapUnmanaged(void) = .empty;
                for (items) |item| if (item.len > 0) try set.put(arena, item, {});
                return set.keys();
            },
        };
        return list.uniqueStrings(arena, source);
    }

    /// `types.ParseDateTime`.
    pub fn toDateTime(value: Value, arena: Allocator) Allocator.Error!DateTime {
        return switch (value) {
            .date => |x| x,
            .integer => |x| .fromUnix(x),
            .null, .list, .password, .any, .file, .files => .{},
            else => .parse(try value.toString(arena)),
        };
    }

    /// `areValuesEqual`.
    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .bool => |x| x == b.bool,
            .integer => |x| x == b.integer,
            .float => |x| x == b.float,
            .text => |x| std.mem.eql(u8, x, b.text),
            .json => |x| std.mem.eql(u8, x, b.json),
            .date => |x| x.ns == b.date.ns,
            .list => |x| x.len == b.list.len and for (x, b.list) |l, r| {
                if (!std.mem.eql(u8, l, r)) break false;
            } else true,
            .geo => |x| x.lon == b.geo.lon and x.lat == b.geo.lat,
            .password => |x| std.mem.eql(u8, x.hash, b.password.hash) and std.mem.eql(u8, x.plain, b.password.plain),
            .any => false,
            .file => |x| x == b.file,
            .files => |x| x.len == b.files.len and for (x, b.files) |l, r| {
                if (!std.meta.eql(l, r) and !(l == .name and r == .name and std.mem.eql(u8, l.name, r.name))) break false;
            } else true,
        };
    }

    /// As PocketBase writes it in an answer. `arena` is only used for objects.
    pub fn write(value: Value, arena: Allocator, writer: *Writer) !void {
        switch (value) {
            .null => try writer.writeAll("null"),
            .bool => |x| try writer.writeAll(if (x) "true" else "false"),
            .integer => |x| try writer.print("{d}", .{x}),
            .float => |x| try json.writeFloat(writer, x),
            .text => |x| try json.writeString(writer, x),
            .date => |x| try x.write(writer),
            .list => |items| {
                try writer.writeByte('[');
                for (items, 0..) |item, i| {
                    if (i > 0) try writer.writeByte(',');
                    try json.writeString(writer, item);
                }
                try writer.writeByte(']');
            },
            .geo => |x| try writeGeo(writer, x),
            .json => |x| try writeRaw(arena, writer, x),
            .password => |x| try json.writeString(writer, x.plain),
            .any => |x| try x.writeOrdered(arena, writer, true),
            .file => |x| try writeFile(writer, x),
            .files => |items| {
                try writer.writeByte('[');
                for (items, 0..) |item, i| {
                    if (i > 0) try writer.writeByte(',');
                    switch (item) {
                        .name => |name| try json.writeString(writer, name),
                        .file => |file| try writeFile(writer, file),
                    }
                }
                try writer.writeByte(']');
            },
        }
    }

    /// The value as SQLite gets it, after the field's driver value rules. Text may live in `arena`.
    pub fn toDb(value: Value, arena: Allocator) !DbValue {
        return switch (value) {
            .null => .null,
            .bool => |x| .{ .boolean = x },
            .integer => |x| .{ .integer = x },
            .float => |x| .{ .float = x },
            .text => |x| .{ .text = x },
            .json => |x| if (x.len == 0) .null else .{ .text = x },
            .date => .{ .text = try value.toString(arena) },
            .password => |x| .{ .text = x.hash },
            .list, .geo, .any, .file, .files => {
                var out: Writer.Allocating = .init(arena);
                try value.write(arena, &out.writer);
                return .{ .text = out.written() };
            },
        };
    }

    /// The inverse of `toDb` as far as the row alone tells: the field's `prepareValue` does the rest.
    pub fn fromDb(source: DbValue) Value {
        return switch (source) {
            .null => .null,
            .boolean => |x| .{ .bool = x },
            .integer => |x| .{ .integer = x },
            .float => |x| .{ .float = x },
            .text, .blob => |x| .{ .text = x },
        };
    }
};

fn fileObject(arena: Allocator, file: *const File) Allocator.Error!json.Value {
    var object: json.Object = .empty;
    try object.put(arena, "name", .{ .string = file.name });
    try object.put(arena, "originalName", .{ .string = file.original_name });
    try object.put(arena, "size", .{ .integer = file.size });
    return .{ .object = object };
}

fn writeFile(writer: *Writer, file: *const File) Writer.Error!void {
    try writer.writeAll("{\"name\":");
    try json.writeString(writer, file.name);
    try writer.writeAll(",\"originalName\":");
    try json.writeString(writer, file.original_name);
    try writer.print(",\"size\":{d}}}", .{file.size});
}

fn writeGeo(writer: *Writer, point: GeoPoint) !void {
    try writer.writeAll("{\"lon\":");
    try json.writeFloat(writer, point.lon);
    try writer.writeAll(",\"lat\":");
    try json.writeFloat(writer, point.lat);
    try writer.writeByte('}');
}

/// Writes raw JSON as Go's encoder rewrites it: no space between tokens and every string in its shortest form.
pub fn writeRaw(arena: Allocator, writer: *Writer, raw: Bytes) !void {
    if (raw.len == 0) return writer.writeAll("null");
    var start: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        switch (raw[i]) {
            ' ', '\t', '\r', '\n' => {
                try writer.writeAll(raw[start..i]);
                i += 1;
                start = i;
            },
            '"' => {
                var end = i + 1;
                var escaped = false;
                while (end < raw.len and raw[end] != '"') : (end += 1) {
                    if (raw[end] == '\\') {
                        escaped = true;
                        end += 1;
                    }
                }
                end = @min(end + 1, raw.len);
                try writer.writeAll(raw[start..i]);
                const token = raw[i..end];
                if (escaped) {
                    const parsed = try json.parse(arena, token, .{});
                    try json.writeString(writer, parsed.string);
                } else if (token.len >= 2) try json.writeString(writer, token[1 .. token.len - 1]);
                i = end;
                start = i;
            },
            else => i += 1,
        }
    }
    try writer.writeAll(raw[start..]);
}

fn parseFloat(text: Bytes) f64 {
    // Zig takes digit separators everywhere, Go only after a base prefix.
    if (text.len == 0 or std.mem.findScalar(u8, text, '_') != null) return 0;
    return std.fmt.parseFloat(f64, text) catch 0;
}

fn parseInt(text: Bytes) i64 {
    var digits = text;
    if (std.mem.findScalar(u8, text, '.')) |dot| {
        const head = text[0..dot];
        const rest = text[dot + 1 ..];
        const sign: usize = if (head.len > 0 and (head[0] == '-' or head[0] == '+')) 1 else 0;
        for (head[sign..]) |c| if (!std.ascii.isDigit(c)) return 0;
        for (rest) |c| if (!std.ascii.isDigit(c)) return 0;
        digits = if (head.len == sign) "0" else head;
    }
    if (std.mem.findScalar(u8, digits, '_') != null) return 0;
    const sign: usize = if (digits.len > 0 and (digits[0] == '-' or digits[0] == '+')) 1 else 0;
    const body = digits[sign..];
    // A leading zero means octal in Go.
    const octal = body.len > 1 and body[0] == '0' and std.ascii.isDigit(body[1]);
    return std.fmt.parseInt(i64, digits, if (octal) 8 else 0) catch 0;
}

const testing = std.testing;

test "casts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("123.456", try (Value{ .float = 123.456 }).toString(a));
    try testing.expectEqualStrings("1000000000000000000000", try (Value{ .float = 1e21 }).toString(a));
    try testing.expectEqual(12, (Value{ .text = "12.9" }).toInt());
    try testing.expectEqual(8, (Value{ .text = "010" }).toInt());
    try testing.expectEqual(0, (Value{ .text = "1e3" }).toInt());
    try testing.expectEqual(1000, (Value{ .text = "1e3" }).toFloat());
    try testing.expectEqual(2, (try (Value{ .text = "[\"a\",\"b\",\"a\",\"\"]" }).toStringSlice(a)).len);
    var out: Writer.Allocating = .init(a);
    try writeRaw(a, &out.writer, "{ \"a\\u0041\" : [1, \"x y\"] }");
    try testing.expectEqualStrings("{\"aA\":[1,\"x y\"]}", out.written());
}
