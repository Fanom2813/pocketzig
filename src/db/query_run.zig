// Partial port of: dbx@v1.14.0/rows.go, struct.go, query.go (missing: NullStringMap, nested structs, hooks)
//! Runs a built `Query` on a connection: anything with the `prepare` and `exec` of `sqlite.Connection`.
//! A struct is filled by column name. A field reads the column of its own name, or the one that
//! `pub const db_names = .{ .field = "column" };` gives it. Columns without a field are skipped.
//! A field type with `pub fn fromValue(arena, value) !T` reads itself. `pub fn postScan(*T, arena) !void`
//! runs after a row was read.
const std = @import("std");
const query = @import("query.zig");
const Value = @import("value.zig").Value;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Query = query.Query;

pub const ScanError = Allocator.Error || error{ NullValue, InvalidValue, MissingColumn };

/// The statement type that the connection `C` prepares.
pub fn StatementOf(comptime C: type) type {
    return @TypeOf(@as(C, undefined).prepare("") catch unreachable);
}

/// Runs a statement and drops its rows.
pub fn execute(arena: Allocator, connection: anytype, q: Query) !void {
    const compiled = try q.compile(arena);
    try connection.exec(compiled.sql, compiled.values);
}

/// A cursor over the rows. The query and the arena must outlive it, and it must be given back with `deinit`.
pub fn rows(arena: Allocator, connection: anytype, q: Query) !Rows(StatementOf(@TypeOf(connection))) {
    const compiled = try q.compile(arena);
    const statement = try connection.prepare(compiled.sql);
    errdefer statement.finish();
    try statement.bindAll(compiled.values);
    return .{ .statement = statement };
}

/// The first row as a struct, or its first column as any other type.
pub fn one(comptime T: type, arena: Allocator, connection: anytype, q: Query) !T {
    var cursor = try rows(arena, connection, q);
    defer cursor.deinit();
    if (!try cursor.next()) return error.NoRows;
    return cursor.read(T, arena);
}

/// Every row. Structs take their columns by name, other types take the first column.
pub fn all(comptime T: type, arena: Allocator, connection: anytype, q: Query) ![]T {
    var cursor = try rows(arena, connection, q);
    defer cursor.deinit();
    var list: std.ArrayList(T) = .empty;
    while (try cursor.next()) try list.append(arena, try cursor.read(T, arena));
    return list.items;
}

/// The first column of every row.
pub fn column(comptime T: type, arena: Allocator, connection: anytype, q: Query) ![]T {
    var cursor = try rows(arena, connection, q);
    defer cursor.deinit();
    var list: std.ArrayList(T) = .empty;
    while (try cursor.next()) try list.append(arena, try convert(T, arena, cursor.value(0)));
    return list.items;
}

pub fn Rows(comptime Statement: type) type {
    return struct {
        statement: Statement,

        const Self = @This();

        pub fn deinit(self: *Self) void {
            self.statement.finish();
        }

        pub fn next(self: *Self) !bool {
            return self.statement.step();
        }

        pub fn columnCount(self: *Self) usize {
            return self.statement.columnCount();
        }

        pub fn columnName(self: *Self, index: usize) Bytes {
            return self.statement.columnName(index);
        }

        /// Borrowed until the next call of `next` or `deinit`.
        pub fn value(self: *Self, index: usize) Value {
            return self.statement.column(index);
        }

        /// The current row. Its text and blobs are copied into the arena.
        pub fn read(self: *Self, comptime T: type, arena: Allocator) !T {
            if (comptime !isRow(T)) return convert(T, arena, self.value(0));
            const info = @typeInfo(T).@"struct";
            var result: T = undefined;
            var seen: [info.field_names.len]bool = @splat(false);
            for (0..self.columnCount()) |i| {
                const name = self.columnName(i);
                inline for (info.field_names, info.field_types, 0..) |field_name, Field, f| {
                    if (std.mem.eql(u8, name, dbName(T, field_name))) {
                        @field(result, field_name) = try convert(Field, arena, self.value(i));
                        seen[f] = true;
                    }
                }
            }
            inline for (info.field_names, info.field_types, info.field_attrs, 0..) |field_name, Field, attrs, f| {
                if (!seen[f]) @field(result, field_name) = attrs.defaultValue(Field) orelse return error.MissingColumn;
            }
            if (@hasDecl(T, "postScan")) try result.postScan(arena);
            return result;
        }
    };
}

fn isRow(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => !@hasDecl(T, "fromValue"),
        else => false,
    };
}

fn dbName(comptime T: type, comptime field_name: Bytes) Bytes {
    if (@hasDecl(T, "db_names") and @hasField(@TypeOf(T.db_names), field_name)) return @field(T.db_names, field_name);
    return field_name;
}

/// One SQL value as a Zig value, with the conversions that `Scan` of Go's database/sql makes.
pub fn convert(comptime T: type, arena: Allocator, v: Value) !T {
    if (T == Value) return switch (v) {
        .text => |x| .{ .text = try arena.dupe(u8, x) },
        .blob => |x| .{ .blob = try arena.dupe(u8, x) },
        else => v,
    };
    switch (@typeInfo(T)) {
        .optional => |optional| return if (v == .null) null else try convert(optional.child, arena, v),
        .@"struct", .@"union", .@"enum" => return T.fromValue(arena, v),
        .bool => return switch (v) {
            .boolean => |x| x,
            .integer => |x| if (x == 0 or x == 1) x == 1 else error.InvalidValue,
            .text, .blob => |x| parseBool(x) orelse error.InvalidValue,
            .float => error.InvalidValue,
            .null => error.NullValue,
        },
        .int => return switch (v) {
            .boolean => |x| @intFromBool(x),
            .integer => |x| std.math.cast(T, x) orelse error.InvalidValue,
            .float => |x| if (@trunc(x) == x and @abs(x) < 0x1p63)
                std.math.cast(T, @as(i64, @intFromFloat(x))) orelse error.InvalidValue
            else
                error.InvalidValue,
            .text, .blob => |x| std.fmt.parseInt(T, x, 10) catch error.InvalidValue,
            .null => error.NullValue,
        },
        .float => return switch (v) {
            .boolean => |x| @floatFromInt(@intFromBool(x)),
            .integer => |x| @floatFromInt(x),
            .float => |x| @floatCast(x),
            .text, .blob => |x| std.fmt.parseFloat(T, x) catch error.InvalidValue,
            .null => error.NullValue,
        },
        else => {
            if (T != []const u8 and T != []u8) @compileError("a column can not be read into " ++ @typeName(T));
            switch (v) {
                .text, .blob => |x| return arena.dupe(u8, x),
                .integer => |x| return std.fmt.allocPrint(arena, "{d}", .{x}),
                .boolean => |x| return arena.dupe(u8, if (x) "true" else "false"),
                .float => |x| {
                    var out: std.ArrayList(u8) = .empty;
                    try query.formatFloat(arena, &out, x);
                    return out.items;
                },
                .null => return error.NullValue,
            }
        },
    }
}

/// `strconv.ParseBool`.
fn parseBool(text: Bytes) ?bool {
    for ([_]Bytes{ "1", "t", "T", "TRUE", "true", "True" }) |s| if (std.mem.eql(u8, s, text)) return true;
    for ([_]Bytes{ "0", "f", "F", "FALSE", "false", "False" }) |s| if (std.mem.eql(u8, s, text)) return false;
    return null;
}

const testing = std.testing;
const sqlite = @import("sqlite.zig");
const expr = @import("expression.zig");
const param = expr.param;
const field = expr.field;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    connection: *sqlite.Connection,

    fn init() !Fixture {
        const connection = try sqlite.Connection.open(testing.allocator, testing.io, ":memory:", .{});
        errdefer connection.close();
        try connection.exec(
            \\CREATE TABLE customer (id INTEGER PRIMARY KEY, email TEXT, status INTEGER, name TEXT, address TEXT);
            \\INSERT INTO customer VALUES (1, 'user1@example.com', 1, 'user1', 'a');
            \\INSERT INTO customer VALUES (2, 'user2@example.com', 1, 'user2', NULL);
            \\INSERT INTO customer VALUES (3, 'user3@example.com', 2, 'user3', 'c');
        , &.{});
        return .{ .arena = .init(testing.allocator), .connection = connection };
    }

    fn deinit(f: *Fixture) void {
        f.connection.close();
        f.arena.deinit();
    }
};

const Customer = struct {
    id: i64,
    email: []const u8,
    status: i64,
    name: []const u8,
    address: ?[]const u8 = null,
    scanned: bool = false,

    pub fn postScan(customer: *Customer, _: Allocator) !void {
        customer.scanned = true;
    }
};

test "Query_Rows: all, one, column" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const db = f.connection;

    const customers = try all(Customer, a, db, query.raw("SELECT * FROM customer ORDER BY id"));
    try testing.expectEqual(3, customers.len);
    try testing.expectEqual(3, customers[2].id);
    try testing.expectEqualStrings("user3@example.com", customers[2].email);
    try testing.expectEqual(2, customers[2].status);
    for (customers) |customer| try testing.expect(customer.scanned);
    try testing.expectEqual(0, (try all(Customer, a, db, query.raw("SELECT * FROM customer WHERE id=999"))).len);

    var by_id = query.raw("SELECT * FROM customer WHERE id={:id}");
    try by_id.bind(a, &.{param("id", 2)});
    const customer = try one(Customer, a, db, by_id);
    try testing.expectEqual(2, customer.id);
    try testing.expectEqualStrings("user2@example.com", customer.email);
    try testing.expectEqual(null, customer.address);
    // The same statement again, with other values.
    try by_id.bind(a, &.{param("id", 20)});
    try testing.expectError(error.NoRows, one(Customer, a, db, by_id));
    try by_id.bind(a, &.{param("id", 3)});
    try testing.expectEqualStrings("user3", (try one(Customer, a, db, by_id)).name);

    const names = try column([]const u8, a, db, query.raw("SELECT name, id FROM customer ORDER BY id"));
    try testing.expectEqual(3, names.len);
    for ([_]Bytes{ "user1", "user2", "user3" }, names) |expected, name| try testing.expectEqualStrings(expected, name);

    try testing.expectError(error.Sqlite, one(Customer, a, db, query.raw("SELECT * FROM a")));
}

test "Query_Rows: cursor, renamed, missing and default fields" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const db = f.connection;

    var cursor = try rows(a, db, query.raw("SELECT email FROM customer ORDER BY id DESC"));
    defer cursor.deinit();
    var joined: std.ArrayList(u8) = .empty;
    while (try cursor.next()) {
        try joined.appendSlice(a, cursor.value(0).text);
        try joined.append(a, ',');
    }
    try testing.expectEqualStrings("user3@example.com,user2@example.com,user1@example.com,", joined.items);

    const Renamed = struct {
        my_id: []const u8,
        absent: u8 = 7,
        pub const db_names = .{ .my_id = "id" };
    };
    const renamed = try one(Renamed, a, db, query.raw("SELECT * FROM customer WHERE id=2"));
    try testing.expectEqualStrings("2", renamed.my_id);
    try testing.expectEqual(7, renamed.absent);
    const Missing = struct { nothing: i64 };
    try testing.expectError(error.MissingColumn, one(Missing, a, db, query.raw("SELECT * FROM customer")));
    try testing.expectError(error.NullValue, one([]const u8, a, db, query.raw("SELECT NULL")));
    try testing.expectEqual(1.5, try one(f64, a, db, query.raw("SELECT '1.5'")));
    try testing.expectEqualStrings("1.5", try one([]const u8, a, db, query.raw("SELECT 1.5")));
    try testing.expectError(error.InvalidValue, one(i64, a, db, query.raw("SELECT 1.5")));
}

test "SelectQuery_Data and Model" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const db = f.connection;

    const select: query.Select = .{ .columns = &.{ "id", "email" }, .from = &.{"customer"}, .order_by = &.{"id"} };
    const q = try select.build(a);
    const Short = struct { id: i64, email: []const u8 };
    try testing.expectEqualStrings("user1@example.com", (try one(Short, a, db, q)).email);
    try testing.expectEqual(3, (try all(Short, a, db, q)).len);
    try testing.expectEqual(1, try one(i64, a, db, q));

    // The row of a primary key, on top of a WHERE that excludes it and one that does not.
    for ([_]struct { i64, bool }{ .{ 1, false }, .{ 2, true } }) |case| {
        var model: query.Select = .{ .from = &.{"customer"}, .where = .{ .hash = &.{field("id", case[0])} } };
        try model.andWhere(a, .{ .hash = &.{field("id", 2)} });
        const found = one(Customer, a, db, try model.build(a));
        if (case[1]) try testing.expectEqual(2, (try found).id) else try testing.expectError(error.NoRows, found);
    }
}

test "Query_Execute and the built statements run" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const db = f.connection;

    try execute(a, db, try query.createTable(a, "item", &.{
        .{ .name = "id", .type = "INTEGER PRIMARY KEY" },
        .{ .name = "name", .type = "TEXT DEFAULT ''" },
    }, &.{}));
    try execute(a, db, try query.createUniqueIndex(a, "item", "idx_item", &.{"name"}));
    try execute(a, db, try query.addColumn(a, "item", "extra", "TEXT"));
    try execute(a, db, try query.renameColumn(a, "item", "extra", "other"));
    try execute(a, db, try query.dropColumn(a, "item", "other"));
    try execute(a, db, try query.insert(a, "item", &.{field("name", "test")}));
    try testing.expectEqual(1, db.changes());
    try testing.expectEqual(1, db.lastInsertRowId());
    try execute(a, db, try query.insert(a, "item", &.{}));
    try testing.expectError(error.Constraint, execute(a, db, try query.insert(a, "item", &.{field("name", "test")})));
    try execute(a, db, try query.update(a, "item", &.{field("name", "new")}, .{ .hash = &.{field("id", 1)} }));
    try execute(a, db, try query.delete(a, "item", .{ .like = .{ .column = "name", .values = &.{"ne"} } }));
    try testing.expectEqual(1, db.changes());

    var union_select: query.Select = .{ .columns = &.{"name"}, .from = &.{"customer"}, .where = .{ .hash = &.{field("id", 1)} } };
    const second: query.Select = .{ .columns = &.{"email AS name"}, .from = &.{"customer c"}, .where = .new("c.id=3") };
    try union_select.addUnion(a, try second.build(a), true);
    try testing.expectEqual(2, (try column([]const u8, a, db, try union_select.build(a))).len);

    try execute(a, db, try query.dropIndex(a, "item", "idx_item"));
    try execute(a, db, try query.renameTable(a, "item", "item2"));
    try execute(a, db, try query.truncateTable(a, "item2"));
    try execute(a, db, try query.dropTable(a, "item2"));
}

test "convert: booleans, whole floats, kept values and types that read themselves" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(true, try convert(bool, a, .{ .integer = 1 }));
    try testing.expectEqual(false, try convert(bool, a, .{ .text = "False" }));
    try testing.expectError(error.InvalidValue, convert(bool, a, .{ .integer = 2 }));
    try testing.expectEqual(2, try convert(u8, a, .{ .float = 2.0 }));
    try testing.expectError(error.InvalidValue, convert(u8, a, .{ .integer = 256 }));
    try testing.expectEqualStrings("x", (try convert(Value, a, .{ .blob = "x" })).blob);
    const Length = struct {
        n: usize,
        pub fn fromValue(_: Allocator, v: Value) !@This() {
            return .{ .n = v.text.len };
        }
    };
    try testing.expectEqual(3, (try convert(?Length, a, .{ .text = "abc" })).?.n);
}
