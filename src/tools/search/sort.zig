// Ported from: tools/search/sort.go
const std = @import("std");
const fexpr = @import("../fexpr.zig");
const text = @import("../text.zig");
const resolvers = @import("simple_field_resolver.zig");
const FieldResolver = resolvers.FieldResolver;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const random_sort_key = "@random";
pub const rowid_sort_key = "@rowid";

pub const sort_asc = "ASC";
pub const sort_desc = "DESC";

pub const SortField = struct {
    name: Bytes,
    direction: Bytes,

    /// The ORDER BY expression, for example "[[title]] DESC".
    pub fn buildExpr(s: SortField, arena: Allocator, resolver: FieldResolver, diagnostic: *fexpr.Diagnostic) fexpr.Error!Bytes {
        if (std.mem.eql(u8, s.name, random_sort_key)) return "RANDOM()";
        if (std.mem.eql(u8, s.name, rowid_sort_key)) return std.fmt.allocPrint(arena, "[[_rowid_]] {s}", .{s.direction});

        // Only columns can be sorted by, not values or missing fields.
        const result: ?resolvers.ResolverResult = resolver.resolve(resolver.context, arena, s.name, diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidQuery => null,
        };
        if (result) |r| {
            if (r.params.len == 0 and r.identifier.len > 0 and !std.ascii.eqlIgnoreCase(r.identifier, "null")) {
                return std.fmt.allocPrint(arena, "{s} {s}", .{ r.identifier, s.direction });
            }
        }
        return fexpr.fail(arena, diagnostic, "invalid sort field {s}", .{try fexpr.quote(arena, s.name)});
    }
};

/// "-name,+created" as fields. The names borrow `str`.
pub fn parseSortFromString(arena: Allocator, str: Bytes) Allocator.Error![]SortField {
    var fields: std.ArrayList(SortField) = .empty;
    var parts = std.mem.splitScalar(u8, str, ',');
    while (parts.next()) |part| {
        const field = text.trim(part);
        const descending = std.mem.startsWith(u8, field, "-");
        const signed = descending or std.mem.startsWith(u8, field, "+");
        try fields.append(arena, .{
            .name = field[@intFromBool(signed)..],
            .direction = if (descending) sort_desc else sort_asc,
        });
    }
    return fields.items;
}

const testing = std.testing;

test "SortFieldBuildExpr" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var simple: resolvers.SimpleFieldResolver = .{ .allowed_fields = &.{ "test1", "test2", "test3", "test4.sub" } };
    const scenarios = [_]struct { SortField, ?Bytes }{
        .{ .{ .name = "", .direction = sort_desc }, null },
        .{ .{ .name = "unknown", .direction = sort_asc }, null },
        .{ .{ .name = "'test'", .direction = sort_asc }, null },
        .{ .{ .name = "null", .direction = sort_asc }, null },
        .{ .{ .name = "test1", .direction = sort_asc }, "[[test1]] ASC" },
        .{ .{ .name = "test1", .direction = sort_desc }, "[[test1]] DESC" },
        .{ .{ .name = "@random", .direction = sort_desc }, "RANDOM()" },
        .{ .{ .name = "@rowid", .direction = sort_desc }, "[[_rowid_]] DESC" },
    };
    var diagnostic: fexpr.Diagnostic = .{};
    for (scenarios) |s| {
        errdefer std.debug.print("field: {s}\n", .{s[0].name});
        const got = s[0].buildExpr(a, simple.fieldResolver(), &diagnostic);
        if (s[1]) |expected| {
            try testing.expectEqualStrings(expected, try got);
        } else try testing.expectError(error.InvalidQuery, got);
    }
    try testing.expectEqualStrings("invalid sort field \"null\"", blk: {
        _ = (SortField{ .name = "null", .direction = sort_asc }).buildExpr(a, simple.fieldResolver(), &diagnostic) catch {};
        break :blk diagnostic.message;
    });
}

test "ParseSortFromString" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const scenarios = [_]struct { Bytes, []const SortField }{
        .{ "", &.{.{ .name = "", .direction = "ASC" }} },
        .{ "test", &.{.{ .name = "test", .direction = "ASC" }} },
        .{ "+test", &.{.{ .name = "test", .direction = "ASC" }} },
        .{ "-test", &.{.{ .name = "test", .direction = "DESC" }} },
        .{ "test1,-test2,+test3", &.{ .{ .name = "test1", .direction = "ASC" }, .{ .name = "test2", .direction = "DESC" }, .{ .name = "test3", .direction = "ASC" } } },
        .{ "@random,-test", &.{ .{ .name = "@random", .direction = "ASC" }, .{ .name = "test", .direction = "DESC" } } },
        .{ "-@rowid,-test", &.{ .{ .name = "@rowid", .direction = "DESC" }, .{ .name = "test", .direction = "DESC" } } },
    };
    for (scenarios) |s| {
        const got = try parseSortFromString(arena.allocator(), s[0]);
        try testing.expectEqual(s[1].len, got.len);
        for (s[1], got) |expected, field| {
            try testing.expectEqualStrings(expected.name, field.name);
            try testing.expectEqualStrings(expected.direction, field.direction);
        }
    }
}
