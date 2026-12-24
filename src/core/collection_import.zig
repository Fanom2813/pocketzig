// Ported from: core/collection_import.go
const std = @import("std");
const json = @import("../tools/json.zig");
const validation = @import("../tools/validation/validation.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const validate = @import("collection_validate.zig");
const collections = @import("collections.zig");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Failure = events.Failure;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// ImportCollectionsByMarshaledJSON: `raw` is a JSON array of collections.
pub fn importCollectionsByMarshaledJSON(app: App, arena: Allocator, raw: Bytes, delete_missing: bool, failure: *Failure) !void {
    const parsed = try json.parse(arena, raw, .strict);
    if (parsed != .array) return error.InvalidJson;
    return importCollections(app, arena, parsed.array, delete_missing, failure);
}

/// cast.ToString, for an id or a name.
fn text(arena: Allocator, value: ?json.Value) !Bytes {
    return switch (value orelse return "") {
        .string => |s| s,
        .integer => |i| arena.print("{d}", .{i}),
        .bool => |b| if (b) "true" else "false",
        else => "",
    };
}

fn viewsLast(_: void, a: *Collection, b: *Collection) bool {
    if (a.isView() != b.isView()) return b.isView();
    const created = a.created.compare(b.created);
    if (created != 0) return created < 0;
    return a.updated.compare(b.updated) < 0;
}

fn oldestUpdate(_: void, a: *Collection, b: *Collection) bool {
    return a.updated.compare(b.updated) < 0;
}

/// ImportCollections. Each item is a collection as the API answers it, whole or in parts over the existing one.
/// All or nothing. The collections borrow `items`.
pub fn importCollections(app: App, arena: Allocator, items: []const json.Value, delete_missing: bool, failure: *Failure) !void {
    if (items.len == 0) {
        failure.message = "no collections to import";
        return error.NothingToImport;
    }
    const imported = try arena.alloc(*Collection, items.len);
    var by_id: std.StringHashMapUnmanaged(void) = .empty;
    for (imported, items) |*slot, data| {
        if (data != .object) return error.InvalidJson;
        var identifier = try text(arena, data.object.get("id"));
        if (identifier.len == 0) identifier = try text(arena, data.object.get("name"));
        const existing: ?*Collection = collections.findByNameOrId(app, arena, identifier) catch |err| switch (err) {
            error.NoRows => null,
            else => return err,
        };
        const c = if (existing) |found| try collections.findByNameOrId(app, arena, found.id) else blk: {
            const fresh = try arena.create(Collection);
            fresh.* = .{};
            break :blk fresh;
        };
        const fields = data.object.get("fields");
        // What a client of the import sees of a value of the wrong kind.
        errdefer if (failure.message.len == 0) {
            var kind = c.type;
            if (data.object.get("type")) |v| if (v == .string) {
                kind = v.string;
            };
            if (@import("collection_json_error.zig").explain(arena, kind, data) catch null) |message| failure.message = message;
        };
        if (existing != null and delete_missing and (fields == null or fields.? == .null)) c.fields = .{};
        if (fields != null and fields.? == .null) {
            var without = try data.object.clone(arena);
            _ = without.orderedRemove("fields");
            try c.fromJson(arena, app.io(), .{ .object = without });
        } else try c.fromJson(arena, app.io(), data);

        if (existing) |found| for (found.fields.items()) |f| {
            if (!f.system() and delete_missing) continue;
            if (c.fields.getById(f.id()) != null) continue;
            if (c.fields.getByName(f.name())) |same| {
                if (std.meta.activeTag(same.*) == std.meta.activeTag(f)) same.setId(f.id());
            }
            try c.fields.add(arena, f);
        };
        c.integrity_checks = false;
        slot.* = c;
        try by_id.put(arena, c.id, {});
    }
    std.sort.block(*Collection, imported, {}, viewsLast);

    const Run = struct {
        arena: Allocator,
        imported: []const *Collection,
        by_id: *const std.StringHashMapUnmanaged(void),
        delete_missing: bool,
        failure: *Failure,

        fn run(r: @This(), tx: App) anyerror!void {
            const existing = try r.arena.dupe(*Collection, try collections.findAll(tx, r.arena, &.{}));
            std.sort.block(*Collection, existing, {}, oldestUpdate);
            var previous: std.StringHashMapUnmanaged(*Collection) = .empty;
            for (existing) |c| {
                c.integrity_checks = false;
                try previous.put(r.arena, c.id, c);
            }
            if (r.delete_missing) for (existing) |c| {
                if (r.by_id.contains(c.id) or c.system) continue;
                try db.delete(tx, r.arena, .{ .collection = c }, r.failure);
            };
            for (r.imported) |c| db.saveNoValidate(tx, r.arena, .{ .collection = c }, r.failure) catch |err| {
                const reason = if (r.failure.message.len > 0) r.failure.message else @errorName(err);
                r.failure.message = try r.arena.print("failed to save collection \"{s}\": {s}", .{ c.name, reason });
                return err;
            };
            for (r.imported) |c| {
                const errors = try validate.run(tx, r.arena, c, previous.get(c.id) orelse c);
                if (errors.entries.items.len == 0) continue;
                const message = try r.arena.print("Data validations failed for collection \"{s}\" ({s}):\n{s}", .{
                    c.name, c.id, try indented(r.arena, try errors.json(r.arena, .ozzo)),
                });
                var outer: validation.Errors = .{};
                try outer.field(r.arena, "collections", validation.newError("validation_collections_import_failure", message));
                r.failure.errors = outer;
                return error.Validation;
            }
        }
    };
    try app.runInTransaction(Run{
        .arena = arena, .imported = imported, .by_id = &by_id, .delete_missing = delete_missing, .failure = failure,
    }, Run.run);
}

/// Compact JSON with an indent of two spaces.
fn indented(arena: Allocator, compact: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (compact) |c| {
        if (in_string) {
            try out.append(arena, c);
            if (escaped) escaped = false else if (c == '\\') escaped = true else if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '}', ']' => {
                depth -|= 1;
                try newLine(arena, &out, depth);
            },
            else => {},
        }
        try out.append(arena, c);
        switch (c) {
            '{', '[' => {
                depth += 1;
                try newLine(arena, &out, depth);
            },
            ',' => try newLine(arena, &out, depth),
            ':' => try out.append(arena, ' '),
            else => {},
        }
    }
    return out.items;
}

fn newLine(arena: Allocator, out: *std.ArrayList(u8), depth: usize) !void {
    try out.append(arena, '\n');
    for (0..depth) |_| try out.appendSlice(arena, "  ");
}
