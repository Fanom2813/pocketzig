// Ported from: tools/search/multi_match_subquery.go
const std = @import("std");
const expression = @import("../../db/expression.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Builder = expression.Builder;

pub const Join = struct {
    table_name: Bytes,
    table_alias: Bytes,
    on: ?expression.Expression = null,
};

/// The values of one multi valued operand for one row of the outer query. The resolver fills it.
pub const MultiMatchSubquery = struct {
    target_table_alias: Bytes = "",
    from_table_name: Bytes = "",
    from_table_alias: Bytes = "",
    value_identifier: Bytes = "",
    joins: std.ArrayList(Join) = .empty,
    params: expression.Params = .empty,

    /// Borrows the subquery, which must not move.
    pub fn asExpression(m: *const MultiMatchSubquery) expression.Expression {
        return .{ .custom = .{ .context = m, .build = buildErased } };
    }

    fn buildErased(context: *const anyopaque, b: *Builder) expression.Error!void {
        const m: *const MultiMatchSubquery = @ptrCast(@alignCast(context));
        try m.build(b);
    }

    pub fn build(m: MultiMatchSubquery, b: *Builder) expression.Error!void {
        if (m.target_table_alias.len == 0 or m.from_table_name.len == 0 or m.from_table_alias.len == 0) {
            return b.write("0=1");
        }
        for (m.params.keys(), m.params.values()) |name, v| try b.put(name, v);
        try b.write("SELECT ");
        try b.column(m.value_identifier);
        try b.write(" as [[multiMatchValue]] FROM ");
        try b.table(m.from_table_name);
        try b.write(" ");
        try b.table(m.from_table_alias);
        try b.write(" ");
        for (m.joins.items, 0..) |join, i| {
            if (i > 0) try b.write(" ");
            try b.write("LEFT JOIN ");
            try b.table(join.table_name);
            try b.write(" ");
            try b.table(join.table_alias);
            if (join.on) |on| {
                try b.write(" ON ");
                try on.build(b);
            }
        }
        try b.write(" WHERE ");
        try b.column(try std.mem.concat(b.arena, u8, &.{ m.from_table_alias, ".id" }));
        try b.write(" = ");
        try b.column(try std.mem.concat(b.arena, u8, &.{ m.target_table_alias, ".id" }));
    }
};

test "MultiMatchSubqueryBuild" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mm: MultiMatchSubquery = .{
        .target_table_alias = "test_TargetTableAlias",
        .from_table_name = "test_FromTableName",
        .from_table_alias = "test_FromTableAlias",
        .value_identifier = "({:mm},{:external})",
    };
    try mm.joins.append(a, .{ .table_name = "join_table1", .table_alias = "join_alias1" });
    try mm.joins.append(a, .{
        .table_name = "join_table2",
        .table_alias = "join_alias2",
        .on = .{ .raw = .{ .sql = "123={:join}", .params = &.{expression.param("join", "test_join")} } },
    });
    try mm.params.put(a, "mm", expression.value("test_mm"));

    var b: Builder = .{ .arena = a };
    try b.put("external", expression.value("test_external"));
    try mm.asExpression().build(&b);
    try testing.expectEqualStrings("SELECT ({:mm},{:external}) as [[multiMatchValue]] FROM `test_FromTableName` `test_FromTableAlias` LEFT JOIN `join_table1` `join_alias1` LEFT JOIN `join_table2` `join_alias2` ON 123={:join} WHERE `test_FromTableAlias`.`id` = `test_TargetTableAlias`.`id`", b.sql.items);

    // The params of all expressions are merged into the root.
    try testing.expectEqual(3, b.params.count());
    for ([_][2]Bytes{ .{ "external", "test_external" }, .{ "join", "test_join" }, .{ "mm", "test_mm" } }) |case| {
        try testing.expectEqualStrings(case[1], b.params.get(case[0]).?.text);
    }
}
