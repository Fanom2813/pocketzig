// Ported from: core/record_query_expand.go
// Partial port of: apis/record_helpers.go (only expandFetch; the enrich hooks and autoResolveRecordsFlags are in
// apis/record_enrich.zig, which runs them with `ViewRuleFetch.enrich`)
//! Expanding relations, with one query for each relation of a level and one for the ids of a back relation.
const std = @import("std");
const fexpr = @import("../tools/fexpr.zig");
const dbutils = @import("../tools/dbutils.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const filters = @import("../tools/search/filter.zig");
const expression = @import("../db/expression.zig");
const query = @import("../db/query.zig");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Record = @import("Record.zig");
const Relation = @import("field.zig").Relation;
const Snapshot = @import("collections.zig").Snapshot;
const RequestInfo = @import("request_info.zig");
const record_query = @import("record_query.zig");
const RecordFieldResolver = @import("record_field_resolver.zig").RecordFieldResolver;
const max_nested_rels = @import("record_field_resolver_runner.zig").max_nested_rels;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Diagnostic = fexpr.Diagnostic;

/// How many records of a back relation one record gets.
const back_relation_limit = 1000;

/// Gets the related records of `ids`. `collection` is the one of the relation. A message for the client goes to
/// the diagnostic.
pub const Fetch = struct {
    context: *anyopaque,
    func: *const fn (context: *anyopaque, arena: Allocator, relation: *const Relation, collection: *const Collection, ids: []const Bytes, diagnostic: *Diagnostic) anyerror![]*Record,
};

/// Expands and their errors.
pub const Failed = std.StringArrayHashMapUnmanaged(Bytes);

pub const Expander = struct {
    app: App,
    /// Must live as long as the records: the expanded ones and their names are in it.
    arena: Allocator,
    /// The expanded records use its collections: hold it as long as them.
    collections: *const Snapshot,
    /// Without it all related records are fetched.
    fetch: ?Fetch = null,

    pub fn expandRecord(e: Expander, record: *Record, expands: []const Bytes) !Failed {
        return e.expandRecords(&.{record}, expands);
    }

    /// The records are of one collection. Fails only for memory: what went wrong is in the result.
    pub fn expandRecords(e: Expander, records: []const *Record, expands: []const Bytes) !Failed {
        var failed: Failed = .empty;
        for (try normalizeExpands(e.arena, expands)) |path| {
            var diagnostic: Diagnostic = .{};
            e.expand(records, path, 1, &diagnostic) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => try failed.put(e.arena, path, if (diagnostic.message.len > 0) diagnostic.message else @errorName(err)),
            };
        }
        return failed;
    }

    fn expand(e: Expander, records: []const *Record, path: Bytes, level: u32, diagnostic: *Diagnostic) anyerror!void {
        const arena = e.arena;
        if (path.len == 0 or level > max_nested_rels or records.len == 0) return;
        const main = records[0].collection;

        const dot = std.mem.findScalar(u8, path, '.');
        const name = path[0 .. dot orelse path.len];

        var back: Relation = .{};
        const relation: *const Relation = if (splitBack(name)) |via| blk: {
            const collection = e.collections.find(via[0]) orelse
                return fexpr.fail(arena, diagnostic, "couldn't find back-related collection {s}", .{try fexpr.quote(arena, via[0])});
            const none = "couldn't find back-relation field {s} in collection {s}";
            const field = relationField(collection, via[1]) orelse
                return fexpr.fail(arena, diagnostic, none, .{ try fexpr.quote(arena, via[1]), try fexpr.quote(arena, collection.name) });
            if (!std.mem.eql(u8, field.collection_id, main.id)) {
                return fexpr.fail(arena, diagnostic, none, .{ try fexpr.quote(arena, via[1]), try fexpr.quote(arena, collection.name) });
            }
            try e.setBackIds(records, name, collection, field);
            const unique = try dbutils.findSingleColumnUniqueIndex(arena, collection.indexes.items, field.name) != null;
            back = .{
                .name = name,
                .max_select = if (unique) 1 else std.math.maxInt(i32),
                .collection_id = collection.id,
                .hidden = field.hidden,
            };
            break :blk &back;
        } else blk: {
            break :blk relationField(main, name) orelse return fexpr.fail(arena, diagnostic, "couldn't find relation field {s} in collection {s}", .{
                try fexpr.quote(arena, name), try fexpr.quote(arena, main.name),
            });
        };

        var ids: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (records) |record| {
            for (try record.getStringSlice(relation.name)) |id| try ids.put(arena, id, {});
        }

        const related = e.collections.find(relation.collection_id) orelse return error.NoRows;
        const rels = if (e.fetch) |f|
            try f.func(f.context, arena, relation, related, ids.keys(), diagnostic)
        else
            try record_query.findRecordsByIds(e.app, arena, related, ids.keys());

        if (dot) |i| try e.expand(rels, path[i + 1 ..], level + 1, diagnostic);

        var by_id: std.StringHashMapUnmanaged(*Record) = .empty;
        for (rels) |rel| try by_id.put(arena, rel.id, rel);

        for (records) |record| {
            // The "expand" key is in the answer even when nothing is there.
            if (record.expanded == null) record.expanded = .empty;
            var valid: std.ArrayList(*Record) = .empty;
            for (try record.getStringSlice(relation.name)) |id| {
                if (by_id.get(id)) |rel| try valid.append(arena, rel);
            }
            if (valid.items.len == 0) continue;

            // Keep what an earlier path expanded further down. The map was made above, so `.?` can not fail.
            const old: []const *Record = if (record.expanded.?.getPtr(relation.name)) |value| switch (value.*) {
                .one => |*one| one[0..1],
                .many => |many| many,
                .value => &.{},
            } else &.{};
            for (old) |before| {
                const map = before.expanded orelse continue;
                for (valid.items) |rel| {
                    if (std.mem.eql(u8, rel.id, before.id) and rel != before) try rel.mergeExpand(map);
                }
            }
            try record.setExpand(relation.name, if (relation.max_select > 1) .{ .many = valid.items } else .{ .one = valid.items[0] });
        }
    }

    /// Puts the ids of the records that point back at each record under `name`, with one query for all of them.
    fn setBackIds(e: Expander, records: []const *Record, name: Bytes, collection: *const Collection, field: *const Relation) !void {
        const arena = e.arena;
        var found: std.StringArrayHashMapUnmanaged(std.ArrayList(Bytes)) = .empty;
        try found.ensureTotalCapacity(arena, records.len);
        for (records) |record| found.putAssumeCapacity(record.id, .empty);

        const terms = try arena.alloc(expression.Term, found.count());
        for (terms, found.keys()) |*term, id| term.* = expression.term(id);

        const id_column = try std.mem.concat(arena, u8, &.{ "[[", collection.name, ".id]]" });
        const column = try std.mem.concat(arena, u8, &.{ collection.name, ".", field.name });
        const multiple = field.max_select > 1;
        const from = if (multiple)
            try arena.dupe(Bytes, &.{ collection.name, try std.mem.concat(arena, u8, &.{ try dbutils.jsonEach(arena, column), " __je" }) })
        else
            try arena.dupe(Bytes, &.{collection.name});
        const ref_column = if (multiple) "__je.value" else column;
        const select: query.Select = .{
            .columns = try arena.dupe(Bytes, &.{ id_column, try std.mem.concat(arena, u8, &.{ "[[", ref_column, "]]" }) }),
            .from = from,
            .where = .{ .in = .{ .column = ref_column, .values = terms } },
        };
        const compiled = try (try select.build(arena)).compile(arena);

        var lease = try e.app.reader();
        defer lease.release();
        const statement = try lease.connection.prepare(compiled.sql);
        defer statement.finish();
        try statement.bindAll(compiled.values);
        while (try statement.step()) {
            const ref = switch (statement.column(1)) {
                .text, .blob => |text| text,
                else => continue,
            };
            const ids = found.getPtr(ref) orelse continue;
            if (ids.items.len >= back_relation_limit) continue;
            const id = switch (statement.column(0)) {
                .text, .blob => |text| text,
                else => continue,
            };
            // A record that names the same id twice comes twice, one after the other.
            if (ids.items.len > 0 and std.mem.eql(u8, ids.items[ids.items.len - 1], id)) continue;
            try ids.append(arena, try arena.dupe(u8, id));
        }

        for (records) |record| {
            const ids = found.get(record.id) orelse continue;
            if (ids.items.len > 0) try record.setRaw(name, .{ .list = ids.items });
        }
    }
};

/// The `Fetch` of the API: only the records that the view rules show to the request.
pub const ViewRuleFetch = struct {
    app: App,
    collections: *const Snapshot,
    request_info: *const RequestInfo,
    now: DateTime,
    /// Runs the enrich hooks and the visibility flags of the fetched records.
    enrich: ?Enrich = null,

    pub const Enrich = struct {
        context: *anyopaque,
        func: *const fn (context: *anyopaque, info: *const RequestInfo, records: []const *Record) anyerror!void,
    };

    pub fn fetch(f: *ViewRuleFetch) Fetch {
        return .{ .context = f, .func = run };
    }

    fn run(context: *anyopaque, arena: Allocator, relation: *const Relation, collection: *const Collection, ids: []const Bytes, diagnostic: *Diagnostic) anyerror![]*Record {
        const f: *ViewRuleFetch = @ptrCast(@alignCast(context));
        const info = try arena.create(RequestInfo);
        info.* = f.request_info.*;
        info.context = RequestInfo.context_expand;

        var select = try record_query.byIdsQuery(arena, collection, ids);
        if (!info.hasSuperuserAuth()) {
            if (relation.hidden) return fexpr.fail(arena, diagnostic, "only superusers can expand hidden field {s}", .{try fexpr.quote(arena, relation.name)});
            const rule = collection.view_rule orelse
                return fexpr.fail(arena, diagnostic, "only superusers can view collection {s} records", .{try fexpr.quote(arena, collection.name)});
            if (rule.len > 0 and ids.len > 0) {
                var names: filters.Names = .{};
                var resolver: RecordFieldResolver = .{
                    .arena = arena,
                    .collections = f.collections,
                    .base_collection = collection,
                    .request_info = info,
                    .allow_hidden_fields = true,
                    .names = &names,
                    .now = f.now,
                };
                try select.andWhere(arena, try filters.buildExpr(rule, .{
                    .arena = arena,
                    .resolver = resolver.fieldResolver(),
                    .names = &names,
                    .now = f.now,
                    .diagnostic = diagnostic,
                }));
                try resolver.updateQuery(&select, diagnostic);
            }
        }

        const records: []*Record = if (ids.len == 0) &.{} else try record_query.all(f.app, arena, collection, select);
        if (f.enrich) |hook| try hook.func(hook.context, info, records);
        return records;
    }
};

fn relationField(collection: *const Collection, name: Bytes) ?*const Relation {
    const field = collection.field(name) orelse return null;
    return if (field.* == .relation) &field.relation else null;
}

/// Without spaces and empty parts, repeated paths and paths that a longer one covers.
pub fn normalizeExpands(arena: Allocator, paths: []const Bytes) Allocator.Error![]const Bytes {
    var clean: std.ArrayList(Bytes) = .empty;
    for (paths) |path| {
        const trimmed = std.mem.trim(u8, try std.mem.replaceOwned(u8, arena, path, " ", ""), ".");
        if (trimmed.len > 0) try clean.append(arena, trimmed);
    }
    var result: std.StringArrayHashMapUnmanaged(void) = .empty;
    next: for (clean.items, 0..) |path, i| {
        for (clean.items, 0..) |other, j| {
            if (i != j and other.len > path.len and other[path.len] == '.' and std.mem.startsWith(u8, other, path)) continue :next;
        }
        try result.put(arena, path, {});
    }
    return result.keys();
}

fn isWord(text: Bytes) bool {
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return text.len > 0;
}

/// "collection_via_field", or the deprecated "collection(field)".
fn splitBack(name: Bytes) ?[2]Bytes {
    if (std.mem.findScalar(u8, name, '(')) |open| {
        if (name[name.len - 1] != ')') return null;
        const collection = name[0..open];
        const field = name[open + 1 .. name.len - 1];
        return if (isWord(collection) and isWord(field)) .{ collection, field } else null;
    }
    if (!isWord(name) or name.len < 7) return null;
    const i = std.mem.findLast(u8, name[1 .. name.len - 1], "_via_") orelse return null;
    return .{ name[0 .. i + 1], name[i + 6 ..] };
}

test {
    _ = @import("record_query_expand_test.zig");
}
