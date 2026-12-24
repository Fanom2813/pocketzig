// Ported from: core/fields_list.go
//! The fields of a collection, in their order. Changing the list is for a collection that is not published:
//! pointers to fields are good until the next change.
const std = @import("std");
const json = @import("../tools/json.zig");
const Field = @import("field.zig").Field;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const FieldsList = struct {
    list: std.ArrayList(Field) = .empty,

    pub fn init(arena: Allocator, fields: []const Field) !FieldsList {
        var result: FieldsList = .{};
        for (fields) |field| try result.add(arena, field);
        return result;
    }

    pub fn items(l: *const FieldsList) []Field {
        return l.list.items;
    }

    /// A deep copy in `arena`, made through JSON as Go does.
    pub fn clone(l: *const FieldsList, arena: Allocator) !FieldsList {
        var out: Writer.Allocating = .init(arena);
        try l.write(arena, &out.writer);
        return fromJson(arena, out.written());
    }

    pub fn names(l: *const FieldsList, arena: Allocator) ![]const Bytes {
        const result = try arena.alloc(Bytes, l.list.items.len);
        for (result, l.list.items) |*to, *field| to.* = field.name();
        return result;
    }

    /// Go's AsMap.
    pub fn asMap(l: *const FieldsList, arena: Allocator) !std.StringArrayHashMapUnmanaged(*Field) {
        var result: std.StringArrayHashMapUnmanaged(*Field) = .empty;
        for (l.list.items) |*field| try result.put(arena, field.name(), field);
        return result;
    }

    pub fn getById(l: *const FieldsList, id: Bytes) ?*Field {
        for (l.list.items) |*field| if (std.mem.eql(u8, field.id(), id)) return field;
        return null;
    }

    pub fn getByName(l: *const FieldsList, name: Bytes) ?*Field {
        for (l.list.items) |*field| if (std.mem.eql(u8, field.name(), name)) return field;
        return null;
    }

    pub fn removeById(l: *FieldsList, id: Bytes) void {
        for (l.list.items, 0..) |*field, i| if (std.mem.eql(u8, field.id(), id)) {
            _ = l.list.orderedRemove(i);
            return;
        };
    }

    pub fn removeByName(l: *FieldsList, name: Bytes) void {
        for (l.list.items, 0..) |*field, i| if (std.mem.eql(u8, field.name(), name)) {
            _ = l.list.orderedRemove(i);
            return;
        };
    }

    /// Replaces the field with the same id, or without an id the one with the same name; else appends.
    pub fn add(l: *FieldsList, arena: Allocator, field: Field) !void {
        try l.insert(arena, null, field);
    }

    /// Like `add`, but puts the fields at `position`. A negative one is `add`.
    pub fn addAt(l: *FieldsList, arena: Allocator, position: i64, fields: []const Field) !void {
        const total: i64 = @intCast(l.list.items.len);
        for (fields, 0..) |field, i| {
            const offset: i64 = @intCast(i);
            const at: ?usize = if (position < 0) null else @intCast((if (position > total) total else position) + offset);
            try l.insert(arena, at, field);
        }
    }

    /// An array of field objects or one object.
    pub fn addJson(l: *FieldsList, arena: Allocator, raw: ?Bytes) !void {
        for (try extract(arena, raw)) |field| try l.add(arena, field);
    }

    pub fn addJsonAt(l: *FieldsList, arena: Allocator, position: i64, raw: ?Bytes) !void {
        try l.addAt(arena, position, try extract(arena, raw));
    }

    fn extract(arena: Allocator, raw: ?Bytes) ![]const Field {
        const bytes = raw orelse return &.{};
        if (bytes.len == 0) return &.{};
        const many = fromJson(arena, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try fromJson(arena, try std.mem.concat(arena, u8, &.{ "[", bytes, "]" })),
        };
        return many.list.items;
    }

    fn insert(l: *FieldsList, arena: Allocator, position: ?usize, new_field: Field) !void {
        var field = new_field;
        var at = @min(position orelse l.list.items.len, l.list.items.len);
        const by_name = field.id().len == 0;
        if (by_name) {
            var number: [16]u8 = undefined;
            const checksum = std.fmt.bufPrint(&number, "{d}", .{std.hash.Crc32.hash(field.name())}) catch unreachable;
            const base = try std.mem.concat(arena, u8, &.{ std.meta.activeTag(field).name(), checksum });
            var id: Bytes = base;
            var i: usize = 2;
            while (i < 1000 and l.getById(id) != null) : (i += 1) id = try arena.print("{s}{d}", .{ base, i });
            field.setId(id);
        }
        for (l.list.items, 0..) |*old, i| {
            if (by_name) {
                if (field.name().len == 0 or !std.mem.eql(u8, old.name(), field.name())) continue;
                field.setId(old.id());
            } else if (!std.mem.eql(u8, old.id(), field.id())) continue;
            if (position == null) {
                old.* = field;
                return;
            }
            _ = l.list.orderedRemove(i);
            at = @min(at, l.list.items.len);
            break;
        }
        try l.list.insert(arena, at, field);
    }

    /// Go's UnmarshalJSON and, for an empty or missing column value, Scan.
    pub fn scan(arena: Allocator, raw: ?Bytes) !FieldsList {
        const bytes = raw orelse return .{};
        return if (bytes.len == 0) .{} else fromJson(arena, bytes);
    }

    pub fn fromJson(arena: Allocator, bytes: Bytes) !FieldsList {
        return fromValue(arena, try json.parse(arena, bytes, .strict));
    }

    pub fn fromValue(arena: Allocator, source: json.Value) !FieldsList {
        var result: FieldsList = .{};
        if (source == .null) return result;
        if (source != .array) return error.InvalidJson;
        for (source.array) |item| try result.add(arena, try Field.fromJson(arena, item));
        return result;
    }

    pub fn write(l: *const FieldsList, arena: Allocator, writer: *Writer) !void {
        try writer.writeByte('[');
        for (l.list.items, 0..) |*field, i| {
            if (i > 0) try writer.writeByte(',');
            try field.write(arena, writer);
        }
        try writer.writeByte(']');
    }
};

test {
    _ = @import("fields_list_test.zig");
}
