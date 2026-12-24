// Ported from: tools/types/json_array.go, json_map.go, json_raw.go, geo_point.go
const std = @import("std");
const json = @import("../json.zig");
const Value = json.Value;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Writer = std.Io.Writer;

pub const Container = enum {
    array,
    object,
    /// Destination and decoded values use the request arena.
    pub fn scan(kind: Container, allocator: Allocator, dest: *Value, input: ?Bytes) !void {
        dest.* = if (kind == .array) .{ .array = &.{} } else .{ .object = .empty };
        const s = input orelse return;
        if (s.len == 0) return;
        const v = try json.parse(allocator, s, .strict);
        if (v == .null) return;
        if ((kind == .array and v != .array) or (kind == .object and v != .object)) return error.InvalidContainer;
        dest.* = v;
    }
};

pub fn write(allocator: Allocator, value: Value, writer: *Writer) !void {
    try value.writeOrdered(allocator, writer, true);
}

pub const JsonRaw = struct {
    bytes: Bytes = "",
    /// Arena owns the result. Raw byte inputs need no validation.
    pub fn scan(allocator: Allocator, input: ?Bytes) !JsonRaw {
        return .{ .bytes = try allocator.dupe(u8, input orelse "") };
    }
    pub fn fromValue(allocator: Allocator, item_value: Value) !JsonRaw {
        if (item_value == .null) return .{};
        if (item_value == .string) return scan(allocator, item_value.string);
        var out = Writer.Allocating.init(allocator);
        defer out.deinit();
        try write(allocator, item_value, &out.writer);
        return .{ .bytes = try out.toOwnedSlice() };
    }
    pub fn string(self: JsonRaw) Bytes {
        return self.value() orelse "null";
    }
    pub fn value(self: JsonRaw) ?Bytes {
        return if (self.bytes.len == 0) null else self.bytes;
    }
};

pub const GeoPoint = struct {
    lon: f64 = 0,
    lat: f64 = 0,
    pub fn scan(self: *GeoPoint, allocator: Allocator, input: ?Bytes) !void {
        const s = input orelse return;
        if (s.len == 0) return;
        const v = try json.parse(allocator, s, .strict);
        if (v == .null) {
            self.* = .{};
            return;
        }
        if (v != .object) return error.InvalidPoint;
        inline for (.{ "lon", "lat" }) |key| {
            if (v.get(key)) |field| @field(self, key) = if (field == .null) 0 else field.number() orelse return error.InvalidPoint;
        }
    }
    pub fn asMap(self: GeoPoint, allocator: Allocator) !Value {
        var obj: json.Object = .empty;
        errdefer obj.deinit(allocator);
        try obj.put(allocator, "lon", .{ .float = self.lon });
        try obj.put(allocator, "lat", .{ .float = self.lat });
        return .{ .object = obj };
    }
};

test "JsonArray and JsonMap scan, reset, deterministic serialization, get and set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var value: Value = .null;
    for ([_]Container{ .array, .object }) |kind| {
        const empty: Bytes = if (kind == .array) "[]" else "{}";
        for ([_]?Bytes{ null, "", empty, "invalid_json", "1,2,3", "\"\"", "\"test\"", "123", if (kind == .array) "[1, 2, 3" else "{\"test\": 1" }, 0..) |s, i| {
            if (kind.scan(allocator, &value, s)) |_| {
                try std.testing.expect(i < 3);
            } else |_| try std.testing.expect(i >= 3);
            try std.testing.expectEqualStrings(empty, (try JsonRaw.fromValue(allocator, value)).string());
        }
    }
    for ([_]Bytes{ "[1, 2, 3]", "[1, \"test\"]", "[\"test1\",\"test2\",\"test3\"]", "{\"test\": 1}", "{\"test\":[1,2,3]}", "{\"test2\":\"lorem\",\"test1\":123}" }, [_]Bytes{ "[1,2,3]", "[1,\"test\"]", "[\"test1\",\"test2\",\"test3\"]", "{\"test\":1}", "{\"test\":[1,2,3]}", "{\"test1\":123,\"test2\":\"lorem\"}" }) |s, expected| {
        const kind: Container = if (s[0] == '[') .array else .object;
        try kind.scan(allocator, &value, s);
        try std.testing.expectEqualStrings(expected, (try JsonRaw.fromValue(allocator, value)).string());
    }
    try value.object.put(allocator, "test2", .{ .string = "lorem\xc3" });
    try std.testing.expectEqualStrings("{\"test1\":123,\"test2\":\"lorem�\"}", (try JsonRaw.fromValue(allocator, value)).string());
    try value.object.put(allocator, "test", .{ .integer = 123 });
    try std.testing.expect(value.get("missing") == null and value.get("test").?.integer == 123);
    try value.object.put(allocator, "a", .{ .integer = 123 });
    try std.testing.expect(value.get("a").?.integer == 123);
    try value.object.put(allocator, "b", .{ .string = "test" });
    try value.object.put(allocator, "a", .null);
    try std.testing.expect(value.get("a").? == .null);
    try std.testing.expectEqualStrings("test", value.get("b").?.string);
    const mixed: Value = .{ .array = &.{ .{ .integer = 1 }, .{ .string = "test\xc3" } } };
    try std.testing.expectEqualStrings("[1,\"test�\"]", (try JsonRaw.fromValue(allocator, mixed)).string());
}
test "JsonRaw preserves bytes and SQL null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]?Bytes{ null, "", "{}", "[]", "123", "\"\"", "test", "{\"invalid\"", "{\"test\":1}", "[1,2,3]", "{\"demo\":123}", "{\"test\":123}", "\x00\x01\x02" }) |s| {
        const raw = try JsonRaw.scan(allocator, s);
        if (s == null or s.?.len == 0) {
            try std.testing.expect(raw.value() == null);
            try std.testing.expectEqualStrings("null", raw.string());
        } else {
            try std.testing.expectEqualStrings(s.?, raw.value().?);
            try std.testing.expectEqualStrings(s.?, raw.string());
        }
    }
    try std.testing.expectEqualStrings("123", (try JsonRaw.fromValue(allocator, .{ .integer = 123 })).string());
}
test "GeoPoint scan, map and value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]GeoPoint{ .{}, .{ .lon = -10, .lat = 20.123 } }, [_]Bytes{ "{\"lon\":0,\"lat\":0}", "{\"lon\":-10,\"lat\":20.123}" }) |point, expected| {
        const value = try point.asMap(allocator);
        try std.testing.expect(value.get("lon").?.float == point.lon and value.get("lat").?.float == point.lat);
        var out = Writer.Allocating.init(allocator);
        try value.write(allocator, &out.writer);
        try std.testing.expectEqualStrings(expected, out.written());
    }
    var point: GeoPoint = .{ .lon = 1, .lat = 2 };
    for ([_]?Bytes{ null, "", "{}", "0", "[]", "{\"lon\":\"1.23\",\"lat\":\"4.56\"}" }, 0..) |s, i| {
        if (point.scan(allocator, s)) |_| {
            try std.testing.expect(i < 3);
        } else |_| try std.testing.expect(i >= 3);
        try std.testing.expect(point.lon == 1 and point.lat == 2);
    }
    try point.scan(allocator, "{\"lon\":1.23,\"lat\":4.56}");
    try std.testing.expect(point.lon == 1.23 and point.lat == 4.56);
}
