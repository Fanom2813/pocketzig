// Ported from: tools/dbutils/index.go, json.go, table.go
const std = @import("std");
const Regexp = @import("regexp/Regexp.zig");
const Tokenizer = @import("tokenizer.zig").Tokenizer;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const IndexColumn = struct {
    /// Identifier or expression.
    name: Bytes,
    collate: Bytes = "",
    sort: Bytes = "",
};

/// One parsed CREATE INDEX statement.
pub const Index = struct {
    schema_name: Bytes = "",
    index_name: Bytes = "",
    table_name: Bytes = "",
    where: Bytes = "",
    columns: []const IndexColumn = &.{},
    unique: bool = false,
    optional: bool = false,

    pub fn isValid(index: Index) bool {
        return index.index_name.len > 0 and index.table_name.len > 0 and index.columns.len > 0;
    }

    /// The CREATE INDEX statement, or "" when the index is not valid. Caller owns it.
    pub fn build(index: Index, allocator: Allocator) Allocator.Error![]u8 {
        if (!index.isValid()) return allocator.alloc(u8, 0);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const many = index.columns.len > 1;

        try out.appendSlice(allocator, "CREATE ");
        if (index.unique) try out.appendSlice(allocator, "UNIQUE ");
        try out.appendSlice(allocator, "INDEX ");
        if (index.optional) try out.appendSlice(allocator, "IF NOT EXISTS ");
        if (index.schema_name.len > 0) try out.print(allocator, "`{s}`.", .{index.schema_name});
        try out.print(allocator, "`{s}` ON `{s}` (", .{ index.index_name, index.table_name });
        if (many) try out.appendSlice(allocator, "\n  ");

        var has_column = false;
        for (index.columns) |column| {
            const name = trimSpace(column.name);
            if (name.len == 0) continue;
            if (has_column) try out.appendSlice(allocator, ",\n  ");
            // With a parenthesis or a space it is most likely an expression.
            if (std.mem.findAny(u8, column.name, "( ") != null) {
                try out.appendSlice(allocator, name);
            } else {
                try out.print(allocator, "`{s}`", .{name});
            }
            if (column.collate.len > 0) try out.print(allocator, " COLLATE {s}", .{column.collate});
            if (column.sort.len > 0) {
                try out.append(allocator, ' ');
                for (column.sort) |c| try out.append(allocator, std.ascii.toUpper(c));
            }
            has_column = true;
        }
        if (has_column and many) try out.append(allocator, '\n');
        try out.append(allocator, ')');
        if (index.where.len > 0) try out.print(allocator, " WHERE {s}", .{index.where});
        return out.toOwnedSlice(allocator);
    }
};

const index_pattern =
    \\(?i)\s*create\s+(unique\s+)?\s*index\s*(if\s+not\s+exists\s+)?(\S*)\s+on\s+(\S*)\s*\(([\s\S]*?)\)(?:\s+where\s+([\s\S]*?))?\s*$
;
const index_column_pattern =
    \\(?i)^([\s\S]+?)(?:\s+collate\s+([\w]+))?(?:\s+(asc|desc))?\s*$
;

/// What `strings.TrimSpace` of Go removes from ASCII and Latin-1 text.
fn trimSpace(text: Bytes) Bytes {
    var rest = text;
    const spaces = [_]Bytes{ " ", "\t", "\n", "\x0b", "\x0c", "\r", "\u{85}", "\u{a0}" };
    outer: while (true) {
        for (spaces) |space| {
            if (std.mem.startsWith(u8, rest, space)) {
                rest = rest[space.len..];
                continue :outer;
            }
            if (std.mem.endsWith(u8, rest, space)) {
                rest = rest[0 .. rest.len - space.len];
                continue :outer;
            }
        }
        return rest;
    }
}

const trim_chars = "`\"'[]\r\n\t\x0c\x0b ";

fn trimName(text: Bytes) Bytes {
    return std.mem.trim(u8, text, trim_chars);
}

const Matcher = struct {
    regexp: Regexp,
    offsets: [14]usize = undefined,

    fn group(m: *const Matcher, input: Bytes, number: usize) Bytes {
        const start = m.offsets[number * 2];
        const end = m.offsets[number * 2 + 1];
        if (start > input.len or end > input.len) return "";
        return input[start..end];
    }

    /// Both patterns are constants, so only running out of memory can stop the compile.
    fn init(arena: Allocator, pattern: Bytes) Allocator.Error!Matcher {
        return .{ .regexp = Regexp.compile(arena, pattern) catch return error.OutOfMemory };
    }

    fn match(m: *Matcher, arena: Allocator, input: Bytes) Allocator.Error!bool {
        return m.regexp.findSubmatch(arena, input, &m.offsets) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => false,
        };
    }
};

/// The tokens up to the first error, as Go keeps them.
fn tokens(arena: Allocator, input: Bytes, separators: Bytes) Allocator.Error![]const Bytes {
    var tokenizer: Tokenizer = try .init(arena, input);
    tokenizer.separators = separators;
    var list: std.ArrayList(Bytes) = .empty;
    while (tokenizer.scan() catch null) |token| try list.append(arena, token);
    return list.items;
}

/// Parses a CREATE INDEX statement. The result borrows `sql` and the arena. Anything else gives an invalid index.
pub fn parseIndex(arena: Allocator, sql: Bytes) Allocator.Error!Index {
    var result: Index = .{};
    var matcher: Matcher = try .init(arena, index_pattern);
    if (!try matcher.match(arena, sql)) return result;

    result.unique = trimSpace(matcher.group(sql, 1)).len > 0;
    result.optional = trimSpace(matcher.group(sql, 2)).len > 0;

    const names = try tokens(arena, matcher.group(sql, 3), ".");
    if (names.len == 1) {
        result.index_name = trimName(names[0]);
    } else if (names.len == 2) {
        result.schema_name = trimName(names[0]);
        result.index_name = trimName(names[1]);
    }
    result.table_name = trimName(matcher.group(sql, 4));

    const raw_columns = try tokens(arena, matcher.group(sql, 5), ",");
    var columns: std.ArrayList(IndexColumn) = .empty;
    var column_matcher: Matcher = try .init(arena, index_column_pattern);
    for (raw_columns) |raw| {
        if (!try column_matcher.match(arena, raw)) continue;
        const name = trimName(column_matcher.group(raw, 1));
        if (name.len == 0) continue;
        const sort = column_matcher.group(raw, 3);
        try columns.append(arena, .{
            .name = name,
            .collate = trimSpace(column_matcher.group(raw, 2)),
            .sort = try std.ascii.allocUpperString(arena, sort),
        });
    }
    // A column that did not parse leaves no columns, so that the index is invalid.
    if (raw_columns.len == columns.items.len) result.columns = columns.items;

    result.where = trimSpace(matcher.group(sql, 6));
    return result;
}

/// The first unique index over exactly this column. A WHERE clause does not matter.
pub fn findSingleColumnUniqueIndex(arena: Allocator, indexes: []const Bytes, column: Bytes) Allocator.Error!?Index {
    for (indexes) |sql| {
        const index = try parseIndex(arena, sql);
        // ASCII case folding: column names are ASCII.
        if (index.unique and index.columns.len == 1 and std.ascii.eqlIgnoreCase(index.columns[0].name, column)) return index;
    }
    return null;
}

pub fn hasSingleColumnUniqueIndex(arena: Allocator, column: Bytes, indexes: []const Bytes) Allocator.Error!bool {
    return try findSingleColumnUniqueIndex(arena, indexes, column) != null;
}

/// `json_each` that also works with a column that does not hold JSON. Caller owns it.
pub fn jsonEach(allocator: Allocator, column: Bytes) Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "json_each(CASE WHEN iif(json_valid([[{0s}]]), json_type([[{0s}]])='array', FALSE) THEN [[{0s}]] ELSE json_array([[{0s}]]) END)",
        .{column},
    );
}

/// Length of a column that may not hold JSON: 0 for "" and NULL. Caller owns it.
pub fn jsonArrayLength(allocator: Allocator, column: Bytes) Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "json_array_length(CASE WHEN iif(json_valid([[{0s}]]), json_type([[{0s}]])='array', FALSE) THEN [[{0s}]] " ++
            "ELSE (CASE WHEN [[{0s}]] = '' OR [[{0s}]] IS NULL THEN json_array() ELSE json_array([[{0s}]]) END) END)",
        .{column},
    );
}

/// `JSON_EXTRACT` that also works with a column that does not hold JSON. Caller owns it.
pub fn jsonExtract(allocator: Allocator, column: Bytes, path: Bytes) Allocator.Error![]u8 {
    const dot: Bytes = if (path.len > 0 and path[0] != '[') "." else "";
    return std.fmt.allocPrint(
        allocator,
        "(CASE WHEN json_valid([[{0s}]]) THEN JSON_EXTRACT([[{0s}]], '${1s}{2s}') " ++
            "ELSE JSON_EXTRACT(json_object('pb', [[{0s}]]), '$.pb{1s}{2s}') END)",
        .{ column, dot, path },
    );
}

pub const Aliased = struct { name: Bytes, alias: Bytes };

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\x0c' or c == '\r';
}

fn isAliasByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn beforeSpaces(text: Bytes, end: usize) usize {
    var i = end;
    while (i > 0 and isSpace(text[i - 1])) i -= 1;
    return i;
}

/// Splits "name alias" and "name AS alias" as the regexp `(?i:\s+as\s+|\s+)([\w\-_\.]+)$` of dbx does.
pub fn splitAlias(identifier: Bytes) ?Aliased {
    var start = identifier.len;
    while (start > 0 and isAliasByte(identifier[start - 1])) start -= 1;
    var end = beforeSpaces(identifier, start);
    if (start == identifier.len or end == start) return null;
    const alias = identifier[start..];
    if (end >= 3 and std.ascii.eqlIgnoreCase(identifier[end - 2 .. end], "as") and isSpace(identifier[end - 3]))
        end = beforeSpaces(identifier, end - 2);
    return .{ .name = identifier[0..end], .alias = alias };
}

/// The alias of a column or table identifier, or the identifier itself.
pub fn aliasOrIdentifier(identifier: Bytes) Bytes {
    return if (splitAlias(identifier)) |split| split.alias else identifier;
}

const testing = std.testing;

fn expectIndex(expected: Index, actual: Index) !void {
    try testing.expectEqual(expected.unique, actual.unique);
    try testing.expectEqual(expected.optional, actual.optional);
    try testing.expectEqualStrings(expected.schema_name, actual.schema_name);
    try testing.expectEqualStrings(expected.index_name, actual.index_name);
    try testing.expectEqualStrings(expected.table_name, actual.table_name);
    try testing.expectEqualStrings(expected.where, actual.where);
    try testing.expectEqual(expected.columns.len, actual.columns.len);
    for (expected.columns, actual.columns) |want, got| {
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqualStrings(want.collate, got.collate);
        try testing.expectEqualStrings(want.sort, got.sort);
    }
}

test "ParseIndex" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const simple: Index = .{ .index_name = "indexname", .table_name = "tablename", .columns = &.{.{ .name = "col1" }} };
    const cases = [_]struct { sql: Bytes, expected: Index }{
        .{ .sql = "invalid", .expected = .{} },
        .{ .sql = "create index on ()", .expected = .{} },
        .{ .sql = "create index a.b.c on ()", .expected = .{} },
        .{ .sql = "  create index indexname on tablename   (col1)  ", .expected = simple },
        .{ .sql = "create index indexname on tablename(col1)", .expected = simple },
        .{
            .sql = "CREATE UNIQUE INDEX IF NOT EXISTS \"schemaname\".[indexname] on 'tablename' (\n" ++
                "\t\t\t\tcol0,\n\t\t\t\t`col1`,\n\t\t\t\tjson_extract(\"col2_multiline\",\n \"$.a\") asc,\n" ++
                "\t\t\t\t\"col3\" collate NOCASE,\n\t\t\t\t\"col4\" collate RTRIM desc\n" ++
                "\t\t\t) where cast(test1 as \nint) = 1 and test2 != ''",
            .expected = .{
                .unique = true,
                .optional = true,
                .schema_name = "schemaname",
                .index_name = "indexname",
                .table_name = "tablename",
                .columns = &.{
                    .{ .name = "col0" },
                    .{ .name = "col1" },
                    .{ .name = "json_extract(\"col2_multiline\",\n \"$.a\")", .sort = "ASC" },
                    .{ .name = "col3", .collate = "NOCASE" },
                    .{ .name = "col4", .collate = "RTRIM", .sort = "DESC" },
                },
                .where = "cast(test1 as \nint) = 1 and test2 != ''",
            },
        },
    };
    for (cases) |case| try expectIndex(case.expected, try parseIndex(arena.allocator(), case.sql));
}

const one_column: []const IndexColumn = &.{.{ .name = "col" }};
const invalid_indexes = [_]Index{
    .{},
    .{ .table_name = "table", .columns = one_column },
    .{ .index_name = "index", .columns = one_column },
    .{ .index_name = "index", .table_name = "table" },
};

test "IndexIsValid" {
    for (invalid_indexes) |index| try testing.expect(!index.isValid());
    try testing.expect((Index{ .index_name = "index", .table_name = "table", .columns = one_column }).isValid());
    try testing.expect((Index{
        .optional = true,
        .unique = true,
        .schema_name = "schema",
        .index_name = "index",
        .table_name = "table",
        .columns = one_column,
        .where = "test = 1 OR test = 2",
    }).isValid());
}

fn expectBuild(expected: Bytes, index: Index) !void {
    const sql = try index.build(testing.allocator);
    defer testing.allocator.free(sql);
    try testing.expectEqualStrings(expected, sql);
}

test "IndexBuild" {
    for (invalid_indexes) |index| try expectBuild("", index);
    try expectBuild("CREATE INDEX `index` ON `table` (`col`)", .{ .index_name = "index", .table_name = "table", .columns = one_column });
    try expectBuild("CREATE UNIQUE INDEX IF NOT EXISTS `schema`.`index` ON `table` (\n  `col1` COLLATE NOCASE ASC,\n" ++
        "  `col2` DESC,\n  json_extract(\"col3\", \"$.a\") COLLATE NOCASE\n) WHERE test = 1 OR test = 2", .{
        .optional = true,
        .unique = true,
        .schema_name = "schema",
        .index_name = "index",
        .table_name = "table",
        .columns = &.{
            .{ .name = "col1", .collate = "NOCASE", .sort = "asc" },
            .{ .name = "col2", .sort = "desc" },
            .{ .name = "json_extract(\"col3\", \"$.a\")", .collate = "NOCASE" },
        },
        .where = "test = 1 OR test = 2",
    });
}

const unique_index_cases = [_]struct { column: Bytes, indexes: []const Bytes, expected: bool }{
    .{ .column = "test", .indexes = &.{}, .expected = false },
    .{ .column = "", .indexes = &.{"CREATE UNIQUE INDEX `index1` ON `example` (`test`)"}, .expected = false },
    .{ .column = "test", .indexes = &.{"CREATE UNIQUE INDEX `index1` ON `example` (`test2`)"}, .expected = false },
    .{ .column = "test", .indexes = &.{"CREATE INDEX `index1` ON `example` (`test`)"}, .expected = false },
    .{ .column = "test", .indexes = &.{"CREATE UNIQUE INDEX `index1` ON `example` (`test`)"}, .expected = true },
    .{ .column = "test", .indexes = &.{"CREATE UNIQUE INDEX `index1` ON `example` (`test`, `test2`)"}, .expected = false },
    .{ .column = "test", .indexes = &.{
        "CREATE UNIQUE INDEX `index1` ON `example` (`test`, `test2`)",
        "CREATE UNIQUE INDEX `index2` ON `example` (`test`)",
    }, .expected = true },
    .{ .column = "test", .indexes = &.{"CREATE UNIQUE INDEX `index` ON `example` (`test`) where test != ''"}, .expected = true },
};

test "HasSingleColumnUniqueIndex" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (unique_index_cases) |case|
        try testing.expectEqual(case.expected, try hasSingleColumnUniqueIndex(arena.allocator(), case.column, case.indexes));
}

test "FindSingleColumnUniqueIndex" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (unique_index_cases) |case| {
        const found = try findSingleColumnUniqueIndex(arena.allocator(), case.indexes, case.column);
        try testing.expectEqual(case.expected, found != null);
        if (found) |index| try testing.expect(std.ascii.eqlIgnoreCase(index.columns[0].name, case.column));
    }
}

fn expectOwned(expected: Bytes, actual: []u8) !void {
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "JSONEach" {
    try expectOwned(
        "json_each(CASE WHEN iif(json_valid([[a.b]]), json_type([[a.b]])='array', FALSE) THEN [[a.b]] ELSE json_array([[a.b]]) END)",
        try jsonEach(testing.allocator, "a.b"),
    );
}

test "JSONArrayLength" {
    try expectOwned(
        "json_array_length(CASE WHEN iif(json_valid([[a.b]]), json_type([[a.b]])='array', FALSE) THEN [[a.b]] ELSE (CASE WHEN [[a.b]] = '' OR [[a.b]] IS NULL THEN json_array() ELSE json_array([[a.b]]) END) END)",
        try jsonArrayLength(testing.allocator, "a.b"),
    );
}

test "JSONExtract" {
    try expectOwned(
        "(CASE WHEN json_valid([[a.b]]) THEN JSON_EXTRACT([[a.b]], '$') ELSE JSON_EXTRACT(json_object('pb', [[a.b]]), '$.pb') END)",
        try jsonExtract(testing.allocator, "a.b", ""),
    );
    try expectOwned(
        "(CASE WHEN json_valid([[a.b]]) THEN JSON_EXTRACT([[a.b]], '$[1].a[2]') ELSE JSON_EXTRACT(json_object('pb', [[a.b]]), '$.pb[1].a[2]') END)",
        try jsonExtract(testing.allocator, "a.b", "[1].a[2]"),
    );
    try expectOwned(
        "(CASE WHEN json_valid([[a.b]]) THEN JSON_EXTRACT([[a.b]], '$.a.b[2].c') ELSE JSON_EXTRACT(json_object('pb', [[a.b]]), '$.pb.a.b[2].c') END)",
        try jsonExtract(testing.allocator, "a.b", "a.b[2].c"),
    );
}

test "AliasOrIdentifier" {
    for ([_][2]Bytes{
        .{ "", "" },
        .{ "abc", "abc" },
        .{ "abc  ", "abc  " },
        .{ "abc.def", "abc.def" },
        .{ "abc.123 def", "def" },
        .{ "abc.123 as def.456", "def.456" },
        .{ "(abc) def", "def" },
        .{ "(abc) as def", "def" },
        .{ "abc   def", "def" },
        .{ "abc as   def", "def" },
        .{ "a b c d", "d" },
        .{ "a b c as d", "d" },
    }) |case| try testing.expectEqualStrings(case[1], aliasOrIdentifier(case[0]));
}

test "splitAlias leaves the name before AS" {
    try testing.expectEqualStrings("name", splitAlias("name As Name").?.name);
    try testing.expectEqualStrings("a", splitAlias("a  as  b").?.name);
    try testing.expectEqualStrings("a", splitAlias("a as").?.name);
}
