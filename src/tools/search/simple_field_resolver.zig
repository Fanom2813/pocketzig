// Ported from: tools/search/simple_field_resolver.go
//! What a field name resolves to, and the resolver that only allows the listed fields.
const std = @import("std");
const expression = @import("../../db/expression.zig");
const query = @import("../../db/query.zig");
const fexpr = @import("../fexpr.zig");
const inflector = @import("../inflector.zig");
const list = @import("../list.zig");
const MultiMatchSubquery = @import("multi_match_subquery.zig").MultiMatchSubquery;
const atoi = @import("provider.zig").atoi;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Diagnostic = fexpr.Diagnostic;
const Error = fexpr.Error;

/// How NULL and empty values of an operand compare.
pub const NullFallback = enum { auto, disabled, enforced };

/// Replaces the expression of a comparison after both of its sides were combined.
const no_context: u8 = 0;
pub const AfterBuild = struct {
    /// For an `apply` that needs none, any valid address.
    context: *const anyopaque = &no_context,
    apply: *const fn (context: *const anyopaque, arena: Allocator, built: expression.Expression) Allocator.Error!expression.Expression,
};

pub const ResolverResult = struct {
    /// The SQL identifier or placeholder of the operand.
    identifier: Bytes,
    null_fallback: NullFallback = .auto,
    /// The values of the placeholders, each name once.
    params: []const expression.Param = &.{},
    /// Makes the comparison hold for all rows of a multi valued relation.
    multi_match: ?*MultiMatchSubquery = null,
    after_build: ?AfterBuild = null,
};

/// The fields that a filter or a sort may use. Core implements it for records, tools can not know them,
/// so it is a pair of functions and not a comptime parameter: one indirect call for each identifier is
/// nothing next to the query, and the filter builder is compiled once.
pub const FieldResolver = struct {
    context: *anyopaque,
    /// What it returns lives in the arena. Fails with the reason in the diagnostic.
    resolve: *const fn (context: *anyopaque, arena: Allocator, field: Bytes, diagnostic: *Diagnostic) Error!ResolverResult,
    /// Adds the joins of the resolved fields, after all filters and sorts were built.
    update_query: *const fn (context: *anyopaque, arena: Allocator, select: *query.Select, diagnostic: *Diagnostic) Error!void,
};

/// Without allowed fields nothing is allowed. A field between `^` and `$` is a pattern.
pub const SimpleFieldResolver = struct {
    allowed_fields: []const Bytes,

    pub fn fieldResolver(r: *SimpleFieldResolver) FieldResolver {
        return .{ .context = r, .resolve = resolveErased, .update_query = updateQuery };
    }

    fn updateQuery(_: *anyopaque, _: Allocator, _: *query.Select, _: *Diagnostic) Error!void {}

    fn resolveErased(context: *anyopaque, arena: Allocator, field: Bytes, diagnostic: *Diagnostic) Error!ResolverResult {
        const r: *SimpleFieldResolver = @ptrCast(@alignCast(context));
        return r.resolve(arena, field, diagnostic);
    }

    pub fn resolve(r: SimpleFieldResolver, arena: Allocator, field: Bytes, diagnostic: *Diagnostic) Error!ResolverResult {
        // A pattern that does not compile matches nothing; only memory can run out.
        const allowed = list.matches(arena, field, r.allowed_fields) catch return error.OutOfMemory;
        if (!allowed) return fexpr.fail(arena, diagnostic, "failed to resolve field {s}", .{try fexpr.quote(arena, field)});

        var parts = std.mem.splitScalar(u8, field, '.');
        const column = try inflector.columnify(arena, parts.first());
        if (parts.peek() == null) return .{ .identifier = try std.mem.concat(arena, u8, &.{ "[[", column, "]]" }) };

        var path: std.ArrayList(u8) = .empty;
        try path.append(arena, '$');
        while (parts.next()) |part| {
            const clean = try inflector.columnify(arena, part);
            if (atoi(part)) |_| {
                try path.print(arena, "[{s}]", .{clean});
            } else |_| try path.print(arena, ".{s}", .{clean});
        }
        return .{
            .null_fallback = .disabled,
            .identifier = try std.fmt.allocPrint(arena, "JSON_EXTRACT([[{s}]], '{s}')", .{ column, path.items }),
        };
    }
};

const testing = std.testing;

test "SimpleFieldResolverUpdateQuery" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var simple: SimpleFieldResolver = .{ .allowed_fields = &.{"test"} };
    const resolver = simple.fieldResolver();
    var diagnostic: Diagnostic = .{};
    for ([_]Bytes{ "", "unknown", "test" }) |field| {
        var select: query.Select = .{ .columns = &.{"id"}, .from = &.{"test"} };
        _ = resolver.resolve(resolver.context, a, field, &diagnostic) catch {};
        try resolver.update_query(resolver.context, a, &select, &diagnostic);
        try testing.expectEqualStrings("SELECT `id` FROM `test`", (try select.build(a)).sql);
    }
}

test "SimpleFieldResolverResolve" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r: SimpleFieldResolver = .{ .allowed_fields = &.{ "test", "^test_regex\\d+$", "Test columnify!", "data.test" } };
    const scenarios = [_]struct { Bytes, ?Bytes }{
        .{ "", null },
        .{ " ", null },
        .{ "unknown", null },
        .{ "test", "[[test]]" },
        .{ "test.sub", null },
        .{ "test_regex", null },
        .{ "test_regex1", "[[test_regex1]]" },
        .{ "Test columnify!", "[[Testcolumnify]]" },
        .{ "data.test", "JSON_EXTRACT([[data]], '$.test')" },
    };
    var diagnostic: Diagnostic = .{};
    for (scenarios) |s| {
        errdefer std.debug.print("field: {s}\n", .{s[0]});
        if (s[1]) |expected| {
            const result = try r.resolve(a, s[0], &diagnostic);
            try testing.expectEqualStrings(expected, result.identifier);
            try testing.expectEqual(0, result.params.len);
        } else try testing.expectError(error.InvalidQuery, r.resolve(a, s[0], &diagnostic));
    }
}
