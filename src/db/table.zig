// Partial port of: core/db_table.go (missing: the App methods, which pick the database and call these; goes with the App)
//! Operations on tables, on a connection of the database that holds them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("sqlite.zig");
const Connection = sqlite.Connection;

/// A row of PRAGMA table_info.
pub const Column = struct {
    pk: i64,
    index: i64,
    name: []const u8,
    type: []const u8,
    not_null: bool,
    /// The default as written in SQL.
    default_value: ?[]const u8,
};

/// The column names, empty for a missing table. All in `arena`.
pub fn columns(arena: Allocator, connection: *Connection, table_name: []const u8) ![]const []const u8 {
    const statement = try connection.prepare("SELECT name FROM PRAGMA_TABLE_INFO(?)");
    defer statement.finish();
    try statement.bindAll(&.{.{ .text = table_name }});
    var names: std.ArrayList([]const u8) = .empty;
    while (try statement.step()) {
        try names.append(arena, try arena.dupe(u8, statement.column(0).text));
    }
    return names.items;
}

/// All in `arena`. A missing table is an error.
pub fn info(arena: Allocator, connection: *Connection, table_name: []const u8) ![]const Column {
    const statement = try connection.prepare(
        \\SELECT pk, cid, name, type, "notnull", dflt_value FROM PRAGMA_TABLE_INFO(?)
    );
    defer statement.finish();
    try statement.bindAll(&.{.{ .text = table_name }});
    var rows: std.ArrayList(Column) = .empty;
    while (try statement.step()) {
        const pk = statement.column(0).integer;
        const index = statement.column(1).integer;
        const name = try arena.dupe(u8, statement.column(2).text);
        const column_type = try arena.dupe(u8, statement.column(3).text);
        const not_null = statement.column(4).integer != 0;
        const default_value: ?[]const u8 = switch (statement.column(5)) {
            .text => |text| try arena.dupe(u8, text),
            else => null,
        };
        try rows.append(arena, .{
            .pk = pk,
            .index = index,
            .name = name,
            .type = column_type,
            .not_null = not_null,
            .default_value = default_value,
        });
    }
    if (rows.items.len == 0) return error.EmptyTableInfo;
    return rows.items;
}

/// Name to SQL of the indexes that have SQL; empty for a missing table. All in `arena`.
pub fn indexes(arena: Allocator, connection: *Connection, table_name: []const u8) !std.array_hash_map.String([]const u8) {
    const statement = try connection.prepare(
        "SELECT `name`, `sql` FROM `sqlite_master` WHERE (sql is not null) AND (`tbl_name`=? AND `type`=?)",
    );
    defer statement.finish();
    try statement.bindAll(&.{ .{ .text = table_name }, .{ .text = "index" } });
    var result: std.array_hash_map.String([]const u8) = .empty;
    while (try statement.step()) {
        const name = try arena.dupe(u8, statement.column(0).text);
        try result.put(arena, name, try arena.dupe(u8, statement.column(1).text));
    }
    return result;
}

/// Drops the table if it exists. The name goes into the SQL: it must come from trusted input.
pub fn delete(arena: Allocator, connection: *Connection, table_name: []const u8) !void {
    const sql = try std.fmt.allocPrint(arena, "DROP TABLE IF EXISTS {s}", .{try quoteName(arena, table_name)});
    try connection.exec(sql, &.{});
}

/// The table name as dbx writes `{{name}}`: a name with other characters than letters,
/// digits, "_", "-", "." and space stays as it is, braces included, which SQLite rejects.
pub fn quoteName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var plain = name.len > 0;
    for (name) |byte| {
        plain = plain and (std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "_-. ", byte) != null);
    }
    if (!plain) return std.fmt.allocPrint(arena, "{{{{{s}}}}}", .{name});

    var quoted: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| {
        if (quoted.items.len > 0) try quoted.append(arena, '.');
        try quoted.print(arena, "`{s}`", .{part});
    }
    return quoted.items;
}

/// Whether a table or view of this name exists, in any case of letters. False on errors.
pub fn exists(connection: *Connection, table_name: []const u8) bool {
    const statement = connection.prepare(
        "SELECT (1) FROM `sqlite_schema` WHERE (`type` IN (?, ?)) AND (LOWER(`name`)=LOWER(?)) LIMIT 1",
    ) catch return false;
    defer statement.finish();
    statement.bindAll(&.{ .{ .text = "table" }, .{ .text = "view" }, .{ .text = table_name } }) catch return false;
    return statement.step() catch false;
}

/// Gives unused space of the file back to the system. Not inside a transaction.
pub fn vacuum(connection: *Connection) sqlite.Error!void {
    try connection.exec("VACUUM", &.{});
}

// The tests of core/db_table_test.go, on tables made here: the test data is not on the build machine.
const testing = std.testing;

fn openTestDb() !*Connection {
    const connection = try Connection.open(testing.allocator, testing.io, ":memory:", .{});
    errdefer connection.close();
    try connection.exec(
        \\CREATE TABLE `_params` (
        \\  `created` TEXT DEFAULT '' NOT NULL,
        \\  `id` TEXT PRIMARY KEY DEFAULT ('r'||lower(hex(randomblob(7)))) NOT NULL,
        \\  `updated` TEXT DEFAULT '' NOT NULL,
        \\  `value` JSON DEFAULT NULL
        \\);
        \\CREATE TABLE `_superusers` (`id` TEXT PRIMARY KEY, `email` TEXT, `tokenKey` TEXT);
        \\CREATE UNIQUE INDEX `idx_email__pbc_3323866339` ON `_superusers` (`email`);
        \\CREATE UNIQUE INDEX `idx_tokenKey__pbc_3323866339` ON `_superusers` (`tokenKey`);
        \\CREATE TABLE `_admins` (`id` TEXT);
        \\CREATE TABLE `demo3` (`id` TEXT);
        \\CREATE VIEW `view1` AS SELECT `id` FROM `demo3`;
    , &.{});
    return connection;
}

test "exists" { // TestHasTable
    const connection = try openTestDb();
    defer connection.close();
    const scenarios = [_]struct { []const u8, bool }{
        .{ "", false },     .{ "test", false }, .{ "_superusers", true },
        .{ "demo3", true }, .{ "DEMO3", true }, .{ "view1", true },
    };
    for (scenarios) |s| try testing.expectEqual(s[1], exists(connection, s[0]));
}

test columns { // TestTableColumns
    const connection = try openTestDb();
    defer connection.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectEqual(0, (try columns(arena.allocator(), connection, "")).len);
    const found = try columns(arena.allocator(), connection, "_params");
    const expected = [_][]const u8{ "created", "id", "updated", "value" };
    try testing.expectEqual(expected.len, found.len);
    for (expected, found) |want, got| try testing.expectEqualStrings(want, got);
}

test info { // TestTableInfo
    const connection = try openTestDb();
    defer connection.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.EmptyTableInfo, info(arena.allocator(), connection, ""));
    try testing.expectError(error.EmptyTableInfo, info(arena.allocator(), connection, "missing"));

    const rows = try info(arena.allocator(), connection, "_params");
    const expected = [_]Column{
        .{ .pk = 0, .index = 0, .name = "created", .type = "TEXT", .not_null = true, .default_value = "''" },
        .{ .pk = 1, .index = 1, .name = "id", .type = "TEXT", .not_null = true, .default_value = "'r'||lower(hex(randomblob(7)))" },
        .{ .pk = 0, .index = 2, .name = "updated", .type = "TEXT", .not_null = true, .default_value = "''" },
        .{ .pk = 0, .index = 3, .name = "value", .type = "JSON", .not_null = false, .default_value = "NULL" },
    };
    try testing.expectEqualDeep(@as([]const Column, &expected), rows);
}

test indexes { // TestTableIndexes
    const connection = try openTestDb();
    defer connection.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectEqual(0, (try indexes(arena.allocator(), connection, "")).count());
    try testing.expectEqual(0, (try indexes(arena.allocator(), connection, "missing")).count());
    // The automatic index of the primary key has no SQL and is left out.
    const found = try indexes(arena.allocator(), connection, "_superusers");
    try testing.expectEqual(2, found.count());
    try testing.expect(found.get("idx_email__pbc_3323866339").?.len > 0);
    try testing.expect(found.get("idx_tokenKey__pbc_3323866339").?.len > 0);
}

test delete { // TestDeleteTable
    const connection = try openTestDb();
    defer connection.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.Sqlite, delete(arena.allocator(), connection, ""));
    try delete(arena.allocator(), connection, "test");
    try delete(arena.allocator(), connection, "_admins");
    try delete(arena.allocator(), connection, "demo3");
    try testing.expect(!exists(connection, "_admins"));
    try testing.expect(!exists(connection, "demo3"));
}

test quoteName {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("`main`.`a b-c_1`", try quoteName(arena.allocator(), "main.a b-c_1"));
    try testing.expectEqualStrings("{{a`;--}}", try quoteName(arena.allocator(), "a`;--"));
}

test vacuum { // TestVacuum, TestAuxVacuum: the same call on either database
    const connection = try openTestDb();
    defer connection.close();
    try vacuum(connection);
    try connection.exec("BEGIN", &.{});
    try testing.expectError(error.Sqlite, vacuum(connection));
}
