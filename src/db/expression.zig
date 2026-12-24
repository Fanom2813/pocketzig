// Ported from: dbx@v1.14.0/expression.go
// Partial port of: dbx@v1.14.0/builder.go, db.go (SQLite quoting only; the statements are in query.zig)
//! WHERE expressions and the state they are built into. Every child slice and pointer is borrowed until the build is done.
//! The text is the one of dbx, with named `{:name}` placeholders; `query.Query.compile` turns them into `?`.
const std = @import("std");
const Value = @import("value.zig").Value;
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{ UnsupportedValue, InvalidExpression };

/// Named parameters. A later value for the same name replaces the earlier one.
pub const Params = std.array_hash_map.String(Value);

pub const Param = struct { name: []const u8, value: Value };

/// What can stand on the right side of a column.
pub const Term = union(enum) {
    value: Value,
    /// Built into the statement in place of a placeholder.
    expression: *const Expression,
    /// An IN list, only meaningful in a hash expression.
    list: []const Term,
};

/// One column of a hash expression, an INSERT or an UPDATE.
pub const Field = struct { name: []const u8, term: Term };

/// A Zig value as a SQL value. Strings are borrowed.
pub fn value(x: anytype) Value {
    const T = @TypeOf(x);
    if (T == Value) return x;
    return switch (@typeInfo(T)) {
        .null => .null,
        .bool => .{ .boolean = x },
        // The callers pass signed numbers, small ones and counts: nothing above an i64.
        .int, .comptime_int => .{ .integer = @intCast(x) },
        .float, .comptime_float => .{ .float = @floatCast(x) },
        .optional => if (x) |inner| value(inner) else .null,
        else => .{ .text = x },
    };
}

pub fn param(name: []const u8, x: anytype) Param {
    return .{ .name = name, .value = value(x) };
}

pub fn field(name: []const u8, x: anytype) Field {
    return .{ .name = name, .term = .{ .value = value(x) } };
}

pub fn term(x: anytype) Term {
    return .{ .value = value(x) };
}

/// A copy of the fields in the order dbx writes map keys.
pub fn sortedByName(arena: Allocator, fields: []const Field) Allocator.Error![]Field {
    const sorted = try arena.dupe(Field, fields);
    std.mem.sort(Field, sorted, {}, struct {
        fn less(_: void, a: Field, b: Field) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    return sorted;
}

pub const Raw = struct { sql: []const u8, params: []const Param = &.{} };

pub const In = struct { column: []const u8, values: []const Term, negate: bool = false };

pub const default_like_escape: []const [2][]const u8 = &.{ .{ "\\", "\\\\" }, .{ "%", "\\%" }, .{ "_", "\\_" } };

pub const Like = struct {
    column: []const u8,
    values: []const []const u8,
    operator: []const u8 = "LIKE",
    /// Join the values with OR instead of AND.
    either: bool = false,
    /// Wildcard before and after each value.
    left: bool = true,
    right: bool = true,
    escape: []const [2][]const u8 = default_like_escape,
};

pub const Exists = struct { expression: *const Expression, negate: bool = false };

pub const Between = struct { column: []const u8, from: Value, to: Value, negate: bool = false };

/// An expression made outside of this file, such as the ones of the record filters.
pub const Custom = struct {
    context: *const anyopaque,
    build: *const fn (context: *const anyopaque, builder: *Builder) Error!void,
};

pub const Expression = union(enum) {
    raw: Raw,
    /// `column = value` for each field, joined with AND.
    hash: []const Field,
    not: *const Expression,
    all: []const ?Expression,
    any: []const ?Expression,
    in: In,
    like: Like,
    exists: Exists,
    between: Between,
    enclose: *const Expression,
    custom: Custom,

    pub fn new(sql: []const u8) Expression {
        return .{ .raw = .{ .sql = sql } };
    }

    /// Appends the SQL text to the builder. An expression with nothing to say appends nothing.
    pub fn build(self: Expression, b: *Builder) Error!void {
        const start = b.len();
        switch (self) {
            .raw => |raw| {
                for (raw.params) |p| try b.put(p.name, p.value);
                try b.write(raw.sql);
            },
            .hash => |fields| try buildHash(b, fields),
            .not => |e| {
                try b.write("NOT (");
                const inner = b.len();
                try e.build(b);
                if (b.len() == inner) b.truncate(start) else try b.write(")");
            },
            .all => |list| try buildJoined(b, list, ") AND ("),
            .any => |list| try buildJoined(b, list, ") OR ("),
            .in => |in| try buildIn(b, in),
            .like => |like| try buildLike(b, like),
            .exists => |exists| {
                try b.write(if (exists.negate) "NOT EXISTS (" else "EXISTS (");
                const inner = b.len();
                try exists.expression.build(b);
                if (b.len() != inner) return b.write(")");
                b.truncate(start);
                if (!exists.negate) try b.write("0=1");
            },
            .between => |between| {
                var buf1: [24]u8 = undefined;
                var buf2: [24]u8 = undefined;
                // 24 bytes hold "p" and any usize.
                const first = std.fmt.bufPrint(&buf1, "p{d}", .{b.params.count()}) catch unreachable;
                const second = std.fmt.bufPrint(&buf2, "p{d}", .{b.params.count() + 1}) catch unreachable;
                const name1 = try b.arena.dupe(u8, first);
                const name2 = try b.arena.dupe(u8, second);
                try b.put(name1, between.from);
                try b.put(name2, between.to);
                try b.column(between.column);
                try b.write(if (between.negate) " NOT BETWEEN " else " BETWEEN ");
                try b.placeholder(name1);
                try b.write(" AND ");
                try b.placeholder(name2);
            },
            .enclose => |e| {
                try b.write("(");
                try e.build(b);
                if (b.len() == start + 1) b.truncate(start) else try b.write(")");
            },
            .custom => |custom| try custom.build(custom.context, b),
        }
    }

    fn buildHash(b: *Builder, fields: []const Field) Error!void {
        const start = b.len();
        for (try sortedByName(b.arena, fields)) |f| {
            const before = b.len();
            if (before != start) try b.write(" AND ");
            const part = b.len();
            switch (f.term) {
                .value => |v| if (v == .null) {
                    try b.column(f.name);
                    try b.write(" IS NULL");
                } else {
                    const name = try b.newName(v);
                    try b.column(f.name);
                    try b.write("=");
                    try b.placeholder(name);
                },
                .expression => |e| {
                    try b.write("(");
                    try e.build(b);
                    if (b.len() == part + 1) b.truncate(part) else try b.write(")");
                },
                .list => |list| try buildIn(b, .{ .column = f.name, .values = list }),
            }
            if (b.len() == part) b.truncate(before);
        }
    }

    fn buildJoined(b: *Builder, list: []const ?Expression, separator: []const u8) Error!void {
        if (list.len == 0) return;
        const start = b.len();
        try b.write("(");
        var count: usize = 0;
        for (list) |item| {
            const e = item orelse continue;
            const before = b.len();
            if (count > 0) try b.write(separator);
            const part = b.len();
            try e.build(b);
            if (b.len() == part) b.truncate(before) else count += 1;
        }
        // Like dbx: one part stands alone, no part at all gives "()".
        if (count == 1) _ = b.sql.orderedRemove(start) else try b.write(")");
    }

    fn buildIn(b: *Builder, in: In) Error!void {
        if (in.values.len == 0) {
            if (!in.negate) try b.write("0=1");
            return;
        }
        // The values are built first: an expression among them takes its parameter names in list order.
        const start = b.len();
        for (in.values, 0..) |item, i| {
            if (i > 0) try b.write(", ");
            switch (item) {
                .value => |v| if (v == .null) try b.write("NULL") else try b.placeholder(try b.newName(v)),
                .expression => |e| try e.build(b),
                .list => return error.UnsupportedValue,
            }
        }
        const values = try b.arena.dupe(u8, b.sql.items[start..]);
        b.truncate(start);
        try b.column(in.column);
        if (in.values.len == 1) {
            try b.write(if (in.negate) "<>" else "=");
            try b.write(values);
        } else {
            try b.write(if (in.negate) " NOT IN (" else " IN (");
            try b.write(values);
            try b.write(")");
        }
    }

    fn buildLike(b: *Builder, like: Like) Error!void {
        for (like.values, 0..) |raw, i| {
            var text = raw;
            for (like.escape) |pair| text = try std.mem.replaceOwned(u8, b.arena, text, pair[0], pair[1]);
            text = try std.mem.concat(b.arena, u8, &.{ if (like.left) "%" else "", text, if (like.right) "%" else "" });
            const name = try b.newName(.{ .text = text });
            if (i > 0) try b.write(if (like.either) " OR " else " AND ");
            try b.column(like.column);
            try b.write(" ");
            try b.write(like.operator);
            try b.write(" ");
            try b.placeholder(name);
        }
    }
};

/// The SQL text and the parameters of one statement while it is written. Everything lives in the arena.
pub const Builder = struct {
    arena: Allocator,
    sql: std.ArrayList(u8) = .empty,
    params: Params = .empty,

    pub fn len(b: *const Builder) usize {
        return b.sql.items.len;
    }

    pub fn truncate(b: *Builder, length: usize) void {
        b.sql.shrinkRetainingCapacity(length);
    }

    pub fn write(b: *Builder, text: []const u8) Allocator.Error!void {
        try b.sql.appendSlice(b.arena, text);
    }

    pub fn put(b: *Builder, name: []const u8, v: Value) Allocator.Error!void {
        try b.params.put(b.arena, name, v);
    }

    /// Stores a value under the next anonymous name, `p0`, `p1` and so on.
    pub fn newName(b: *Builder, v: Value) Allocator.Error![]const u8 {
        const name = try std.fmt.allocPrint(b.arena, "p{d}", .{b.params.count()});
        try b.put(name, v);
        return name;
    }

    pub fn placeholder(b: *Builder, name: []const u8) Allocator.Error!void {
        try b.write("{:");
        try b.write(name);
        try b.write("}");
    }

    pub fn simpleTable(b: *Builder, name: []const u8) Allocator.Error!void {
        if (std.mem.findScalar(u8, name, '`') != null) return b.write(name);
        try b.write("`");
        try b.write(name);
        try b.write("`");
    }

    pub fn simpleColumn(b: *Builder, name: []const u8) Allocator.Error!void {
        if (std.mem.eql(u8, name, "*")) return b.write(name);
        try b.simpleTable(name);
    }

    /// Quotes a table name, part by part. Expressions and `{{names}}` stay as they are.
    pub fn table(b: *Builder, name: []const u8) Allocator.Error!void {
        if (std.mem.findScalar(u8, name, '(') != null or std.mem.find(u8, name, "{{") != null) return b.write(name);
        var parts = std.mem.splitScalar(u8, name, '.');
        try b.simpleTable(parts.first());
        while (parts.next()) |part| {
            try b.write(".");
            try b.simpleTable(part);
        }
    }

    pub fn column(b: *Builder, name: []const u8) Allocator.Error!void {
        if (std.mem.findScalar(u8, name, '(') != null or std.mem.find(u8, name, "{{") != null or
            std.mem.find(u8, name, "[[") != null) return b.write(name);
        const dot = std.mem.findScalarLast(u8, name, '.') orelse return b.simpleColumn(name);
        try b.table(name[0..dot]);
        try b.write(".");
        try b.simpleColumn(name[dot + 1 ..]);
    }
};

pub fn quoteTableName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var b: Builder = .{ .arena = arena };
    try b.table(name);
    return b.sql.items;
}

pub fn quoteColumnName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var b: Builder = .{ .arena = arena };
    try b.column(name);
    return b.sql.items;
}

pub fn quoteSimpleTableName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var b: Builder = .{ .arena = arena };
    try b.simpleTable(name);
    return b.sql.items;
}

pub fn quoteSimpleColumnName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var b: Builder = .{ .arena = arena };
    try b.simpleColumn(name);
    return b.sql.items;
}

/// A string literal.
pub fn quote(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const doubled = try std.mem.replaceOwned(u8, arena, text, "'", "''");
    return std.mem.concat(arena, u8, &.{ "'", doubled, "'" });
}

const testing = std.testing;

/// Builds into an arena that the test owns.
const Fixture = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
    }

    fn builder(f: *Fixture) Builder {
        return .{ .arena = f.arena.allocator() };
    }

    fn expect(f: *Fixture, expected: []const u8, e: Expression) !void {
        var b = f.builder();
        try e.build(&b);
        try testing.expectEqualStrings(expected, b.sql.items);
    }

    fn expectCounted(f: *Fixture, expected: []const u8, count: usize, e: Expression) !void {
        var b = f.builder();
        try e.build(&b);
        try testing.expectEqualStrings(expected, b.sql.items);
        try testing.expectEqual(count, b.params.count());
    }
};

test "Exp" {
    var f: Fixture = .{};
    defer f.deinit();
    var b = f.builder();
    try b.put("k2", value("v2"));
    try Expression.new("s1").build(&b);
    try testing.expectEqualStrings("s1", b.sql.items);
    try testing.expectEqual(1, b.params.count());
    b.truncate(0);
    try (Expression{ .raw = .{ .sql = "s2", .params = &.{param("k1", "v1")} } }).build(&b);
    try testing.expectEqualStrings("s2", b.sql.items);
    try testing.expectEqual(2, b.params.count());
}

test "HashExp" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.expect("", .{ .hash = &.{} });
    const s1: Expression = .{ .raw = .{ .sql = "s1", .params = &.{param("ka", "va")} } };
    var b = f.builder();
    try b.put("k0", value("v0"));
    try (Expression{ .hash = &.{
        field("k4", "abc"),
        field("k1", null),
        .{ .name = "k5", .term = .{ .list = &.{ term(1), term(2) } } },
        .{ .name = "k2", .term = .{ .expression = &s1 } },
        field("k3", 1.1),
    } }).build(&b);
    try testing.expectEqualStrings("`k1` IS NULL AND (s1) AND `k3`={:p2} AND `k4`={:p3} AND `k5` IN ({:p4}, {:p5})", b.sql.items);
    try testing.expectEqual(6, b.params.count());
    try testing.expectEqual(2, b.params.get("p5").?.integer);
}

test "NotExp" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.expect("NOT (s1)", .{ .not = &Expression.new("s1") });
    try f.expect("", .{ .not = &Expression.new("") });
}

test "AndOrExp" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.expectCounted("(s1) AND (s2)", 2, .{ .all = &.{
        .{ .raw = .{ .sql = "s1", .params = &.{param("k1", "v1")} } },
        Expression.new(""),
        .{ .raw = .{ .sql = "s2", .params = &.{param("k2", "v2")} } },
    } });
    try f.expect("(s1) OR (s2)", .{ .any = &.{ Expression.new("s1"), Expression.new("s2") } });
    try f.expect("", .{ .all = &.{} });
    try f.expect("s1", .{ .all = &.{Expression.new("s1")} });
    try f.expect("s1", .{ .all = &.{ Expression.new("s1"), null } });
    try f.expect("()", .{ .all = &.{ Expression.new(""), null } });
}

test "InExp" {
    var f: Fixture = .{};
    defer f.deinit();
    const three: []const Term = &.{ term(1), term(2), term(3) };
    try f.expectCounted("`age` IN ({:p0}, {:p1}, {:p2})", 3, .{ .in = .{ .column = "age", .values = three } });
    try f.expectCounted("`age`={:p0}", 1, .{ .in = .{ .column = "age", .values = three[0..1] } });
    try f.expectCounted("`age` NOT IN ({:p0}, {:p1}, {:p2})", 3, .{ .in = .{ .column = "age", .values = three, .negate = true } });
    try f.expectCounted("`age`<>{:p0}", 1, .{ .in = .{ .column = "age", .values = three[0..1], .negate = true } });
    try f.expect("0=1", .{ .in = .{ .column = "age", .values = &.{} } });
    try f.expect("", .{ .in = .{ .column = "age", .values = &.{}, .negate = true } });
}

test "LikeExp" {
    var f: Fixture = .{};
    defer f.deinit();
    const abc: []const []const u8 = &.{ "a", "b", "c" };
    try f.expectCounted("`name` LIKE {:p0} AND `name` LIKE {:p1} AND `name` LIKE {:p2}", 3, .{ .like = .{ .column = "name", .values = abc } });
    try f.expectCounted("`name` LIKE {:p0}", 1, .{ .like = .{ .column = "name", .values = abc[0..1] } });
    try f.expect("", .{ .like = .{ .column = "name", .values = &.{} } });
    try f.expectCounted("`name` NOT LIKE {:p0} AND `name` NOT LIKE {:p1} AND `name` NOT LIKE {:p2}", 3, .{ .like = .{ .column = "name", .values = abc, .operator = "NOT LIKE" } });
    try f.expectCounted("`name` LIKE {:p0} OR `name` LIKE {:p1} OR `name` LIKE {:p2}", 3, .{ .like = .{ .column = "name", .values = abc, .either = true } });
    try f.expectCounted("`name` NOT LIKE {:p0} OR `name` NOT LIKE {:p1} OR `name` NOT LIKE {:p2}", 3, .{ .like = .{ .column = "name", .values = abc, .operator = "NOT LIKE", .either = true } });

    const cases = [_]struct { expected: []const u8, like: Like }{
        .{ .expected = "%a\\_\\\\\\%%", .like = .{ .column = "name", .values = &.{"a_\\%"} } },
        .{ .expected = "a%", .like = .{ .column = "name", .values = &.{"a"}, .left = false } },
        .{ .expected = "%a", .like = .{ .column = "name", .values = &.{"a"}, .right = false } },
        .{ .expected = "a", .like = .{ .column = "name", .values = &.{"a"}, .left = false, .right = false } },
        .{ .expected = "%a", .like = .{ .column = "name", .values = &.{"%a"}, .left = false, .right = false, .escape = &.{} } },
    };
    for (cases) |case| {
        var b = f.builder();
        try (Expression{ .like = case.like }).build(&b);
        try testing.expectEqualStrings(case.expected, b.params.get("p0").?.text);
    }
}

test "BetweenExp" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.expectCounted("`age` BETWEEN {:p0} AND {:p1}", 2, .{ .between = .{ .column = "age", .from = value(30), .to = value(40) } });
    try f.expectCounted("`age` NOT BETWEEN {:p0} AND {:p1}", 2, .{ .between = .{ .column = "age", .from = value(30), .to = value(40), .negate = true } });
}

test "ExistsExp" {
    var f: Fixture = .{};
    defer f.deinit();
    const s1 = Expression.new("s1");
    const empty = Expression.new("");
    try f.expect("EXISTS (s1)", .{ .exists = .{ .expression = &s1 } });
    try f.expect("NOT EXISTS (s1)", .{ .exists = .{ .expression = &s1, .negate = true } });
    try f.expect("0=1", .{ .exists = .{ .expression = &empty } });
    try f.expect("", .{ .exists = .{ .expression = &empty, .negate = true } });
}

test "EncloseExp" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.expect("", .{ .enclose = &Expression.new("") });
    try f.expect("(s1)", .{ .enclose = &Expression.new("s1") });
    try f.expect("((s1))", .{ .enclose = &Expression.new("(s1)") });
}

test "custom expression" {
    var f: Fixture = .{};
    defer f.deinit();
    const column: []const u8 = "users.name";
    const Quoted = struct {
        fn build(context: *const anyopaque, b: *Builder) Error!void {
            const name: *const []const u8 = @ptrCast(@alignCast(context));
            try b.column(name.*);
            try b.write("=");
            try b.placeholder(try b.newName(value(1)));
        }
    };
    try f.expectCounted("`users`.`name`={:p0}", 1, .{ .custom = .{ .context = @ptrCast(&column), .build = Quoted.build } });
}

test "StandardBuilder_Quote and simple names" {
    var f: Fixture = .{};
    defer f.deinit();
    const a = f.arena.allocator();
    try testing.expectEqualStrings("'abc'", try quote(a, "abc"));
    try testing.expectEqualStrings("'I''m'", try quote(a, "I'm"));
    try testing.expectEqualStrings("''", try quote(a, ""));
    for ([_][2][]const u8{ .{ "abc", "`abc`" }, .{ "`abc`", "`abc`" }, .{ "{{abc}}", "`{{abc}}`" }, .{ "a.bc", "`a.bc`" } }) |case| {
        try testing.expectEqualStrings(case[1], try quoteSimpleTableName(a, case[0]));
        try testing.expectEqualStrings(case[1], try quoteSimpleColumnName(a, case[0]));
    }
    try testing.expectEqualStrings("*", try quoteSimpleColumnName(a, "*"));
}

test "DB_QuoteTableName" {
    var f: Fixture = .{};
    defer f.deinit();
    for ([_][2][]const u8{
        .{ "users", "`users`" },
        .{ "`users`", "`users`" },
        .{ "(select)", "(select)" },
        .{ "{{users}}", "{{users}}" },
        .{ "public.db1.users", "`public`.`db1`.`users`" },
    }) |case| try testing.expectEqualStrings(case[1], try quoteTableName(f.arena.allocator(), case[0]));
}

test "DB_QuoteColumnName" {
    var f: Fixture = .{};
    defer f.deinit();
    for ([_][2][]const u8{
        .{ "*", "*" },
        .{ "users.*", "`users`.*" },
        .{ "name", "`name`" },
        .{ "`name`", "`name`" },
        .{ "(select)", "(select)" },
        .{ "{{name}}", "{{name}}" },
        .{ "[[name]]", "[[name]]" },
        .{ "public.db1.users", "`public`.`db1`.`users`" },
    }) |case| try testing.expectEqualStrings(case[1], try quoteColumnName(f.arena.allocator(), case[0]));
}
