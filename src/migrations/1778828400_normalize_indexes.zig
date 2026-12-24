// Ported from: migrations/1778828400_normalize_indexes.go
//! Adds the indexes that only SQLite knows to their collections and saves these again.
const std = @import("std");
const system = @import("system.zig");
const collections = @import("../core/collections.zig");
const dbutils = @import("../tools/dbutils.zig");
const Collection = @import("../core/Collection.zig");
const Tx = system.Tx;
const Bytes = []const u8;

pub const migration: system.Migrations.Migration = .{ .file = "1778828400_normalize_indexes.go", .up = up };

fn up(tx: *Tx, _: ?*anyopaque) anyerror!void {
    for (try collections.findAll(tx.app, tx.arena, &.{})) |c| {
        // The indexes of system collections can't change, and views have none.
        if (c.system or c.isView()) continue;
        try normalize(tx, c);
    }
}

fn normalize(tx: *Tx, c: *Collection) !void {
    const arena = tx.arena;
    var master: std.ArrayList(Bytes) = .empty;
    {
        const statement = try tx.connection().prepare(
            "SELECT `sql` FROM sqlite_master WHERE `type`='index' AND `tbl_name`=? AND sql IS NOT NULL AND name NOT LIKE 'sqlite_autoindex_%'",
        );
        defer statement.finish();
        try statement.bindAll(&.{.{ .text = c.name }});
        while (try statement.step()) try master.append(arena, try arena.dupe(u8, statement.column(0).text));
    }
    if (master.items.len == 0 and c.indexes.items.len == 0) return;

    var missing: std.ArrayList(dbutils.Index) = .empty;
    next: for (master.items) |sql| {
        var index = try dbutils.parseIndex(arena, sql);
        index.schema_name = "";
        index.table_name = c.name;
        for (c.indexes.items) |raw| {
            const own = try dbutils.parseIndex(arena, raw);
            if (own.index_name.len > 0 and std.ascii.eqlIgnoreCase(own.index_name, index.index_name)) continue :next;
        }
        try missing.append(arena, index);
    }

    next: for (missing.items) |index| {
        const sql = try index.build(arena);
        if (sql.len == 0) return error.UnsupportedIndex;
        try tx.exec(try arena.print("DROP INDEX `{s}`", .{index.index_name}));
        // A duplicate of the tokenKey or email index that every auth collection has.
        if (c.isAuth() and index.unique and index.columns.len == 1 and
            (std.ascii.eqlIgnoreCase(index.columns[0].name, "tokenKey") or std.ascii.eqlIgnoreCase(index.columns[0].name, "email"))) continue;
        // The same definition under another name.
        for (c.indexes.items) |raw| {
            var own = try dbutils.parseIndex(arena, raw);
            own.index_name = index.index_name;
            own.schema_name = index.schema_name;
            own.table_name = index.table_name;
            if (std.mem.eql(u8, sql, try own.build(arena))) continue :next;
        }
        // Left to the user to keep or not: it may have been made outside.
        try c.indexes.append(arena, sql);
    }
    try tx.save(c);
}
