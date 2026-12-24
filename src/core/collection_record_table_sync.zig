// Ported from: core/collection_record_table_sync.go
const std = @import("std");
const query = @import("../db/query.zig");
const table = @import("../db/table.zig");
const dbutils = @import("../tools/dbutils.zig");
const random = @import("../tools/security/random.zig");
const validation = @import("../tools/validation/validation.zig");
const events = @import("events.zig");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Failure = events.Failure;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

fn execute(app: App, arena: Allocator, q: query.Query, failure: *Failure) !void {
    const compiled = try q.compile(arena);
    var diagnostic: @import("../db/sqlite.zig").Diagnostic = .{};
    app.exec(compiled.sql, compiled.values, &diagnostic) catch |err| {
        failure.message = try arena.dupe(u8, diagnostic.message());
        return err;
    };
}

fn hasTable(app: App, name: Bytes) !bool {
    var lease = try app.reader();
    defer lease.release();
    return table.exists(lease.connection, name);
}

/// SyncRecordTableSchema. `old` is null for a new collection.
pub fn syncRecordTableSchema(app: App, arena: Allocator, new: *const Collection, old: ?*const Collection, failure: *Failure) !void {
    if (new.isView()) return;
    const Run = struct {
        arena: Allocator,
        new: *const Collection,
        old: ?*const Collection,
        failure: *Failure,

        fn run(r: @This(), tx: App) anyerror!void {
            return sync(tx, r.arena, r.new, r.old, r.failure);
        }
    };
    try app.runInTransaction(Run{ .arena = arena, .new = new, .old = old, .failure = failure }, Run.run);
    // Only an optimization.
    app.exec("PRAGMA optimize", &.{}, null) catch {};
}

fn written(arena: Allocator, c: *const Collection) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    try c.fields.write(arena, &out.writer);
    return out.written();
}

fn sync(app: App, arena: Allocator, new: *const Collection, old_or_null: ?*const Collection, failure: *Failure) !void {
    const old = blk: {
        if (old_or_null) |old| if (try hasTable(app, old.name)) break :blk old;
        var columns: std.ArrayList(query.ColumnDefinition) = .empty;
        for (new.fields.items()) |*f| try columns.append(arena, .{ .name = f.name(), .type = f.columnType() });
        // The order of a Go map as dbx writes it.
        std.mem.sort(query.ColumnDefinition, columns.items, {}, struct {
            fn less(_: void, a: query.ColumnDefinition, b: query.ColumnDefinition) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        try execute(app, arena, try query.createTable(arena, new.name, columns.items, &.{}), failure);
        return createIndexes(app, arena, new, failure);
    };

    const rename = !std.ascii.eqlIgnoreCase(old.name, new.name);
    const same_indexes = old.indexes.items.len == new.indexes.items.len and for (old.indexes.items, new.indexes.items) |a, b| {
        if (!std.mem.eql(u8, a, b)) break false;
    } else true;
    const reindex = rename or !same_indexes or !std.mem.eql(u8, try written(arena, old), try written(arena, new));

    if (reindex) try dropIndexes(app, arena, old, failure);
    // Go's query builder leaves "{{}}" as it is in the statement of an empty name, which SQLite refuses.
    if (rename and new.name.len == 0) {
        failure.message = "SQL logic error: unrecognized token: \"{\" (1)";
        return error.Sqlite;
    }
    if (rename) try execute(app, arena, try query.renameTable(arena, old.name, new.name), failure);

    for (old.fields.items()) |*f| {
        if (new.fields.getById(f.id()) != null) continue;
        execute(app, arena, try query.dropColumn(arena, new.name, f.name()), failure) catch |err|
            return columnFailure(arena, "drop", f.name(), err, failure);
    }

    // Through temporary names, so that two fields can swap theirs.
    var renames: std.ArrayList([2]Bytes) = .empty;
    for (new.fields.items()) |*f| {
        const before = old.fields.getById(f.id());
        if (before) |b| if (std.mem.eql(u8, b.name(), f.name())) continue;
        const temporary = try temporaryName(app, arena, "", f.name());
        try renames.append(arena, .{ temporary, f.name() });
        const step = if (before) |b|
            try query.renameColumn(arena, new.name, b.name(), temporary)
        else
            try query.addColumn(arena, new.name, temporary, f.columnType());
        execute(app, arena, step, failure) catch |err|
            return columnFailure(arena, if (before != null) "rename" else "add", if (before) |b| b.name() else f.name(), err, failure);
    }
    for (renames.items) |r| try execute(app, arena, try query.renameColumn(arena, new.name, r[0], r[1]), failure);

    try normalizeSingleVsMultiple(app, arena, new, old, failure);
    if (reindex) try createIndexes(app, arena, new, failure);
}

/// Go's "failed to <verb> column <name> - <error>".
fn columnFailure(arena: Allocator, verb: Bytes, name: Bytes, err: anyerror, failure: *Failure) anyerror {
    failure.message = try arena.print("failed to {s} column {s} - {s}", .{ verb, name, failure.message });
    return err;
}

fn temporaryName(app: App, arena: Allocator, prefix: Bytes, name: Bytes) !Bytes {
    const source: std.Random.IoSource = .{ .io = app.io() };
    var suffix: [5]u8 = undefined;
    try random.pseudorandomString(source.interface(), &suffix, random.default_alphabet);
    return std.mem.concat(arena, u8, &.{ prefix, name, &suffix });
}

const to_multiple =
    \\UPDATE {{{{{0s}}}}} set [[{1s}]] = (
    \\    CASE
    \\        WHEN COALESCE([[{2s}]], '') = ''
    \\        THEN '[]'
    \\        ELSE (
    \\            CASE
    \\                WHEN json_valid([[{2s}]]) AND json_type([[{2s}]]) == 'array'
    \\                THEN [[{2s}]]
    \\                ELSE json_array([[{2s}]])
    \\            END
    \\        )
    \\    END
    \\)
;
const to_single =
    \\UPDATE {{{{{0s}}}}} set [[{1s}]] = (
    \\    CASE
    \\        WHEN COALESCE([[{2s}]], '[]') = '[]'
    \\        THEN ''
    \\        ELSE (
    \\            CASE
    \\                WHEN json_valid([[{2s}]]) AND json_type([[{2s}]]) == 'array'
    \\                THEN COALESCE(json_extract([[{2s}]], '$[#-1]'), '')
    \\                ELSE [[{2s}]]
    \\            END
    \\        )
    \\    END
    \\)
;

const View = struct { name: Bytes, sql: Bytes };

fn views(app: App, arena: Allocator) ![]const View {
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare("SELECT `name`, `sql` FROM `sqlite_master` WHERE sql is not null AND `type`='view'");
    defer statement.finish();
    var result: std.ArrayList(View) = .empty;
    while (try statement.step()) try result.append(arena, .{
        .name = try arena.dupe(u8, statement.column(0).text),
        .sql = try arena.dupe(u8, statement.column(1).text),
    });
    return result.items;
}

fn normalizeSingleVsMultiple(app: App, arena: Allocator, new: *const Collection, old: *const Collection, failure: *Failure) !void {
    for (new.fields.items()) |*f| {
        const was = if (old.fields.getById(f.id())) |b| b.isMultiple() else false;
        if (was == f.isMultiple()) continue;

        // SQLite refuses the column changes while a view uses the table.
        const saved = try views(app, arena);
        for (saved) |view| {
            const sql = try arena.print("DROP VIEW IF EXISTS {s}", .{try table.quoteName(arena, view.name)});
            try execute(app, arena, query.raw(sql), failure);
        }
        const temporary = try temporaryName(app, arena, "_", f.name());
        try execute(app, arena, try query.renameColumn(arena, new.name, f.name(), temporary), failure);
        try execute(app, arena, try query.addColumn(arena, new.name, f.name(), f.columnType()), failure);
        const copy = if (f.isMultiple())
            try arena.print(to_multiple, .{ new.name, f.name(), temporary })
        else
            try arena.print(to_single, .{ new.name, f.name(), temporary });
        try execute(app, arena, query.raw(copy), failure);
        try execute(app, arena, try query.dropColumn(arena, new.name, temporary), failure);
        // As written, without the placeholders of the query builder.
        for (saved) |view| try app.exec(view.sql, &.{}, null);
    }
}

fn dropIndexes(app: App, arena: Allocator, c: *const Collection, failure: *Failure) !void {
    if (c.isView()) return;
    for (c.indexes.items) |raw| {
        const parsed = try dbutils.parseIndex(arena, raw);
        if (parsed.index_name.len == 0) {
            failure.message = try arena.print("failed to dop index - missing index name: {s}", .{raw});
            return error.InvalidIndex;
        }
        try execute(app, arena, query.raw(try arena.print("DROP INDEX IF EXISTS [[{s}]]", .{parsed.index_name})), failure);
    }
}

fn createIndexes(app: App, arena: Allocator, c: *const Collection, failure: *Failure) !void {
    if (c.isView()) return;
    var errors: validation.Errors = .{};
    for (c.indexes.items, 0..) |raw, i| {
        var parsed = try dbutils.parseIndex(arena, raw);
        parsed.table_name = c.name;
        const key = try arena.print("{d}", .{i});
        const invalid = "validation_invalid_index_expression";
        if (!parsed.isValid()) {
            try errors.field(arena, key, validation.newError(invalid, "Invalid CREATE INDEX expression."));
            continue;
        }
        execute(app, arena, query.raw(try parsed.build(arena)), failure) catch {
            try errors.field(arena, key, validation.newError(invalid, try arena.print("Failed to create index {s} - {s}.", .{ parsed.index_name, failure.message })));
        };
    }
    if (errors.entries.items.len > 0) {
        failure.errors = .{};
        try failure.errors.put(arena, "indexes", .{ .nested = errors });
        return error.Validation;
    }
}
