// Ported from: core/record_field_resolver_replace_expr.go
//! An expression in which a placeholder identifier of `old` is replaced by the whole of `new`.
const std = @import("std");
const expression = @import("../db/expression.zig");
const Builder = expression.Builder;

pub const ReplaceWithExpression = struct {
    placeholder: []const u8,
    old: expression.Expression,
    new: expression.Expression,

    /// Borrows the value, which must not move.
    pub fn asExpression(e: *const ReplaceWithExpression) expression.Expression {
        return .{ .custom = .{ .context = e, .build = build } };
    }

    fn build(context: *const anyopaque, b: *Builder) expression.Error!void {
        const e: *const ReplaceWithExpression = @ptrCast(@alignCast(context));
        if (e.placeholder.len == 0) return b.write("0=1");
        const start = b.len();
        try e.old.build(b);
        const middle = b.len();
        try e.new.build(b);
        const new = try b.arena.dupe(u8, b.sql.items[middle..]);
        const old = try b.arena.dupe(u8, b.sql.items[start..middle]);
        b.truncate(start);
        try b.write(try std.mem.replaceOwned(u8, b.arena, old, e.placeholder, new));
    }
};

test "replaceWithExpression" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var b: Builder = .{ .arena = arena.allocator() };
    var e: ReplaceWithExpression = .{ .placeholder = "@x", .old = .new("a = @x AND b = @x"), .new = .new("1+1") };
    try e.asExpression().build(&b);
    try std.testing.expectEqualStrings("a = 1+1 AND b = 1+1", b.sql.items);
}
