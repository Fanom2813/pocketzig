// Ported from: tools/search/token_functions.go
const std = @import("std");
const expression = @import("../../db/expression.zig");
const fexpr = @import("../fexpr.zig");
const ResolverResult = @import("simple_field_resolver.zig").ResolverResult;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Token = fexpr.Token;
const Diagnostic = fexpr.Diagnostic;
const Error = fexpr.Error;
const Param = expression.Param;
const fail = fexpr.fail;

/// Resolves one argument of a function.
pub const TokenResolver = struct {
    context: *anyopaque,
    resolve: *const fn (context: *anyopaque, token: Token, diagnostic: *Diagnostic) Error!ResolverResult,
};

pub const TokenFunction = *const fn (arena: Allocator, resolver: TokenResolver, args: []const Token, diagnostic: *Diagnostic) Error!ResolverResult;

pub const token_functions: std.StaticStringMap(TokenFunction) = .initComptime(.{
    .{ "geoDistance", geoDistance },
    .{ "strftime", strftime },
});

/// Resolves an argument and says which one failed.
fn argument(
    arena: Allocator,
    resolver: TokenResolver,
    token: Token,
    diagnostic: *Diagnostic,
    comptime what: []const u8,
    number: anytype,
) Error!ResolverResult {
    return resolver.resolve(resolver.context, token, diagnostic) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidQuery => fail(arena, diagnostic, what ++ ": {s}", number ++ .{diagnostic.message}),
    };
}

/// The Haversine distance in kilometres between (lonA, latA) and (lonB, latB).
fn geoDistance(arena: Allocator, resolver: TokenResolver, args: []const Token, diagnostic: *Diagnostic) Error!ResolverResult {
    if (args.len != 4) return fail(arena, diagnostic, "[geoDistance] expected 4 arguments, got {d}", .{args.len});
    var resolved: [4]ResolverResult = undefined;
    for (args, &resolved, 0..) |arg, *result, i| {
        if (arg.type != .identifier and arg.type != .number) {
            return fail(arena, diagnostic, "[geoDistance] argument {d} must be an identifier or number", .{i});
        }
        result.* = try argument(arena, resolver, arg, diagnostic, "[geoDistance] failed to resolve argument {d}", .{i});
    }
    const lon_a = resolved[0].identifier;
    const lat_a = resolved[1].identifier;
    const lon_b = resolved[2].identifier;
    const lat_b = resolved[3].identifier;
    return .{
        .null_fallback = .disabled,
        // The clamping is for rounding errors such as 1.0002 between identical points.
        .identifier = try std.mem.concat(arena, u8, &.{
            "(6371 * acos(min(1, max(-1, ",
            "cos(radians(",
            lat_a,
            ")) * cos(radians(",
            lat_b,
            ")) * cos(radians(",
            lon_b,
            ") - radians(",
            lon_a,
            ")) + sin(radians(",
            lat_a,
            ")) * sin(radians(",
            lat_b,
            "))))))",
        }),
        .params = try std.mem.concat(arena, Param, &.{ resolved[0].params, resolved[1].params, resolved[2].params, resolved[3].params }),
    };
}

/// SQLite's strftime, with NULL results treated like empty text. A multi valued time value keeps its
/// match of all rows.
fn strftime(arena: Allocator, resolver: TokenResolver, args: []const Token, diagnostic: *Diagnostic) Error!ResolverResult {
    if (args.len < 1) return fail(arena, diagnostic, "[strftime] expected at least 1 arguments, got {d}", .{args.len});
    if (args.len > 10) return fail(arena, diagnostic, "[strftime] too many arguments (max allowed 10, got {d})", .{args.len});

    if (args[0].type != .text) return fail(arena, diagnostic, "[strftime] expects the first argument to be a format string", .{});
    var format = try argument(arena, resolver, args[0], diagnostic, "[strftime] failed to resolve format argument", .{});
    if (args.len == 1) {
        format.null_fallback = .enforced;
        format.identifier = try std.mem.concat(arena, u8, &.{ "strftime(", format.identifier, ")" });
        return format;
    }

    switch (args[1].type) {
        .text, .identifier, .number => {},
        else => return fail(arena, diagnostic, "[strftime] expects the second argument to be of a valid time-value type", .{}),
    }
    const time_value = try argument(arena, resolver, args[1], diagnostic, "[strftime] failed to resolve time-value argument", .{});

    const resolved = try arena.alloc(ResolverResult, args.len);
    resolved[0] = format;
    resolved[1] = time_value;
    for (args[2..], resolved[2..], 0..) |arg, *result, i| {
        if (arg.type != .text) return fail(arena, diagnostic, "[strftime] invalid modifier argument {d} - can be only string", .{i});
        result.* = try argument(arena, resolver, arg, diagnostic, "[strftime] failed to resolve modifier argument {d}", .{i});
    }

    const identifiers = try arena.alloc(Bytes, args.len);
    var params: std.ArrayList(Param) = .empty;
    for (resolved, identifiers) |result, *identifier| {
        identifier.* = result.identifier;
        for (result.params) |p| try addUnique(arena, &params, p, diagnostic);
    }
    var result: ResolverResult = .{
        .null_fallback = .enforced,
        .identifier = try call(arena, identifiers),
        .params = params.items,
    };
    if (time_value.multi_match) |multi_match| {
        identifiers[1] = multi_match.value_identifier;
        multi_match.value_identifier = try call(arena, identifiers);
        result.multi_match = multi_match;
        for (params.items) |p| {
            if (multi_match.params.get(p.name)) |found| {
                if (!sameValue(found, p.value)) return conflict(arena, diagnostic, p.name);
            }
            try multi_match.params.put(arena, p.name, p.value);
        }
    }
    return result;
}

fn call(arena: Allocator, identifiers: []const Bytes) Allocator.Error!Bytes {
    return std.mem.concat(arena, u8, &.{ "strftime(", try std.mem.join(arena, ",", identifiers), ")" });
}

fn sameValue(a: @import("../../db/value.zig").Value, b: @TypeOf(a)) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .boolean => |x| x == b.boolean,
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .text => |x| std.mem.eql(u8, x, b.text),
        .blob => |x| std.mem.eql(u8, x, b.blob),
    };
}

fn conflict(arena: Allocator, diagnostic: *Diagnostic, name: Bytes) Error {
    return fail(arena, diagnostic, "conflicting param key {s}", .{name});
}

fn addUnique(arena: Allocator, params: *std.ArrayList(Param), new: Param, diagnostic: *Diagnostic) Error!void {
    for (params.items) |p| {
        if (!std.mem.eql(u8, p.name, new.name)) continue;
        if (!sameValue(p.value, new.value)) return conflict(arena, diagnostic, new.name);
        return;
    }
    try params.append(arena, new);
}

const testing = std.testing;
const sqlite = @import("../../db/sqlite.zig");
const query = @import("../../db/query.zig");
const query_run = @import("../../db/query_run.zig");

/// Makes a placeholder for the literal of each token, or fails.
const Literals = struct {
    arena: Allocator,
    count: usize = 0,
    broken: bool = false,

    fn resolver(l: *Literals) TokenResolver {
        return .{ .context = l, .resolve = resolve };
    }

    fn resolve(context: *anyopaque, token: Token, diagnostic: *Diagnostic) Error!ResolverResult {
        const l: *Literals = @ptrCast(@alignCast(context));
        if (l.broken) return fail(l.arena, diagnostic, "test", .{});
        l.count += 1;
        const name = try std.fmt.allocPrint(l.arena, "t{d}", .{l.count});
        return .{
            .identifier = try std.fmt.allocPrint(l.arena, "{{:{s}}}", .{name}),
            .params = try l.arena.dupe(Param, &.{expression.param(name, token.literal)}),
        };
    }
};

/// The identifier with the values in place of the placeholders.
fn resolvedText(arena: Allocator, result: ResolverResult) !Bytes {
    var q = query.raw(result.identifier);
    try q.bind(arena, result.params);
    const logged = try q.logSql(arena);
    return std.mem.replaceOwned(u8, arena, logged, "'", "");
}

fn tokens(comptime types: []const fexpr.TokenType) [types.len]Token {
    var result: [types.len]Token = undefined;
    const literals = [_]Bytes{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11" };
    for (types, &result, literals[0..types.len]) |token_type, *token, literal| {
        token.* = .{ .type = token_type, .literal = literal };
    }
    return result;
}

const Scenario = struct {
    args: []const Token,
    broken: bool = false,
    /// The resolved identifier; null expects an error.
    expected: ?Bytes = null,
    params: usize = 0,
    null_fallback: @FieldType(ResolverResult, "null_fallback") = .enforced,
};

fn runScenarios(function: TokenFunction, scenarios: []const Scenario) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: Diagnostic = .{};
    for (scenarios, 0..) |s, i| {
        errdefer std.debug.print("scenario {d}\n", .{i});
        var literals: Literals = .{ .arena = a, .broken = s.broken };
        const got = function(a, literals.resolver(), s.args, &diagnostic);
        const expected = s.expected orelse {
            try testing.expectError(error.InvalidQuery, got);
            continue;
        };
        const result = try got;
        try testing.expectEqualStrings(expected, try resolvedText(a, result));
        try testing.expectEqual(s.params, result.params.len);
        try testing.expectEqual(s.null_fallback, result.null_fallback);
        try testing.expect(result.after_build == null and result.multi_match == null);
    }
}

test "TokenFunctionsGeoDistance" {
    const n = tokens(&.{ .number, .number, .number, .number, .number });
    const distance = "(6371 * acos(min(1, max(-1, cos(radians(2)) * cos(radians(4)) * cos(radians(3) - radians(1)) + sin(radians(2)) * sin(radians(4))))))";
    const mixed = [_]Token{ .{ .type = .identifier, .literal = "null" }, n[1], .{ .type = .identifier, .literal = "false" }, n[3] };
    try runScenarios(token_functions.get("geoDistance").?, &.{
        .{ .args = &.{} },
        .{ .args = n[0..3] },
        .{ .args = &n },
        .{ .args = &(tokens(&.{.function}) ++ n[1..4].*) },
        .{ .args = &(tokens(&.{.text}) ++ n[1..4].*) },
        .{ .args = n[0..4], .broken = true },
        .{ .args = n[0..4], .expected = distance, .params = 4, .null_fallback = .disabled },
        .{
            .args = &mixed,
            .expected = "(6371 * acos(min(1, max(-1, cos(radians(2)) * cos(radians(4)) * cos(radians(false) - radians(null)) + sin(radians(2)) * sin(radians(4))))))",
            .params = 4,
            .null_fallback = .disabled,
        },
    });
}

test "TokenFunctionsStrftime" {
    const t = tokens(&.{ .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text });
    try runScenarios(token_functions.get("strftime").?, &.{
        .{ .args = &.{} },
        // format arg
        .{ .args = &tokens(&.{.function}) },
        .{ .args = &tokens(&.{.whitespace}) },
        .{ .args = &tokens(&.{.number}) },
        .{ .args = &tokens(&.{.identifier}) },
        .{ .args = t[0..1], .expected = "strftime(1)", .params = 1 },
        // format and time value
        .{ .args = &tokens(&.{ .text, .function }) },
        .{ .args = &tokens(&.{ .text, .whitespace }) },
        .{ .args = &tokens(&.{ .text, .number }), .expected = "strftime(1,2)", .params = 2 },
        .{ .args = &tokens(&.{ .text, .identifier }), .expected = "strftime(1,2)", .params = 2 },
        .{ .args = t[0..2], .expected = "strftime(1,2)", .params = 2 },
        // modifiers
        .{ .args = &tokens(&.{ .text, .text, .text, .function }) },
        .{ .args = &tokens(&.{ .text, .text, .text, .whitespace }) },
        .{ .args = &tokens(&.{ .text, .text, .text, .number }) },
        .{ .args = &tokens(&.{ .text, .text, .text, .identifier }) },
        .{ .args = t[0..4], .expected = "strftime(1,2,3,4)", .params = 4 },
        // limits
        .{ .args = t[0..10], .expected = "strftime(1,2,3,4,5,6,7,8,9,10)", .params = 10 },
        .{ .args = &t },
        .{ .args = t[0..3], .broken = true },
    });
}

/// The only value of `SELECT identifier` on a real database.
fn select(comptime T: type, arena: Allocator, result: ResolverResult) !T {
    const connection = try sqlite.Connection.open(testing.allocator, testing.io, ":memory:", .{});
    defer connection.close();
    var q = query.raw(try std.mem.concat(arena, u8, &.{ "SELECT ", result.identifier }));
    try q.bind(arena, result.params);
    return query_run.one(T, arena, connection, q);
}

test "TokenFunctionsGeoDistanceExec" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: Diagnostic = .{};
    const scenarios = [_]struct { [4]Bytes, Bytes }{
        .{ .{ "23.23033854945808", "42.713146090563384", "23.44920680886216", "42.7078484153991" }, "17.89" },
        .{ .{ "0", "8", "0", "8" }, "0.00" },
        .{ .{ "0", "45", "0", "45" }, "0.00" },
    };
    for (scenarios) |s| {
        var literals: Literals = .{ .arena = a };
        var args: [4]Token = undefined;
        for (s[0], &args) |literal, *arg| arg.* = .{ .type = .number, .literal = literal };
        const distance = try select(f64, a, try geoDistance(a, literals.resolver(), &args, &diagnostic));
        try testing.expectEqualStrings(s[1], try std.fmt.allocPrint(a, "{d:.2}", .{distance}));
    }
}

test "TokenFunctionsStrftimeExec" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: Diagnostic = .{};
    var literals: Literals = .{ .arena = a };
    const args = [_]Token{
        .{ .type = .text, .literal = "%Y-%m" },
        .{ .type = .text, .literal = "2026-01-02 01:02:03.456Z" },
        .{ .type = .text, .literal = "+1 years" },
        .{ .type = .text, .literal = "+5 months" },
    };
    const result = try strftime(a, literals.resolver(), &args, &diagnostic);
    try testing.expectEqualStrings("2027-06", try select([]const u8, a, result));
}
