// Partial port of: plugins/migratecmd/templates.go (missing: the Go templates; a Zig program can not load
// Go migrations)
//! The JavaScript migrations, byte for byte as PocketBase writes them.
const std = @import("std");
const json = @import("../../tools/json.zig");
const Collection = @import("../../core/Collection.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

const types_directive = "/// <reference path=\"../pb_data/types.d.ts\" />\n";

pub const blank = types_directive ++
    \\migrate((app) => {
    \\  // add up queries...
    \\}, (app) => {
    \\  // add down queries...
    \\})
    \\
;

/// All collections, in the order given.
pub fn snapshot(arena: Allocator, collections: []const *const Collection) ![]u8 {
    const list = try arena.alloc(json.Value, collections.len);
    for (list, collections) |*to, c| to.* = .{ .object = try toMap(arena, c) };
    return arena.print(types_directive ++
        \\migrate((app) => {{
        \\  const snapshot = {s};
        \\
        \\  return app.importCollections(snapshot, false);
        \\}}, (app) => {{
        \\  return null;
        \\}})
        \\
    , .{try pretty(arena, .{ .array = list })});
}

fn created(arena: Allocator, c: *const Collection) ![]u8 {
    return arena.print(types_directive ++
        \\migrate((app) => {{
        \\  const collection = new Collection({s});
        \\
        \\  return app.save(collection);
        \\}}, (app) => {{
        \\  const collection = app.findCollectionByNameOrId({s});
        \\
        \\  return app.delete(collection);
        \\}})
        \\
    , .{ try pretty(arena, .{ .object = try toMap(arena, c) }), try quoted(arena, c.id) });
}

fn deleted(arena: Allocator, c: *const Collection) ![]u8 {
    return arena.print(types_directive ++
        \\migrate((app) => {{
        \\  const collection = app.findCollectionByNameOrId({s});
        \\
        \\  return app.delete(collection);
        \\}}, (app) => {{
        \\  const collection = new Collection({s});
        \\
        \\  return app.save(collection);
        \\}})
        \\
    , .{ try quoted(arena, c.id), try pretty(arena, .{ .object = try toMap(arena, c) }) });
}

/// The migration from `old` to `new`, of which one may be missing; null when nothing changed.
pub fn diff(arena: Allocator, new: ?*const Collection, old: ?*const Collection) !?[]u8 {
    const to = new orelse return try deleted(arena, old orelse return error.NoCollection);
    const from = old orelse return try created(arena, to);

    var up: std.ArrayList(u8) = .empty;
    var down: std.ArrayList(u8) = .empty;
    const new_map = try toMap(arena, to);
    const old_map = try toMap(arena, from);

    const excluded: []const Bytes = &.{ "fields", "created", "updated" };
    const changed = try diffMaps(arena, old_map, new_map, excluded);
    if (changed.count() > 0) {
        const reverted = try diffMaps(arena, new_map, old_map, excluded);
        try up.print(arena, "// update collection data\n  unmarshal({s}, collection)\n\n  ", .{try pretty(arena, .{ .object = changed })});
        try down.print(arena, "// update collection data\n  unmarshal({s}, collection)\n\n  ", .{try pretty(arena, .{ .object = reverted })});
    }

    const old_fields = try fieldsOf(old_map);
    const new_fields = try fieldsOf(new_map);

    // Removed fields.
    for (old_fields, 0..) |field, i| {
        const id = try idOf(field);
        if (indexOf(new_fields, id) != null) continue;
        try remove(arena, &up, id);
        try add(arena, &down, "add", i, field);
    }
    // New fields.
    for (new_fields, 0..) |field, i| {
        const id = try idOf(field);
        if (indexOf(old_fields, id) != null) continue;
        try add(arena, &up, "add", i, field);
        try remove(arena, &down, id);
    }
    // Changed fields. A change of the order alone is left out, as in Go.
    for (new_fields, 0..) |field, i| {
        const at = indexOf(old_fields, try idOf(field)) orelse continue;
        if (std.mem.eql(u8, try compact(arena, field), try compact(arena, old_fields[at]))) continue;
        try add(arena, &up, "update", i, field);
        try add(arena, &down, "update", at, old_fields[at]);
    }

    if (up.items.len == 0 and down.items.len == 0) return null;
    const space = " \t\r\n";
    return try arena.print(types_directive ++
        \\migrate((app) => {{
        \\  const collection = app.findCollectionByNameOrId({s})
        \\
        \\  {s}
        \\
        \\  return app.save(collection)
        \\}}, (app) => {{
        \\  const collection = app.findCollectionByNameOrId({s})
        \\
        \\  {s}
        \\
        \\  return app.save(collection)
        \\}})
        \\
    , .{ try quoted(arena, from.id), std.mem.trim(u8, up.items, space), try quoted(arena, to.id), std.mem.trim(u8, down.items, space) });
}

fn add(arena: Allocator, part: *std.ArrayList(u8), what: Bytes, at: usize, field: json.Value) !void {
    try part.print(arena, "// {s} field\n  collection.fields.addAt({d}, new Field({s}))\n\n  ", .{ what, at, try pretty(arena, field) });
}

fn remove(arena: Allocator, part: *std.ArrayList(u8), id: Bytes) !void {
    try part.print(arena, "// remove field\n  collection.fields.removeById({s})\n\n  ", .{try quoted(arena, id)});
}

fn fieldsOf(map: json.Object) ![]const json.Value {
    const fields = map.get("fields") orelse return error.InvalidFields;
    return if (fields == .array) fields.array else error.InvalidFields;
}

fn idOf(field: json.Value) !Bytes {
    const id = field.get("id") orelse return error.InvalidFields;
    return if (id == .string) id.string else error.InvalidFields;
}

fn indexOf(fields: []const json.Value, id: Bytes) ?usize {
    for (fields, 0..) |field, i| {
        const other = idOf(field) catch continue;
        if (std.mem.eql(u8, other, id)) return i;
    }
    return null;
}

/// The collection's JSON without the timestamps and the OAuth2 providers.
fn toMap(arena: Allocator, c: *const Collection) !json.Object {
    var out: Writer.Allocating = .init(arena);
    try c.writeJson(arena, &out.writer);
    var map = (try json.parse(arena, out.written(), .{})).object; // `writeJson` writes an object
    _ = map.orderedRemove("created");
    _ = map.orderedRemove("updated");
    if (map.getPtr("oauth2")) |oauth2| {
        if (oauth2.* == .object) _ = oauth2.object.orderedRemove("providers");
    }
    return map;
}

fn diffMaps(arena: Allocator, old: json.Object, new: json.Object, excluded: []const Bytes) !json.Object {
    var result: json.Object = .empty;
    for (new.keys(), new.values()) |key, value| {
        if (contains(excluded, key)) continue;
        const before = old.get(key) orelse {
            try result.put(arena, key, value);
            continue;
        };
        if (std.mem.eql(u8, try compact(arena, before), try compact(arena, value))) continue;
        if (before == .object and value == .object) {
            const inner = try diffMaps(arena, before.object, value.object, &.{});
            if (inner.count() > 0) try result.put(arena, key, .{ .object = inner });
        } else try result.put(arena, key, value);
    }
    for (old.keys()) |key| {
        if (!result.contains(key) and !contains(excluded, key) and !new.contains(key)) try result.put(arena, key, .null);
    }
    return result;
}

fn contains(list: []const Bytes, key: Bytes) bool {
    for (list) |item| if (std.mem.eql(u8, item, key)) return true;
    return false;
}

fn compact(arena: Allocator, value: json.Value) ![]u8 {
    var out: Writer.Allocating = .init(arena);
    try value.writeOrdered(arena, &out.writer, true);
    return out.written();
}

fn quoted(arena: Allocator, text: Bytes) ![]u8 {
    var out: Writer.Allocating = .init(arena);
    try json.writeString(&out.writer, text);
    return out.written();
}

/// Sorted keys, indented by two spaces after a prefix of two.
fn pretty(arena: Allocator, value: json.Value) ![]u8 {
    var out: Writer.Allocating = .init(arena);
    try indented(arena, &out.writer, value, 1);
    return out.written();
}

/// `depth` counts the prefix too. Collections are a few levels deep.
fn indented(arena: Allocator, w: *Writer, value: json.Value, depth: usize) anyerror!void {
    switch (value) {
        .object => |object| {
            if (object.count() == 0) return w.writeAll("{}");
            const keys = try arena.dupe(Bytes, object.keys());
            std.mem.sort(Bytes, keys, {}, struct {
                fn less(_: void, a: Bytes, b: Bytes) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.less);
            try w.writeByte('{');
            for (keys, 0..) |key, i| {
                try newLine(w, i, depth + 1);
                try json.writeString(w, key);
                try w.writeAll(": ");
                try indented(arena, w, object.get(key).?, depth + 1); // one of its own keys
            }
            try w.writeByte('\n');
            try w.splatByteAll(' ', 2 * depth);
            try w.writeByte('}');
        },
        .array => |array| {
            if (array.len == 0) return w.writeAll("[]");
            try w.writeByte('[');
            for (array, 0..) |item, i| {
                try newLine(w, i, depth + 1);
                try indented(arena, w, item, depth + 1);
            }
            try w.writeByte('\n');
            try w.splatByteAll(' ', 2 * depth);
            try w.writeByte(']');
        },
        else => try value.write(arena, w),
    }
}

fn newLine(w: *Writer, index: usize, depth: usize) Writer.Error!void {
    if (index > 0) try w.writeByte(',');
    try w.writeByte('\n');
    try w.splatByteAll(' ', 2 * depth);
}
