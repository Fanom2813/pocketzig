// Ported from: dbx@v1.14.0/select.go, query_builder.go, builder_sqlite.go
// Partial port of: dbx@v1.14.0/builder.go (missing: ModelQuery, the placeholders of other databases)
// Partial port of: dbx@v1.14.0/query.go, db.go (missing: build, exec, one and all hooks, Prepare, log callbacks)
//! SELECT, data and schema statements with the SQL text of dbx. Running them is query_run.zig.
//! What a function returns lives in the arena given to it and borrows the strings given to it.
const std = @import("std");
const Value = @import("value.zig").Value;
const expr = @import("expression.zig");
const dbutils = @import("../tools/dbutils.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Builder = expr.Builder;
const Expression = expr.Expression;
const Field = expr.Field;
const Param = expr.Param;
const Params = expr.Params;

pub const Error = expr.Error;

/// SQL with `?` placeholders and their values, ready for SQLite.
pub const Compiled = struct { sql: Bytes, values: []const Value };

/// A statement as written, with named `{:name}` placeholders, `{{table}}` and `[[column]]`.
pub const Query = struct {
    sql: Bytes,
    params: Params = .empty,

    pub fn bind(q: *Query, arena: Allocator, params: []const Param) Allocator.Error!void {
        for (params) |p| try q.params.put(arena, p.name, p.value);
    }

    /// Fails with `error.ParameterNotFound` when a placeholder has no value, see `missingParameter`.
    pub fn compile(q: Query, arena: Allocator) (Allocator.Error || error{ParameterNotFound})!Compiled {
        var b: Builder = .{ .arena = arena };
        try b.sql.ensureTotalCapacity(arena, q.sql.len);
        var values: std.ArrayList(Value) = .empty;
        var i: usize = 0;
        while (i < q.sql.len) {
            if (placeholderAt(q.sql, i)) |name| {
                try values.append(arena, q.params.get(name) orelse return error.ParameterNotFound);
                try b.write("?");
                i += name.len + 3;
            } else if (quotedAt(q.sql, i)) |name| {
                if (q.sql[i] == '{') try b.table(name) else try b.column(name);
                i += name.len + 4;
            } else {
                // Up to the next character that can start one of these.
                const end = std.mem.findAnyPos(u8, q.sql, i + 1, "{[") orelse q.sql.len;
                try b.write(q.sql[i..end]);
                i = end;
            }
        }
        return .{ .sql = b.sql.items, .values = values.items };
    }

    /// The first placeholder without a value, for the message "Named parameter not found: name".
    pub fn missingParameter(q: Query) ?Bytes {
        for (0..q.sql.len) |i| {
            const name = placeholderAt(q.sql, i) orelse continue;
            if (!q.params.contains(name)) return name;
        }
        return null;
    }

    /// The statement with the values written in, for logs only.
    pub fn logSql(q: Query, arena: Allocator) Allocator.Error!Bytes {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < q.sql.len) {
            if (placeholderAt(q.sql, i)) |name| {
                if (q.params.get(name)) |v| {
                    try logValue(arena, &out, v);
                    i += name.len + 3;
                    continue;
                }
            }
            try out.append(arena, q.sql[i]);
            i += 1;
        }
        return out.items;
    }
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The name of a `{:name}` that starts at `i`.
fn placeholderAt(sql: Bytes, i: usize) ?Bytes {
    if (!std.mem.startsWith(u8, sql[i..], "{:")) return null;
    var end = i + 2;
    while (end < sql.len and isWord(sql[end])) end += 1;
    if (end == i + 2 or end == sql.len or sql[end] != '}') return null;
    return sql[i + 2 .. end];
}

/// The name inside a `{{name}}` or `[[name]]` that starts at `i`.
fn quotedAt(sql: Bytes, i: usize) ?Bytes {
    const close: Bytes = if (std.mem.startsWith(u8, sql[i..], "{{"))
        "}}"
    else if (std.mem.startsWith(u8, sql[i..], "[["))
        "]]"
    else
        return null;
    var end = i + 2;
    while (end < sql.len and (isWord(sql[end]) or sql[end] == '-' or sql[end] == '.' or sql[end] == ' ')) end += 1;
    if (end == i + 2 or !std.mem.startsWith(u8, sql[end..], close)) return null;
    return sql[i + 2 .. end];
}

fn logValue(arena: Allocator, out: *std.ArrayList(u8), v: Value) Allocator.Error!void {
    switch (v) {
        .null => try out.appendSlice(arena, "<nil>"),
        .boolean => |x| try out.appendSlice(arena, if (x) "true" else "false"),
        .integer => |x| try out.print(arena, "{d}", .{x}),
        .float => |x| try formatFloat(arena, out, x),
        .text => |x| try out.appendSlice(arena, try expr.quote(arena, x)),
        .blob => |x| {
            try out.appendSlice(arena, "0x");
            for (x) |byte| try out.print(arena, "{x:0>2}", .{byte});
        },
    }
}

/// `%v` of a Go float64: the shortest digits, with an exponent below -4 and from 6 on.
pub fn formatFloat(arena: Allocator, out: *std.ArrayList(u8), x: f64) Allocator.Error!void {
    if (std.math.isNan(x)) return out.appendSlice(arena, "NaN");
    if (std.math.isInf(x)) return out.appendSlice(arena, if (x > 0) "+Inf" else "-Inf");
    var buf: [64]u8 = undefined;
    const scientific = std.fmt.bufPrint(&buf, "{e}", .{x}) catch unreachable; // 64 bytes hold any f64
    const e = std.mem.findScalarLast(u8, scientific, 'e').?; // {e} always writes one, with digits after it.
    const exponent = std.fmt.parseInt(i32, scientific[e + 1 ..], 10) catch unreachable;
    if (exponent < -4 or exponent >= 6) {
        try out.print(arena, "{s}e{c}{d:0>2}", .{ scientific[0..e], @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
    } else {
        try out.print(arena, "{d}", .{x});
    }
}

/// A statement written by hand. Bind its parameters with `Query.bind`.
pub fn raw(sql: Bytes) Query {
    return .{ .sql = sql };
}

fn finish(b: Builder) Query {
    return .{ .sql = b.sql.items, .params = b.params };
}

fn writeValue(b: *Builder, term: expr.Term) Error!void {
    switch (term) {
        .value => |v| try b.placeholder(try b.newName(v)),
        .expression => |e| try e.build(b),
        .list => return error.UnsupportedValue,
    }
}

fn writeWhere(b: *Builder, where: ?Expression) Error!void {
    const e = where orelse return;
    const before = b.len();
    try b.write(" WHERE ");
    const start = b.len();
    try e.build(b);
    if (b.len() == start) b.truncate(before);
}

pub fn insert(arena: Allocator, table: Bytes, fields: []const Field) Error!Query {
    var b: Builder = .{ .arena = arena };
    try b.write("INSERT INTO ");
    try b.table(table);
    if (fields.len == 0) {
        try b.write(" DEFAULT VALUES");
        return finish(b);
    }
    const sorted = try expr.sortedByName(arena, fields);
    try b.write(" (");
    for (sorted, 0..) |f, i| {
        if (i > 0) try b.write(", ");
        try b.column(f.name);
    }
    try b.write(") VALUES (");
    for (sorted, 0..) |f, i| {
        if (i > 0) try b.write(", ");
        try writeValue(&b, f.term);
    }
    try b.write(")");
    return finish(b);
}

/// dbx has no upsert for SQLite, so scripts get the same error here.
pub fn upsert(_: Allocator, _: Bytes, _: []const Field, _: []const Bytes) error{UpsertUnsupported}!Query {
    return error.UpsertUnsupported;
}

/// Without `where` every row is updated.
pub fn update(arena: Allocator, table: Bytes, fields: []const Field, where: ?Expression) Error!Query {
    var b: Builder = .{ .arena = arena };
    try b.write("UPDATE ");
    try b.table(table);
    try b.write(" SET ");
    for (try expr.sortedByName(arena, fields), 0..) |f, i| {
        if (i > 0) try b.write(", ");
        try b.column(f.name);
        try b.write("=");
        try writeValue(&b, f.term);
    }
    try writeWhere(&b, where);
    return finish(b);
}

/// Without `where` every row is deleted.
pub fn delete(arena: Allocator, table: Bytes, where: ?Expression) Error!Query {
    var b: Builder = .{ .arena = arena };
    try b.write("DELETE FROM ");
    try b.table(table);
    try writeWhere(&b, where);
    return finish(b);
}

pub const ColumnDefinition = struct { name: Bytes, type: Bytes };

pub fn createTable(arena: Allocator, table: Bytes, columns: []const ColumnDefinition, options: []const Bytes) Allocator.Error!Query {
    const sorted = try arena.dupe(ColumnDefinition, columns);
    std.mem.sort(ColumnDefinition, sorted, {}, struct {
        fn less(_: void, a: ColumnDefinition, z: ColumnDefinition) bool {
            return std.mem.lessThan(u8, a.name, z.name);
        }
    }.less);
    var b: Builder = .{ .arena = arena };
    try b.write("CREATE TABLE ");
    try b.table(table);
    try b.write(" (");
    for (sorted, 0..) |column, i| {
        if (i > 0) try b.write(", ");
        try b.column(column.name);
        try b.write(" ");
        try b.write(column.type);
    }
    try b.write(")");
    for (options) |option| {
        try b.write(" ");
        try b.write(option);
    }
    return finish(b);
}

const Piece = union(enum) { text: Bytes, table: Bytes, column: Bytes, columns: []const Bytes };

fn statement(arena: Allocator, pieces: []const Piece) Allocator.Error!Query {
    var b: Builder = .{ .arena = arena };
    for (pieces) |piece| switch (piece) {
        .text => |text| try b.write(text),
        .table => |name| try b.table(name),
        .column => |name| try b.column(name),
        .columns => |names| for (names, 0..) |name, i| {
            if (i > 0) try b.write(", ");
            try b.column(name);
        },
    };
    return finish(b);
}

pub fn renameTable(arena: Allocator, old_name: Bytes, new_name: Bytes) Allocator.Error!Query {
    return statement(arena, &.{ .{ .text = "ALTER TABLE " }, .{ .table = old_name }, .{ .text = " RENAME TO " }, .{ .table = new_name } });
}

pub fn dropTable(arena: Allocator, table: Bytes) Allocator.Error!Query {
    return statement(arena, &.{ .{ .text = "DROP TABLE " }, .{ .table = table } });
}

pub fn truncateTable(arena: Allocator, table: Bytes) Allocator.Error!Query {
    return statement(arena, &.{ .{ .text = "DELETE FROM " }, .{ .table = table } });
}

pub fn addColumn(arena: Allocator, table: Bytes, column: Bytes, column_type: Bytes) Allocator.Error!Query {
    return statement(arena, &.{
        .{ .text = "ALTER TABLE " }, .{ .table = table }, .{ .text = " ADD " },
        .{ .column = column },       .{ .text = " " },    .{ .text = column_type },
    });
}

pub fn dropColumn(arena: Allocator, table: Bytes, column: Bytes) Allocator.Error!Query {
    return statement(arena, &.{ .{ .text = "ALTER TABLE " }, .{ .table = table }, .{ .text = " DROP COLUMN " }, .{ .column = column } });
}

pub fn renameColumn(arena: Allocator, table: Bytes, old_name: Bytes, new_name: Bytes) Allocator.Error!Query {
    return statement(arena, &.{
        .{ .text = "ALTER TABLE " }, .{ .table = table }, .{ .text = " RENAME COLUMN " },
        .{ .column = old_name },     .{ .text = " TO " }, .{ .column = new_name },
    });
}

pub fn createIndex(arena: Allocator, table: Bytes, name: Bytes, columns: []const Bytes) Allocator.Error!Query {
    return index(arena, "CREATE INDEX ", table, name, columns);
}

pub fn createUniqueIndex(arena: Allocator, table: Bytes, name: Bytes, columns: []const Bytes) Allocator.Error!Query {
    return index(arena, "CREATE UNIQUE INDEX ", table, name, columns);
}

fn index(arena: Allocator, verb: Bytes, table: Bytes, name: Bytes, columns: []const Bytes) Allocator.Error!Query {
    return statement(arena, &.{
        .{ .text = verb }, .{ .column = name },     .{ .text = " ON " }, .{ .table = table },
        .{ .text = " (" }, .{ .columns = columns }, .{ .text = ")" },
    });
}

pub fn dropIndex(arena: Allocator, _: Bytes, name: Bytes) Allocator.Error!Query {
    return statement(arena, &.{ .{ .text = "DROP INDEX " }, .{ .column = name } });
}

// What SQLite can not do. The errors are those of dbx.
pub fn alterColumn(_: Allocator, _: Bytes, _: Bytes, _: Bytes) error{AlterColumnUnsupported}!Query {
    return error.AlterColumnUnsupported;
}

pub fn addPrimaryKey(_: Allocator, _: Bytes, _: Bytes, _: []const Bytes) error{AddPrimaryKeyUnsupported}!Query {
    return error.AddPrimaryKeyUnsupported;
}

pub fn dropPrimaryKey(_: Allocator, _: Bytes, _: Bytes) error{DropPrimaryKeyUnsupported}!Query {
    return error.DropPrimaryKeyUnsupported;
}

pub fn addForeignKey(_: Allocator, _: Bytes, _: Bytes, _: []const Bytes, _: []const Bytes, _: Bytes, _: []const Bytes) error{AddForeignKeyUnsupported}!Query {
    return error.AddForeignKeyUnsupported;
}

pub fn dropForeignKey(_: Allocator, _: Bytes, _: Bytes) error{DropForeignKeyUnsupported}!Query {
    return error.DropForeignKeyUnsupported;
}

pub const Join = struct { type: Bytes, table: Bytes, on: ?Expression = null };

pub const Union = struct { all: bool = false, query: Query };

/// A SELECT statement. Set the fields, or use the `and` methods to add to what is there, then `build`.
pub const Select = struct {
    columns: []const Bytes = &.{},
    distinct: bool = false,
    option: Bytes = "",
    from: []const Bytes = &.{},
    joins: []const Join = &.{},
    where: ?Expression = null,
    group_by: []const Bytes = &.{},
    having: ?Expression = null,
    order_by: []const Bytes = &.{},
    unions: []const Union = &.{},
    /// Negative is no limit.
    limit: i64 = -1,
    offset: i64 = 0,
    pre_fragment: Bytes = "",
    post_fragment: Bytes = "",
    params: []const Param = &.{},

    fn append(comptime T: type, arena: Allocator, list: *[]const T, more: []const T) Allocator.Error!void {
        list.* = try std.mem.concat(arena, T, &.{ list.*, more });
    }

    fn combine(arena: Allocator, target: *?Expression, more: Expression, comptime tag: enum { all, any }) Allocator.Error!void {
        // Also around the first condition, like dbx: an empty one gives "()", so it can not turn into "no condition".
        const list = try arena.dupe(?Expression, &.{ target.*, more });
        target.* = @unionInit(Expression, @tagName(tag), list);
    }

    pub fn andSelect(s: *Select, arena: Allocator, columns: []const Bytes) Allocator.Error!void {
        try append(Bytes, arena, &s.columns, columns);
    }

    pub fn andWhere(s: *Select, arena: Allocator, e: Expression) Allocator.Error!void {
        try combine(arena, &s.where, e, .all);
    }

    pub fn orWhere(s: *Select, arena: Allocator, e: Expression) Allocator.Error!void {
        try combine(arena, &s.where, e, .any);
    }

    pub fn join(s: *Select, arena: Allocator, join_type: Bytes, table: Bytes, on: ?Expression) Allocator.Error!void {
        try append(Join, arena, &s.joins, &.{.{ .type = join_type, .table = table, .on = on }});
    }

    pub fn innerJoin(s: *Select, arena: Allocator, table: Bytes, on: ?Expression) Allocator.Error!void {
        try s.join(arena, "INNER JOIN", table, on);
    }

    pub fn leftJoin(s: *Select, arena: Allocator, table: Bytes, on: ?Expression) Allocator.Error!void {
        try s.join(arena, "LEFT JOIN", table, on);
    }

    pub fn rightJoin(s: *Select, arena: Allocator, table: Bytes, on: ?Expression) Allocator.Error!void {
        try s.join(arena, "RIGHT JOIN", table, on);
    }

    pub fn andOrderBy(s: *Select, arena: Allocator, columns: []const Bytes) Allocator.Error!void {
        try append(Bytes, arena, &s.order_by, columns);
    }

    pub fn andGroupBy(s: *Select, arena: Allocator, columns: []const Bytes) Allocator.Error!void {
        try append(Bytes, arena, &s.group_by, columns);
    }

    pub fn andHaving(s: *Select, arena: Allocator, e: Expression) Allocator.Error!void {
        try combine(arena, &s.having, e, .all);
    }

    pub fn orHaving(s: *Select, arena: Allocator, e: Expression) Allocator.Error!void {
        try combine(arena, &s.having, e, .any);
    }

    pub fn addUnion(s: *Select, arena: Allocator, query: Query, all: bool) Allocator.Error!void {
        try append(Union, arena, &s.unions, &.{.{ .all = all, .query = query }});
    }

    pub fn andBind(s: *Select, arena: Allocator, params: []const Param) Allocator.Error!void {
        try append(Param, arena, &s.params, params);
    }

    pub fn build(s: Select, arena: Allocator) Error!Query {
        var b: Builder = .{ .arena = arena };
        for (s.params) |p| try b.put(p.name, p.value);

        try b.write(s.pre_fragment);
        if (b.len() > 0) try b.write(" ");
        try writeSelect(&b, s.columns, s.distinct, s.option);
        try writeFrom(&b, s.from);
        try writeJoins(&b, s.joins);
        try writeWhere(&b, s.where);
        try writeGroupBy(&b, s.group_by);
        try writeHaving(&b, s.having);
        try writeOrderBy(&b, s.order_by);
        try writeLimit(&b, s.limit, s.offset);
        if (s.post_fragment.len > 0) {
            try b.write(" ");
            try b.write(s.post_fragment);
        }
        try writeUnions(&b, s.unions);
        return finish(b);
    }
};

fn writeSelect(b: *Builder, columns: []const Bytes, distinct: bool, option: Bytes) Allocator.Error!void {
    try b.write("SELECT ");
    if (distinct) try b.write("DISTINCT ");
    if (option.len > 0) {
        try b.write(option);
        try b.write(" ");
    }
    if (columns.len == 0) return b.write("*");
    for (columns, 0..) |column, i| {
        if (i > 0) try b.write(", ");
        if (dbutils.splitAlias(column)) |split| {
            try b.column(split.name);
            try b.write(" AS ");
            try b.simpleColumn(split.alias);
        } else try b.column(column);
    }
}

fn writeTableAndAlias(b: *Builder, table: Bytes) Allocator.Error!void {
    const split = dbutils.splitAlias(table) orelse return b.table(table);
    try b.table(split.name);
    try b.write(" ");
    try b.simpleTable(split.alias);
}

// The clauses below start with the space that separates them from what is before.

fn writeFrom(b: *Builder, tables: []const Bytes) Allocator.Error!void {
    for (tables, 0..) |table, i| {
        try b.write(if (i == 0) " FROM " else ", ");
        try writeTableAndAlias(b, table);
    }
}

fn writeJoins(b: *Builder, joins: []const Join) Error!void {
    for (joins) |j| {
        try b.write(" ");
        try b.write(j.type);
        try b.write(" ");
        try writeTableAndAlias(b, j.table);
        const on = j.on orelse continue;
        const before = b.len();
        try b.write(" ON ");
        const start = b.len();
        try on.build(b);
        if (b.len() == start) b.truncate(before);
    }
}

fn writeGroupBy(b: *Builder, columns: []const Bytes) Allocator.Error!void {
    for (columns, 0..) |column, i| {
        try b.write(if (i == 0) " GROUP BY " else ", ");
        try b.column(column);
    }
}

fn writeHaving(b: *Builder, having: ?Expression) Error!void {
    const e = having orelse return;
    const before = b.len();
    try b.write(" HAVING ");
    const start = b.len();
    try e.build(b);
    if (b.len() == start) b.truncate(before);
}

/// The length of the column before a trailing " ASC" or " DESC", with the direction.
fn splitDirection(column: Bytes) ?struct { Bytes, Bytes } {
    for ([_]usize{ 3, 4 }) |n| {
        if (column.len <= n) continue;
        const direction = column[column.len - n ..];
        if (!std.ascii.eqlIgnoreCase(direction, if (n == 3) "asc" else "desc")) continue;
        var end = column.len - n;
        while (end > 0 and std.mem.findScalar(u8, " \t\n\x0c\r", column[end - 1]) != null) end -= 1;
        if (end == column.len - n) continue;
        return .{ column[0..end], direction };
    }
    return null;
}

fn writeOrderBy(b: *Builder, columns: []const Bytes) Allocator.Error!void {
    for (columns, 0..) |column, i| {
        try b.write(if (i == 0) " ORDER BY " else ", ");
        if (splitDirection(column)) |split| {
            try b.column(split[0]);
            try b.write(" ");
            try b.write(split[1]);
        } else try b.column(column);
    }
}

fn writeLimit(b: *Builder, limit: i64, offset: i64) Allocator.Error!void {
    // SQLite needs a LIMIT when there is an OFFSET.
    const rows: i64 = if (limit < 0 and offset > 0) std.math.maxInt(i64) else limit;
    if (rows >= 0) try b.sql.print(b.arena, " LIMIT {d}", .{rows});
    if (offset > 0) try b.sql.print(b.arena, " OFFSET {d}", .{offset});
}

fn writeUnions(b: *Builder, unions: []const Union) Allocator.Error!void {
    for (unions) |u| {
        for (u.query.params.keys(), u.query.params.values()) |name, v| try b.put(name, v);
        try b.write(if (u.all) " UNION ALL " else " UNION ");
        try b.write(u.query.sql);
    }
}

const testing = std.testing;
const field = expr.field;
const param = expr.param;
const value = expr.value;

const TestArena = std.heap.ArenaAllocator;

fn expectSql(expected: Bytes, q: Query) !void {
    try testing.expectEqualStrings(expected, q.sql);
}

test "SqliteBuilder_DropIndex, TruncateTable, RenameTable" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectSql("DROP INDEX `idx`", try dropIndex(a, "users", "idx"));
    try expectSql("DELETE FROM `users`", try truncateTable(a, "users"));
    try expectSql("ALTER TABLE `usersOld` RENAME TO `usersNew`", try renameTable(a, "usersOld", "usersNew"));
}

test "SqliteBuilder unsupported statements" {
    const a = testing.allocator;
    try testing.expectError(error.AlterColumnUnsupported, alterColumn(a, "users", "name", "int"));
    try testing.expectError(error.AddPrimaryKeyUnsupported, addPrimaryKey(a, "users", "pk", &.{ "id1", "id2" }));
    try testing.expectError(error.DropPrimaryKeyUnsupported, dropPrimaryKey(a, "users", "pk"));
    try testing.expectError(error.AddForeignKeyUnsupported, addForeignKey(a, "users", "fk", &.{ "p1", "p2" }, &.{ "f1", "f2" }, "profile", &.{"opt"}));
    try testing.expectError(error.DropForeignKeyUnsupported, dropForeignKey(a, "users", "fk"));
    try testing.expectError(error.UpsertUnsupported, upsert(a, "users", &.{ field("name", "James"), field("age", 30) }, &.{}));
}

test "StandardBuilder_Insert" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const q = try insert(a, "users", &.{ field("name", "James"), field("age", 30) });
    try expectSql("INSERT INTO `users` (`age`, `name`) VALUES ({:p0}, {:p1})", q);
    try testing.expectEqual(30, q.params.get("p0").?.integer);
    try testing.expectEqualStrings("James", q.params.get("p1").?.text);
    try expectSql("INSERT INTO `users` DEFAULT VALUES", try insert(a, "users", &.{}));

    const now: Expression = .new("datetime('now')");
    const with = try insert(a, "users", &.{ .{ .name = "created", .term = .{ .expression = &now } }, field("age", null) });
    try expectSql("INSERT INTO `users` (`age`, `created`) VALUES ({:p0}, datetime('now'))", with);
    try testing.expect(with.params.get("p0").? == .null);
}

test "StandardBuilder_Update" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fields: []const Field = &.{ field("name", "James"), field("age", 30) };
    const q = try update(a, "users", fields, .new("id=10"));
    try expectSql("UPDATE `users` SET `age`={:p0}, `name`={:p1} WHERE id=10", q);
    try testing.expectEqual(30, q.params.get("p0").?.integer);
    try testing.expectEqualStrings("James", q.params.get("p1").?.text);
    try expectSql("UPDATE `users` SET `age`={:p0}, `name`={:p1}", try update(a, "users", fields, null));
    const by_id = try update(a, "users", fields, .{ .hash = &.{field("id", "x")} });
    try expectSql("UPDATE `users` SET `age`={:p0}, `name`={:p1} WHERE `id`={:p2}", by_id);
}

test "StandardBuilder_Delete, CreateTable, DropTable, columns and indexes" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectSql("DELETE FROM `users` WHERE id=10", try delete(a, "users", .new("id=10")));
    try expectSql("DELETE FROM `users`", try delete(a, "users", null));
    try expectSql("DELETE FROM `users`", try delete(a, "users", .new("")));
    try expectSql("CREATE TABLE `users` (`id` int primary key, `name` varchar(255)) ON DELETE CASCADE", try createTable(a, "users", &.{
        .{ .name = "name", .type = "varchar(255)" },
        .{ .name = "id", .type = "int primary key" },
    }, &.{"ON DELETE CASCADE"}));
    try expectSql("DROP TABLE `users`", try dropTable(a, "users"));
    try expectSql("ALTER TABLE `users` ADD `age` int", try addColumn(a, "users", "age", "int"));
    try expectSql("ALTER TABLE `users` DROP COLUMN `age`", try dropColumn(a, "users", "age"));
    try expectSql("ALTER TABLE `users` RENAME COLUMN `name` TO `username`", try renameColumn(a, "users", "name", "username"));
    try expectSql("CREATE INDEX `idx` ON `users` (`id1`, `id2`)", try createIndex(a, "users", "idx", &.{ "id1", "id2" }));
    try expectSql("CREATE UNIQUE INDEX `idx` ON `users` (`id1`, `id2`)", try createUniqueIndex(a, "users", "idx", &.{ "id1", "id2" }));
}

fn expectClause(expected: Bytes, comptime write: anytype, args: anytype) !void {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{ .arena = arena.allocator() };
    try @call(.auto, write, .{&b} ++ args);
    // A clause begins with its separating space.
    try testing.expectEqualStrings(expected, std.mem.trimStart(u8, b.sql.items, " "));
}

test "QB_BuildSelect" {
    try expectClause("SELECT *", writeSelect, .{ @as([]const Bytes, &.{}), false, @as(Bytes, "") });
    try expectClause("SELECT DISTINCT CALC_ROWS *", writeSelect, .{ @as([]const Bytes, &.{}), true, @as(Bytes, "CALC_ROWS") });
    try expectClause("SELECT `name`, `DOB1`", writeSelect, .{ @as([]const Bytes, &.{ "name", "DOB1" }), false, @as(Bytes, "") });
    try expectClause("SELECT `name` AS `Name`, `users`.`last_name`, `u`.`first1` AS `first`", writeSelect, .{
        @as([]const Bytes, &.{ "name As Name", "users.last_name", "u.first1 first" }), false, @as(Bytes, ""),
    });
}

test "QB_BuildFrom" {
    const cases = [_]struct { Bytes, []const Bytes }{
        .{ "", &.{} },
        .{ "FROM `users`", &.{"users"} },
        .{ "FROM `users`, `posts`", &.{ "users", "posts" } },
        .{ "FROM `users` `u`, `posts` `p`", &.{ "users u", "posts as p" } },
        .{ "FROM `pub`.`users` `p.u`, `posts` `p1`", &.{ "pub.users p.u", "posts AS p1" } },
    };
    for (cases) |case| try expectClause(case[0], writeFrom, .{case[1]});
}

test "QB_BuildGroupBy" {
    try expectClause("", writeGroupBy, .{@as([]const Bytes, &.{})});
    try expectClause("GROUP BY `name`", writeGroupBy, .{@as([]const Bytes, &.{"name"})});
    try expectClause("GROUP BY `name`, `age`", writeGroupBy, .{@as([]const Bytes, &.{ "name", "age" })});
}

test "QB_BuildWhere and BuildHaving" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash: Expression = .{ .hash = &.{ field("dept", "marketing"), field("age", 30) } };
    const cases = [_]struct { ?Expression, Bytes, usize }{
        .{ hash, "`age`={:p0} AND `dept`={:p1}", 2 },
        .{ null, "", 0 },
        .{ .new(""), "", 0 },
    };
    for (cases) |case| {
        for ([_]struct { Bytes, *const fn (*Builder, ?Expression) Error!void }{ .{ " WHERE ", writeWhere }, .{ " HAVING ", writeHaving } }) |clause| {
            var b: Builder = .{ .arena = a };
            try clause[1](&b, case[0]);
            const expected = if (case[1].len == 0) "" else try std.mem.concat(a, u8, &.{ clause[0], case[1] });
            try testing.expectEqualStrings(expected, b.sql.items);
            try testing.expectEqual(case[2], b.params.count());
        }
    }
}

test "QB_BuildOrderBy" {
    try expectClause("", writeOrderBy, .{@as([]const Bytes, &.{})});
    try expectClause("ORDER BY `name`", writeOrderBy, .{@as([]const Bytes, &.{"name"})});
    try expectClause("ORDER BY `name` ASC, `age` DESC, `id` desc", writeOrderBy, .{@as([]const Bytes, &.{ "name ASC", "age DESC", "id desc" })});
}

test "QB_BuildLimit" {
    const cases = [_]struct { i64, i64, Bytes }{
        .{ 10, -1, "LIMIT 10" },
        .{ 10, 0, "LIMIT 10" },
        .{ 10, 2, "LIMIT 10 OFFSET 2" },
        .{ 0, 2, "LIMIT 0 OFFSET 2" },
        .{ -1, 2, "LIMIT 9223372036854775807 OFFSET 2" },
        .{ -1, 0, "" },
    };
    for (cases) |case| try expectClause(case[2], writeLimit, .{ case[0], case[1] });
}

test "QB_BuildOrderByAndLimit" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectSql("SELECT * ORDER BY `name` LIMIT 10 OFFSET 2", try (Select{ .order_by = &.{"name"}, .limit = 10, .offset = 2 }).build(a));
    try expectSql("SELECT *", try (Select{ .limit = -1, .offset = -1 }).build(a));
    try expectSql("SELECT * ORDER BY `name`", try (Select{ .order_by = &.{"name"} }).build(a));
    try expectSql("SELECT * LIMIT 10", try (Select{ .limit = 10 }).build(a));
}

test "QB_BuildJoin" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Builder = .{ .arena = a };
    try writeJoins(&b, &.{.{ .type = "LEFT JOIN", .table = "users u", .on = .{ .raw = .{ .sql = "id=u.id", .params = &.{param("id", 1)} } } }});
    try testing.expectEqualStrings(" LEFT JOIN `users` `u` ON id=u.id", b.sql.items);
    try testing.expectEqual(1, b.params.count());
    try expectClause("INNER JOIN `users`", writeJoins, .{@as([]const Join, &.{.{ .type = "INNER JOIN", .table = "users" }})});
    try expectClause("", writeJoins, .{@as([]const Join, &.{})});
    try expectClause("INNER JOIN `users` LEFT JOIN `posts`", writeJoins, .{@as([]const Join, &.{
        .{ .type = "INNER JOIN", .table = "users" },
        .{ .type = "LEFT JOIN", .table = "posts" },
    })});
}

test "SqliteBuilder_BuildUnion and CombineUnion" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bound = raw("SELECT names");
    try bound.bind(a, &.{param("id", 1)});
    var b: Builder = .{ .arena = a };
    try writeUnions(&b, &.{.{ .query = bound }});
    try testing.expectEqualStrings(" UNION SELECT names", b.sql.items);
    try testing.expectEqual(1, b.params.count());
    try expectClause("UNION ALL SELECT names", writeUnions, .{@as([]const Union, &.{.{ .all = true, .query = raw("SELECT names") }})});
    try expectClause("", writeUnions, .{@as([]const Union, &.{})});
    try expectClause("UNION ALL SELECT names UNION SELECT ages", writeUnions, .{@as([]const Union, &.{
        .{ .all = true, .query = raw("SELECT names") },
        .{ .query = raw("SELECT ages") },
    })});
}

test "SelectQuery" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const minimal = try (Select{ .from = &.{"users"} }).build(a);
    try expectSql("SELECT * FROM `users`", minimal);
    try testing.expectEqual(0, minimal.params.count());

    var s: Select = .{ .columns = &.{ "id", "name" }, .pre_fragment = "pre", .post_fragment = "post" };
    try s.andSelect(a, &.{"age"});
    s.distinct = true;
    s.option = "CALC";
    s.from = &.{"users"};
    s.where = .new("age>30");
    try s.andWhere(a, .new("status=1"));
    try s.orWhere(a, .new("type=2"));
    try s.innerJoin(a, "profile", .new("user.id=profile.id"));
    try s.leftJoin(a, "team", null);
    try s.rightJoin(a, "dept", null);
    s.order_by = &.{ "age DESC", "type" };
    try s.andOrderBy(a, &.{"id"});
    s.group_by = &.{"id"};
    try s.andGroupBy(a, &.{"age"});
    s.having = .new("id>10");
    try s.andHaving(a, .new("id<20"));
    try s.orHaving(a, .new("type=3"));
    s.limit = 10;
    s.offset = 20;
    s.params = &.{param("id", 1)};
    try s.andBind(a, &.{param("age", 30)});
    const full = try s.build(a);
    try expectSql("pre SELECT DISTINCT CALC `id`, `name`, `age` FROM `users` INNER JOIN `profile` ON user.id=profile.id LEFT JOIN `team` RIGHT JOIN `dept` WHERE ((age>30) AND (status=1)) OR (type=2) GROUP BY `id`, `age` HAVING ((id>10) AND (id<20)) OR (type=3) ORDER BY `age` DESC, `type`, `id` LIMIT 10 OFFSET 20 post", full);
    try testing.expectEqual(2, full.params.count());

    var third: Select = .{};
    try third.andBind(a, &.{param("id", 1)});
    try testing.expectEqual(1, (try third.build(a)).params.count());

    const q1 = try (Select{ .from = &.{"users"}, .pre_fragment = "pre_q1" }).build(a);
    const q2 = try (Select{ .from = &.{"posts"}, .post_fragment = "post_q2" }).build(a);
    var profiles: Select = .{ .from = &.{"profiles"}, .pre_fragment = "pre", .post_fragment = "post" };
    try profiles.addUnion(a, q1, false);
    try profiles.addUnion(a, q2, true);
    // The SQLite builder writes a UNION without the parentheses of the standard one.
    try expectSql("pre SELECT * FROM `profiles` post UNION pre_q1 SELECT * FROM `users` UNION ALL SELECT * FROM `posts` post_q2", try profiles.build(a));
}

test "NewQuery" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var q = raw("SELECT * FROM users WHERE id={:id}");
    try testing.expectError(error.ParameterNotFound, q.compile(a));
    try testing.expectEqualStrings("id", q.missingParameter().?);
    try testing.expectEqual(0, q.params.count());
    try q.bind(a, &.{param("id", 1)});
    try testing.expectEqual(1, q.params.count());
    try testing.expectEqualStrings("SELECT * FROM users WHERE id=?", (try q.compile(a)).sql);
    try expectSql("SELECT * FROM users WHERE id={:id}", q);
}

test "DB_ProcessSQL" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { Bytes, Bytes, []const Bytes }{
        .{ "INSERT INTO employee (id, name, age) VALUES ({:id}, {:name}, {:age})", "INSERT INTO employee (id, name, age) VALUES (?, ?, ?)", &.{ "id", "name", "age" } },
        .{ "SELECT * FROM employee WHERE first_name LIKE {:keyword} OR last_name LIKE {:keyword}", "SELECT * FROM employee WHERE first_name LIKE ? OR last_name LIKE ?", &.{ "keyword", "keyword" } },
        .{ "SELECT * FROM employee WHERE first_name LIKE \"{:key?word}\" OR last_name LIKE {:keyword}", "SELECT * FROM employee WHERE first_name LIKE \"{:key?word}\" OR last_name LIKE ?", &.{"keyword"} },
        .{ "SELECT * FROM {{public.user}} WHERE [[user.id]]=1", "SELECT * FROM `public`.`user` WHERE `user`.`id`=1", &.{} },
    };
    for (cases) |case| {
        var q = raw(case[0]);
        // Each name is bound to itself, so the values show which names were found and in which order.
        for (case[2]) |name| try q.bind(a, &.{param(name, name)});
        const compiled = try q.compile(a);
        try testing.expectEqualStrings(case[1], compiled.sql);
        try testing.expectEqual(case[2].len, compiled.values.len);
        for (case[2], compiled.values) |name, v| try testing.expectEqualStrings(name, v.text);
    }
}

test "ReplacePlaceholders" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(0, (try raw("x").compile(a)).values.len);
    var q = raw("{:id} {:name}");
    try q.bind(a, &.{param("id", 1)});
    try testing.expectError(error.ParameterNotFound, q.compile(a));
    try q.bind(a, &.{ param("name", "xyz"), param("age", 30) });
    const values = (try q.compile(a)).values;
    try testing.expectEqual(2, values.len);
    try testing.expectEqual(1, values[0].integer);
    try testing.expectEqualStrings("xyz", values[1].text);
}

test "Query_logSQL" {
    var arena = TestArena.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var q = raw("SELECT * FROM users WHERE type={:type} AND id={:id} AND bytes={:bytes}");
    try q.bind(a, &.{ param("id", 1), param("type", "a"), .{ .name = "bytes", .value = .{ .blob = "test" } } });
    try testing.expectEqualStrings("SELECT * FROM users WHERE type='a' AND id=1 AND bytes=0x74657374", try q.logSql(a));

    var floats = raw("{:a} {:b} {:c} {:d} {:e}");
    try floats.bind(a, &.{ param("a", 1.1), param("b", 1e21), param("c", 1e-5), param("d", null), param("e", 2.0) });
    try floats.bind(a, &.{param("f", 1000000.0)});
    floats.sql = "{:a} {:b} {:c} {:d} {:e} {:f}";
    try testing.expectEqualStrings("1.1 1e+21 1e-05 <nil> 2 1e+06", try floats.logSql(a));
}
