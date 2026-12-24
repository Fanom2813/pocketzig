// Partial port of: core/collection_query.go (missing: CollectionQuery for callers, IsCollectionNameUnique,
// TruncateCollection, normalizeViewQueryId, resaveViewsWithChangedFields; they go with saving and views)
//! Reading `_collections`, and the cache: one snapshot of all of them with a count of its users.
const std = @import("std");
const json = @import("../tools/json.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const Published = @import("../tools/published.zig").Published;
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Field = @import("field.zig").Field;
const FieldsList = @import("fields_list.zig").FieldsList;
const Statement = @import("../db/sqlite.zig").Statement;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// All collections at one moment. It and everything in it is read only. `release` it once.
pub const Snapshot = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    refs: std.atomic.Value(u32) = .init(1),
    /// In the order of the table.
    all: []const *Collection = &.{},
    by_id: std.StringHashMapUnmanaged(*Collection) = .empty,
    /// Keys in lower case.
    by_name: std.StringHashMapUnmanaged(*Collection) = .empty,

    pub fn acquire(s: *Snapshot) *Snapshot {
        _ = s.refs.fetchAdd(1, .monotonic);
        return s;
    }

    pub fn release(s: *Snapshot) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = s.gpa;
        s.arena.deinit();
        gpa.destroy(s);
    }

    /// FindCachedCollectionByNameOrId: the id as written, the name in any case.
    pub fn find(s: *const Snapshot, name_or_id: Bytes) ?*const Collection {
        if (s.by_id.get(name_or_id)) |c| return c;
        var buffer: [256]u8 = undefined;
        if (name_or_id.len > buffer.len) {
            for (s.all) |c| if (std.ascii.eqlIgnoreCase(c.name, name_or_id)) return c;
            return null;
        }
        return s.by_name.get(std.ascii.lowerString(&buffer, name_or_id));
    }
};

pub const Cache = struct {
    published: Published(Snapshot) = .{},
    /// Held from reading the database to publishing, so that an older read never replaces a newer one.
    loading: std.Io.Mutex = .init,

    pub fn get(cache: *Cache) ?*Snapshot {
        return cache.published.acquire();
    }

    /// Takes over the caller's reference of `next`.
    pub fn publish(cache: *Cache, io: std.Io, next: ?*Snapshot) void {
        cache.published.publish(io, next);
    }
};

const columns = "`id`, `system`, `type`, `name`, `fields`, `indexes`, `listRule`, `viewRule`, `createRule`, `updateRule`, `deleteRule`, `options`, `created`, `updated`";

fn readRow(arena: Allocator, statement: *Statement) !*Collection {
    const Row = struct {
        fn text(a: Allocator, s: *Statement, i: usize) !?Bytes {
            return switch (s.column(i)) {
                .text, .blob => |x| try a.dupe(u8, x),
                else => null,
            };
        }
    };
    const c = try arena.create(Collection);
    c.* = .{
        .id = try Row.text(arena, statement, 0) orelse "",
        .system = switch (statement.column(1)) {
            .integer => |x| x != 0,
            else => false,
        },
        .type = try Row.text(arena, statement, 2) orelse "",
        .name = try Row.text(arena, statement, 3) orelse "",
        .fields = try FieldsList.scan(arena, try Row.text(arena, statement, 4)),
        .list_rule = try Row.text(arena, statement, 6),
        .view_rule = try Row.text(arena, statement, 7),
        .create_rule = try Row.text(arena, statement, 8),
        .update_rule = try Row.text(arena, statement, 9),
        .delete_rule = try Row.text(arena, statement, 10),
        .created = DateTime.parse(try Row.text(arena, statement, 12) orelse ""),
        .updated = DateTime.parse(try Row.text(arena, statement, 13) orelse ""),
    };
    if (try Row.text(arena, statement, 5)) |raw| if (raw.len > 0) {
        const parsed = try json.parse(arena, raw, .strict);
        if (parsed != .null) {
            if (parsed != .array) return error.InvalidIndexes;
            for (parsed.array) |item| {
                if (item != .string) return error.InvalidIndexes;
                try c.indexes.append(arena, item.string);
            }
        }
    };
    if (try Row.text(arena, statement, 11)) |raw| if (raw.len > 0) {
        try c.readOptions(arena, try json.parse(arena, raw, .strict));
    };
    c.markAsNotNew();
    try c.buildShape(arena);
    return c;
}

fn query(app: App, arena: Allocator, tail: Bytes, values: []const Bytes) ![]const *Collection {
    var reader = try app.reader();
    defer reader.release();
    const sql = try std.mem.concat(arena, u8, &.{ "SELECT " ++ columns ++ " FROM `_collections`", tail });
    const statement = try reader.connection.prepare(sql);
    defer statement.finish();
    for (values, 1..) |value, i| try statement.bind(@intCast(i), .{ .text = value });
    var list: std.ArrayList(*Collection) = .empty;
    while (try statement.step()) try list.append(arena, try readRow(arena, statement));
    return list.items;
}

/// FindAllCollections, from the database. No types means all. The result is in `arena` and can be edited.
pub fn findAll(app: App, arena: Allocator, types: []const Bytes) ![]const *Collection {
    var tail: std.ArrayList(u8) = .empty;
    var values: std.ArrayList(Bytes) = .empty;
    for (types) |t| {
        if (t.len == 0) continue;
        try tail.appendSlice(arena, if (values.items.len == 0) " WHERE `type` IN (?" else ",?");
        try values.append(arena, t);
    }
    if (values.items.len > 0) try tail.append(arena, ')');
    try tail.appendSlice(arena, " ORDER BY rowid ASC");
    return query(app, arena, tail.items, values.items);
}

/// FindCollectionByNameOrId, from the database. `error.NoRows` when there is none.
pub fn findByNameOrId(app: App, arena: Allocator, name_or_id: Bytes) !*Collection {
    const lower = try std.ascii.allocLowerString(arena, name_or_id);
    const found = try query(app, arena, " WHERE `id` = ? OR LOWER(`name`) = ? LIMIT 1", &.{ name_or_id, lower });
    return if (found.len > 0) found[0] else error.NoRows;
}

/// A new snapshot of the database, with one reference for the caller.
pub fn load(app: App) !*Snapshot {
    const gpa = app.shared.gpa;
    const s = try gpa.create(Snapshot);
    s.* = .{ .gpa = gpa, .arena = .init(gpa) };
    errdefer s.release();
    const arena = s.arena.allocator();
    s.all = try findAll(app, arena, &.{});
    for (s.all) |c| {
        try s.by_id.put(arena, c.id, c);
        const entry = try s.by_name.getOrPut(arena, try std.ascii.allocLowerString(arena, c.name));
        if (!entry.found_existing) entry.value_ptr.* = c;
    }
    return s;
}

/// ReloadCachedCollections.
pub fn reload(app: App) !void {
    const cache = &app.shared.cache;
    cache.loading.lockUncancelable(app.io());
    defer cache.loading.unlock(app.io());
    app.shared.cache.publish(app.io(), try load(app));
}

pub const Reference = struct { collection: *const Collection, fields: []const *const Field };

/// The relation fields that point at `collection_id`, by the collections of `all` in their order
/// (FindCollectionReferences on `findAll`, FindCachedCollectionReferences on a snapshot).
pub fn findReferences(arena: Allocator, all: []const *Collection, collection_id: Bytes, exclude: []const Bytes) ![]const Reference {
    var result: std.ArrayList(Reference) = .empty;
    next: for (all) |c| {
        for (exclude) |id| if (std.mem.eql(u8, id, c.id)) continue :next;
        var found: std.ArrayList(*const Field) = .empty;
        for (c.fields.items()) |*f| {
            if (f.* == .relation and std.mem.eql(u8, f.relation.collection_id, collection_id)) try found.append(arena, f);
        }
        if (found.items.len > 0) try result.append(arena, .{ .collection = c, .fields = found.items });
    }
    return result.items;
}
