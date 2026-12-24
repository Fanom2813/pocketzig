// Ported from: tools/search/filter.go
//! A filter as a WHERE expression. Go caches up to 500 parsed filters in a store that all requests share;
//! there is none here: a filter has at most 3500 bytes, and a shared cache would need a lock and copies.
const std = @import("std");
const expression = @import("../../db/expression.zig");
const Value = @import("../../db/value.zig").Value;
const fexpr = @import("../fexpr.zig");
const json = @import("../json.zig");
const DateTime = @import("../types/DateTime.zig");
const Macro = @import("identifier_macros.zig").Macro;
const resolvers = @import("simple_field_resolver.zig");
const token_functions = @import("token_functions.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Builder = expression.Builder;
const Expression = expression.Expression;
const Param = expression.Param;
const ResolverResult = resolvers.ResolverResult;
const FieldResolver = resolvers.FieldResolver;
const Diagnostic = fexpr.Diagnostic;
const Error = fexpr.Error;
const SignOp = fexpr.SignOp;
const Token = fexpr.Token;
const fail = fexpr.fail;

pub const default_filter_expr_limit = 200;

/// The placeholder names and table aliases of one statement. Go draws random ones; a counter keeps them
/// distinct too and gives the same SQL text every time, so the prepared statement is found again. Use one
/// for everything that ends up in the same statement.
pub const Names = struct {
    count: u32 = 0,

    pub fn next(n: *Names, arena: Allocator, prefix: Bytes) Allocator.Error!Bytes {
        n.count += 1;
        return std.fmt.allocPrint(arena, "{s}{d}", .{ prefix, n.count });
    }
};

/// The value for a `{:name}` in the filter text.
pub const Replacement = struct { name: Bytes, value: json.Value };

pub const Options = struct {
    arena: Allocator,
    resolver: FieldResolver,
    names: *Names,
    /// The time of the macros such as @now.
    now: DateTime,
    diagnostic: *Diagnostic,
    max_expressions: i64 = default_filter_expr_limit,
    replacements: []const Replacement = &.{},
};

/// Parses `filter` and resolves its operands. The expression borrows the filter, the arena and what the
/// resolver gives.
pub fn buildExpr(filter: Bytes, options: Options) Error!Expression {
    const raw = try replacePlaceholders(filter, options);
    const groups = try fexpr.parse(options.arena, raw, options.diagnostic);
    var builder: FilterBuilder = .{ .options = options, .left_over = options.max_expressions };
    return builder.build(groups);
}

fn replacePlaceholders(filter: Bytes, options: Options) Error!Bytes {
    if (options.replacements.len == 0) return filter;
    const arena = options.arena;
    const texts = try arena.alloc(Bytes, options.replacements.len);
    for (options.replacements, texts) |r, *text| text.* = try replacementText(r, options);

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < filter.len) {
        if (std.mem.startsWith(u8, filter[i..], "{:")) {
            for (options.replacements, texts) |r, text| {
                const end = i + 2 + r.name.len;
                if (end < filter.len and filter[end] == '}' and std.mem.eql(u8, filter[i + 2 .. end], r.name)) {
                    try out.appendSlice(arena, text);
                    i = end + 1;
                    continue :outer;
                }
            }
        }
        try out.append(arena, filter[i]);
        i += 1;
    }
    return out.items;
}

/// Numbers and bools as they are, null, and everything else as a quoted text.
fn replacementText(r: Replacement, options: Options) Error!Bytes {
    const arena = options.arena;
    return switch (r.value) {
        .null => "null",
        .bool => |x| if (x) "true" else "false",
        .integer => |x| std.fmt.allocPrint(arena, "{d}", .{x}),
        .float => |x| if (std.math.isNan(x))
            "NaN"
        else if (std.math.isInf(x))
            if (x > 0) "+Inf" else "-Inf"
        else
            std.fmt.allocPrint(arena, "{d}", .{x}),
        .string => |x| fexpr.quote(arena, x),
        .array, .object => {
            var out: std.Io.Writer.Allocating = .init(arena);
            r.value.writeOrdered(arena, &out.writer, true) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                else => return fail(arena, options.diagnostic, "failed to serialize param {s}: {s}", .{
                    try fexpr.quote(arena, r.name), @errorName(err),
                }),
            };
            return fexpr.quote(arena, out.written());
        },
    };
}

const FilterBuilder = struct {
    options: Options,
    left_over: i64,

    fn build(f: *FilterBuilder, groups: []const fexpr.ExprGroup) Error!Expression {
        const arena = f.options.arena;
        if (groups.len == 0) return fail(arena, f.options.diagnostic, "empty filter expression", .{});
        var parts: std.ArrayList(Expression) = .empty;
        for (groups) |group| {
            const built = switch (group.item) {
                .expr => |e| blk: {
                    if (f.left_over <= 0) return fail(arena, f.options.diagnostic, "max filter expressions limit reached", .{});
                    f.left_over -= 1;
                    break :blk try f.comparison(e);
                },
                .group => |inner| try f.build(inner),
            };
            if (parts.items.len > 0) try parts.append(arena, .new(if (group.join == .@"||") "OR" else "AND"));
            try parts.append(arena, built);
        }
        const context = try arena.create([]const Expression);
        context.* = parts.items;
        return .{ .custom = .{ .context = @ptrCast(context), .build = buildConcat } };
    }

    fn comparison(f: *FilterBuilder, e: fexpr.Expr) Error!Expression {
        const left = try f.operand(e.left, "left");
        const right = try f.operand(e.right, "right");
        return f.combine(left, e.op, right);
    }

    fn operand(f: *FilterBuilder, token: Token, side: Bytes) Error!ResolverResult {
        const o = f.options;
        o.diagnostic.message = "<nil>";
        const result: ResolverResult = f.resolveToken(token) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidQuery => .{ .identifier = "" },
        };
        if (result.identifier.len == 0) {
            return fail(o.arena, o.diagnostic, "invalid {s} operand {s} - {s}", .{
                side, try fexpr.quote(o.arena, token.literal), o.diagnostic.message,
            });
        }
        // Without this a later failure of SQLite would show "<nil>" as its reason.
        o.diagnostic.message = "";
        return result;
    }

    fn placeholder(f: *FilterBuilder, value: Value) Error!ResolverResult {
        const arena = f.options.arena;
        const name = try f.options.names.next(arena, "t");
        return .{
            .identifier = try std.fmt.allocPrint(arena, "{{:{s}}}", .{name}),
            .params = try arena.dupe(Param, &.{.{ .name = name, .value = value }}),
        };
    }

    fn resolveErased(context: *anyopaque, token: Token, diagnostic: *Diagnostic) Error!ResolverResult {
        const f: *FilterBuilder = @ptrCast(@alignCast(context));
        std.debug.assert(diagnostic == f.options.diagnostic);
        return f.resolveToken(token);
    }

    fn resolveToken(f: *FilterBuilder, token: Token) Error!ResolverResult {
        const o = f.options;
        switch (token.type) {
            .identifier => {
                if (std.meta.stringToEnum(Macro, token.literal)) |macro| {
                    return f.placeholder(try macro.value(o.arena, o.now));
                }
                const result: ResolverResult = o.resolver.resolve(o.resolver.context, o.arena, token.literal, o.diagnostic) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidQuery => .{ .identifier = "" },
                };
                if (result.identifier.len > 0) return result;
                // A missing field with the name of a literal is the literal.
                for ([_][2]Bytes{ .{ "null", "NULL" }, .{ "true", "1" }, .{ "false", "0" } }) |literal| {
                    if (std.ascii.eqlIgnoreCase(literal[0], token.literal)) return .{ .identifier = literal[1] };
                }
                return error.InvalidQuery;
            },
            .text => return f.placeholder(.{ .text = token.literal }),
            .number => {
                const number = std.fmt.parseFloat(f64, token.literal) catch 0;
                // Go's cast gives 0 for a number out of range.
                return f.placeholder(.{ .float = if (std.math.isFinite(number)) number else 0 });
            },
            .function => {
                const function = token_functions.token_functions.get(token.literal) orelse
                    return fail(o.arena, o.diagnostic, "unknown function {s}", .{try fexpr.quote(o.arena, token.literal)});
                return function(o.arena, .{ .context = f, .resolve = resolveErased }, token.meta, o.diagnostic);
            },
            else => return fail(o.arena, o.diagnostic, "unsupported token type {s}", .{try fexpr.quote(o.arena, @tagName(token.type))}),
        }
    }

    /// The comparison of two operands, with the match of all rows of multi valued ones.
    fn combine(f: *FilterBuilder, left: ResolverResult, op: SignOp, right: ResolverResult) Error!Expression {
        const arena = f.options.arena;
        var result = try compare(arena, left, op, right) orelse
            return fail(arena, f.options.diagnostic, "unknown expression operator {s}", .{try fexpr.quote(arena, @tagName(op))});

        if (!op.isAny() and (left.multi_match != null or right.multi_match != null)) {
            const all_rows: Expression = if (left.multi_match != null and right.multi_match != null)
                try f.manyVsMany(left, op, right)
            else if (left.multi_match != null)
                try f.manyVsOne(left, op, right, false)
            else
                try f.manyVsOne(right, op, left, true);
            const both = try arena.dupe(?Expression, &.{ result, all_rows });
            result = .{ .enclose = try box(arena, .{ .all = both }) };
        }
        if (left.after_build) |after| result = try after.apply(after.context, arena, result);
        if (right.after_build) |after| result = try after.apply(after.context, arena, result);
        return result;
    }

    /// NOT EXISTS over the pairs of values of both sides that do not compare.
    fn manyVsMany(f: *FilterBuilder, left: ResolverResult, op: SignOp, right: ResolverResult) Error!Expression {
        const arena = f.options.arena;
        const left_alias = try f.options.names.next(arena, "__ml");
        const right_alias = try f.options.names.next(arena, "__mr");
        const where = try f.combine(.{
            .null_fallback = left.null_fallback,
            .identifier = try multiMatchValue(arena, left_alias),
        }, op, .{
            .null_fallback = right.null_fallback,
            .identifier = try multiMatchValue(arena, right_alias),
            // For NOT EXISTS. Once is enough, on either side.
            .after_build = .{ .apply = negate },
        });
        // combine passes only sides that have their multi_match.
        const context = try arena.create(ManyVsMany);
        context.* = .{
            .left = left.multi_match.?.asExpression(),
            .left_alias = left_alias,
            .right = right.multi_match.?.asExpression(),
            .right_alias = right_alias,
            .where = where,
        };
        return .{ .custom = .{ .context = context, .build = ManyVsMany.build } };
    }

    /// NOT EXISTS over the values of `many` that do not compare with `other`. `inverse` swaps the sides.
    fn manyVsOne(f: *FilterBuilder, many: ResolverResult, op: SignOp, other: ResolverResult, inverse: bool) Error!Expression {
        const arena = f.options.arena;
        const alias = try f.options.names.next(arena, "__sm");
        const value: ResolverResult = .{
            .null_fallback = many.null_fallback,
            .identifier = try multiMatchValue(arena, alias),
            .after_build = .{ .apply = negate },
        };
        const operand_of_other: ResolverResult = .{ .identifier = other.identifier, .params = other.params };
        const where = if (inverse)
            try f.combine(operand_of_other, op, value)
        else
            try f.combine(value, op, operand_of_other);
        // `many` is the side that has its multi_match.
        const context = try arena.create(ManyVsOne);
        context.* = .{ .subquery = many.multi_match.?.asExpression(), .alias = alias, .where = where };
        return .{ .custom = .{ .context = context, .build = ManyVsOne.build } };
    }
};

fn box(arena: Allocator, e: Expression) Allocator.Error!*const Expression {
    const result = try arena.create(Expression);
    result.* = e;
    return result;
}

fn negate(_: *const anyopaque, arena: Allocator, e: Expression) Allocator.Error!Expression {
    return .{ .not = try box(arena, e) };
}

fn multiMatchValue(arena: Allocator, alias: Bytes) Allocator.Error!Bytes {
    return std.mem.concat(arena, u8, &.{ "[[", alias, ".multiMatchValue]]" });
}

/// The parts with a space between them, in parentheses unless it is a single one without AND or OR.
fn buildConcat(context: *const anyopaque, b: *Builder) expression.Error!void {
    const parts: *const []const Expression = @ptrCast(@alignCast(context));
    const start = b.len();
    try b.write("(");
    var count: usize = 0;
    for (parts.*) |part| {
        const before = b.len();
        if (count > 0) try b.write(" ");
        const part_start = b.len();
        try part.build(b);
        if (b.len() == part_start) b.truncate(before) else count += 1;
    }
    const inner = b.sql.items[start + 1 ..];
    if (count == 1 and std.ascii.findIgnoreCase(inner, " and ") == null and std.ascii.findIgnoreCase(inner, " or ") == null) {
        _ = b.sql.orderedRemove(start);
    } else try b.write(")");
}

const ManyVsMany = struct {
    left: Expression,
    left_alias: Bytes,
    right: Expression,
    right_alias: Bytes,
    where: Expression,

    fn build(context: *const anyopaque, b: *Builder) expression.Error!void {
        const m: *const ManyVsMany = @ptrCast(@alignCast(context));
        try b.write("NOT EXISTS (SELECT 1 FROM (");
        try m.left.build(b);
        try b.write(") {{");
        try b.write(m.left_alias);
        try b.write("}} LEFT JOIN (");
        try m.right.build(b);
        try b.write(") {{");
        try b.write(m.right_alias);
        try b.write("}} WHERE ");
        try m.where.build(b);
        try b.write(")");
    }
};

const ManyVsOne = struct {
    subquery: Expression,
    alias: Bytes,
    where: Expression,

    fn build(context: *const anyopaque, b: *Builder) expression.Error!void {
        const m: *const ManyVsOne = @ptrCast(@alignCast(context));
        try b.write("NOT EXISTS (SELECT 1 FROM (");
        try m.subquery.build(b);
        try b.write(") {{");
        try b.write(m.alias);
        try b.write("}} WHERE ");
        try m.where.build(b);
        try b.write(")");
    }
};

/// `=` and `!=` with as little COALESCE as possible: `a = '' OR a IS NULL` can seek an index,
/// `COALESCE(a, '') = ''` scans the table.
fn equalSql(arena: Allocator, equal: bool, left: ResolverResult, right: ResolverResult) Allocator.Error!Bytes {
    // IS NOT, because `'x' != column` is NULL and not true for a NULL column.
    const equal_op: Bytes = if (equal) "=" else "IS NOT";
    const concat_op: Bytes = if (equal) "OR" else "AND";
    const null_check: Bytes = if (equal) "IS NULL" else "IS NOT NULL";
    const l = left.identifier;
    const r = right.identifier;

    if (left.null_fallback == .disabled or right.null_fallback == .disabled) {
        return std.fmt.allocPrint(arena, "{s} {s} {s}", .{ l, if (equal) "IS" else "IS NOT", r });
    }
    const left_empty = isEmptyIdentifier(l) or
        (left.null_fallback == .auto and left.params.len == 1 and hasEmptyParam(left));
    const right_empty = isEmptyIdentifier(r) or
        (right.null_fallback == .auto and right.params.len == 1 and hasEmptyParam(right));

    if (left_empty and right_empty) return std.fmt.allocPrint(arena, "'' {s} ''", .{equal_op});
    if (isKnownNonEmpty(left) or isKnownNonEmpty(right)) {
        return std.fmt.allocPrint(arena, "{s} {s} {s}", .{ if (left_empty) "''" else l, equal_op, if (right_empty) "''" else r });
    }
    if (left_empty) return std.fmt.allocPrint(arena, "('' {s} {s} {s} {s} {s})", .{ equal_op, r, concat_op, r, null_check });
    if (right_empty) return std.fmt.allocPrint(arena, "({s} {s} '' {s} {s} {s})", .{ l, equal_op, concat_op, l, null_check });
    return std.fmt.allocPrint(arena, "COALESCE({s}, '') {s} COALESCE({s}, '')", .{ l, equal_op, r });
}

/// The plain comparison, or null for an operator that does not exist.
fn compare(arena: Allocator, left: ResolverResult, op: SignOp, right: ResolverResult) Allocator.Error!?Expression {
    const l = left.identifier;
    const r = right.identifier;
    var right_params = right.params;
    const sql: Bytes = switch (op) {
        .none => return null,
        .@"=", .@"?=" => try equalSql(arena, true, left, right),
        .@"!=", .@"?!=" => try equalSql(arena, false, left, right),
        .@"~", .@"?~", .@"!~", .@"?!~" => blk: {
            const like: Bytes = if (op == .@"~" or op == .@"?~") "LIKE" else "NOT LIKE";
            // A column on the right is wrapped in "%" here, a value in its parameter.
            if (right.params.len == 0) {
                break :blk try std.fmt.allocPrint(arena, "{s} {s} ('%' || {s} || '%') ESCAPE '\\'", .{ l, like, r });
            }
            right_params = try wrapLikeParams(arena, right.params);
            break :blk try std.fmt.allocPrint(arena, "{s} {s} {s} ESCAPE '\\'", .{ l, like, r });
        },
        .@"<", .@"?<" => try std.fmt.allocPrint(arena, "{s} < {s}", .{ l, r }),
        .@"<=", .@"?<=" => try std.fmt.allocPrint(arena, "{s} <= {s}", .{ l, r }),
        .@">", .@"?>" => try std.fmt.allocPrint(arena, "{s} > {s}", .{ l, r }),
        .@">=", .@"?>=" => try std.fmt.allocPrint(arena, "{s} >= {s}", .{ l, r }),
    };
    return .{ .raw = .{ .sql = sql, .params = try std.mem.concat(arena, Param, &.{ left.params, right_params }) } };
}

fn hasEmptyParam(result: ResolverResult) bool {
    for (result.params) |p| {
        if (p.value == .null or (p.value == .text and p.value.text.len == 0)) return true;
    }
    return false;
}

fn isKnownNonEmpty(result: ResolverResult) bool {
    if (result.null_fallback == .enforced) return false;
    for ([_]Bytes{ "1", "0", "false", "true" }) |literal| {
        if (std.ascii.eqlIgnoreCase(result.identifier, literal)) return true;
    }
    return result.params.len > 0 and !hasEmptyParam(result) and !isEmptyIdentifier(result.identifier);
}

fn isEmptyIdentifier(identifier: Bytes) bool {
    for ([_]Bytes{ "", "null", "''", "\"\"", "``" }) |empty| {
        if (std.ascii.eqlIgnoreCase(identifier, empty)) return true;
    }
    return false;
}

/// Wraps each value in "%" and escapes it, unless it has a wildcard of its own.
fn wrapLikeParams(arena: Allocator, params: []const Param) Allocator.Error![]const Param {
    const result = try arena.alloc(Param, params.len);
    for (params, result) |p, *wrapped| {
        var out: std.ArrayList(u8) = .empty;
        switch (p.value) {
            .null => {},
            .boolean => |x| try out.appendSlice(arena, if (x) "true" else "false"),
            .integer => |x| try out.print(arena, "{d}", .{x}),
            .float => |x| try out.print(arena, "{d}", .{x}),
            .text, .blob => |x| try out.appendSlice(arena, x),
        }
        var text: Bytes = out.items;
        if (!containsUnescaped(text, '%')) {
            text = try std.mem.concat(arena, u8, &.{ "%", try escapeUnescaped(arena, text, "\\%_"), "%" });
        }
        wrapped.* = .{ .name = p.name, .value = .{ .text = text } };
    }
    return result;
}

/// Puts a backslash before each of `chars` that has none. Works from the end, as Go does.
fn escapeUnescaped(arena: Allocator, text: Bytes, chars: Bytes) Allocator.Error!Bytes {
    var out: std.ArrayList(u8) = .empty;
    var match = false;
    var i = text.len;
    while (i > 0) {
        i -= 1;
        const c = text[i];
        if (match) {
            if (c != '\\') try out.append(arena, '\\');
            match = false;
        } else match = std.mem.findScalar(u8, chars, c) != null;
        try out.append(arena, c);
        if (i == 0 and match) try out.append(arena, '\\');
    }
    std.mem.reverse(u8, out.items);
    return out.items;
}

fn containsUnescaped(text: Bytes, wanted: u8) bool {
    var previous: u8 = 0;
    for (text) |c| {
        if (c == wanted and previous != '\\') return true;
        previous = if (c == '\\' and previous == '\\') 0 else c;
    }
    return false;
}

const testing = std.testing;
const query = @import("../../db/query.zig");

/// A resolver, names and a time for the filters of one test.
const Fixture = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    simple: resolvers.SimpleFieldResolver,
    names: Names = .{},
    diagnostic: Diagnostic = .{},

    fn options(f: *Fixture) Options {
        return .{
            .arena = f.arena.allocator(),
            .resolver = f.simple.fieldResolver(),
            .names = &f.names,
            .now = DateTime.parse("2023-02-03 04:05:06Z"),
            .diagnostic = &f.diagnostic,
        };
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
    }
};

/// The SQL of an expression with every placeholder of the builder as "{:TEST}".
fn normalized(arena: Allocator, e: Expression) !Bytes {
    var b: Builder = .{ .arena = arena };
    try e.build(&b);
    var sql: Bytes = b.sql.items;
    var i: usize = b.params.count();
    const names = try arena.dupe(Bytes, b.params.keys());
    std.mem.sort(Bytes, names, {}, struct {
        fn longer(_: void, a: Bytes, z: Bytes) bool {
            return a.len > z.len;
        }
    }.longer);
    while (i > 0) : (i -= 1) {
        const written = try std.fmt.allocPrint(arena, "{{:{s}}}", .{names[i - 1]});
        sql = try std.mem.replaceOwned(u8, arena, sql, written, "{:TEST}");
    }
    return sql;
}

test "FilterDataBuildExpr" {
    var f: Fixture = .{ .simple = .{ .allowed_fields = &.{ "test1", "test2", "test3", "^test4_\\w+$", "^test5\\.[\\w\\.\\:]*\\w+$" } } };
    defer f.deinit();
    const a = f.arena.allocator();

    for ([_]Bytes{ "", "(test1 > 1", "test1 + 123", "test1 = 'example' && unknown > 1" }) |input| {
        errdefer std.debug.print("filter: {s}\n", .{input});
        try testing.expectError(error.InvalidQuery, buildExpr(input, f.options()));
    }

    const scenarios = [_]struct { Bytes, Bytes }{
        .{ "test1 > 1", "[[test1]] > {:TEST}" },
        .{ "'' = null && null != ''", "('' = '' AND '' IS NOT '')" },
        .{ "test1 ~ test2", "[[test1]] LIKE ('%' || [[test2]] || '%') ESCAPE '\\'" },
        .{ "'lorem' ~ test1", "{:TEST} LIKE ('%' || [[test1]] || '%') ESCAPE '\\'" },
        .{ "test1 ~ 'lorem'", "[[test1]] LIKE {:TEST} ESCAPE '\\'" },
        .{ "test1 !~ test2", "[[test1]] NOT LIKE ('%' || [[test2]] || '%') ESCAPE '\\'" },
        .{ "'lorem' !~ test1", "{:TEST} NOT LIKE ('%' || [[test1]] || '%') ESCAPE '\\'" },
        .{ "test1 !~ 'lorem'", "[[test1]] NOT LIKE {:TEST} ESCAPE '\\'" },
        .{ "test5.a = test5.b || test5.c != test5.d", "(JSON_EXTRACT([[test5]], '$.a') IS JSON_EXTRACT([[test5]], '$.b') OR JSON_EXTRACT([[test5]], '$.c') IS NOT JSON_EXTRACT([[test5]], '$.d'))" },
        .{
            \\
            \\test4_1 > @now &&
            \\test4_2 > @second &&
            \\test4_3 > @minute &&
            \\test4_4 > @hour &&
            \\test4_5 > @day &&
            \\test4_6 > @year &&
            \\test4_7 > @month &&
            \\test4_9 > @weekday &&
            \\test4_9 > @todayStart &&
            \\test4_10 > @todayEnd &&
            \\test4_11 > @monthStart &&
            \\test4_12 > @monthEnd &&
            \\test4_13 > @yearStart &&
            \\test4_14 > @yearEnd
            \\
            ,
            "([[test4_1]] > {:TEST} AND [[test4_2]] > {:TEST} AND [[test4_3]] > {:TEST} AND [[test4_4]] > {:TEST} AND [[test4_5]] > {:TEST} AND [[test4_6]] > {:TEST} AND [[test4_7]] > {:TEST} AND [[test4_9]] > {:TEST} AND [[test4_9]] > {:TEST} AND [[test4_10]] > {:TEST} AND [[test4_11]] > {:TEST} AND [[test4_12]] > {:TEST} AND [[test4_13]] > {:TEST} AND [[test4_14]] > {:TEST})",
        },
        .{ "((test1 > 1) || (test2 != 2)) && test3 ~ '%%example' && test4_sub = null", "(([[test1]] > {:TEST} OR [[test2]] IS NOT {:TEST}) AND [[test3]] LIKE {:TEST} ESCAPE '\\' AND ([[test4_sub]] = '' OR [[test4_sub]] IS NULL))" },
        .{ "test1=true && test2 != false && null = test3 || null != test4_sub", "([[test1]] = 1 AND [[test2]] IS NOT 0 AND ('' = [[test3]] OR [[test3]] IS NULL) OR ('' IS NOT [[test4_sub]] AND [[test4_sub]] IS NOT NULL))" },
        .{
            "(test1 = test2 || test2 != test3) && (test2 ~ 'example' || test2 !~ '%%abc') && 'switch1%%' ~ test1 && 'switch2' !~ test2 && test3 > 1 && test3 >= 0 && test3 <= 4 && 2 < 5",
            "((COALESCE([[test1]], '') = COALESCE([[test2]], '') OR COALESCE([[test2]], '') IS NOT COALESCE([[test3]], '')) AND ([[test2]] LIKE {:TEST} ESCAPE '\\' OR [[test2]] NOT LIKE {:TEST} ESCAPE '\\') AND {:TEST} LIKE ('%' || [[test1]] || '%') ESCAPE '\\' AND {:TEST} NOT LIKE ('%' || [[test2]] || '%') ESCAPE '\\' AND [[test3]] > {:TEST} AND [[test3]] >= {:TEST} AND [[test3]] <= {:TEST} AND {:TEST} < {:TEST})",
        },
        .{ "geoDistance(1,2,3,4) < 567", "(6371 * acos(min(1, max(-1, cos(radians({:TEST})) * cos(radians({:TEST})) * cos(radians({:TEST}) - radians({:TEST})) + sin(radians({:TEST})) * sin(radians({:TEST})))))) < {:TEST}" },
    };
    for (scenarios) |s| {
        errdefer std.debug.print("filter: {s}\n", .{s[0]});
        try testing.expectEqualStrings(s[1], try normalized(a, try buildExpr(s[0], f.options())));
    }
}

test "filter error texts" {
    var f: Fixture = .{ .simple = .{ .allowed_fields = &.{"a"} } };
    defer f.deinit();
    const cases = [_]struct { Bytes, Bytes }{
        .{ "b = 1", "invalid left operand \"b\" - failed to resolve field \"b\"" },
        .{ "a = b", "invalid right operand \"b\" - failed to resolve field \"b\"" },
        .{ "a = x()", "invalid right operand \"x\" - unknown function \"x\"" },
        .{ "a = strftime()", "invalid right operand \"strftime\" - [strftime] expected at least 1 arguments, got 0" },
        .{ "a = geoDistance(b,1,2,3)", "invalid right operand \"geoDistance\" - [geoDistance] failed to resolve argument 0: failed to resolve field \"b\"" },
    };
    for (cases) |case| {
        try testing.expectError(error.InvalidQuery, buildExpr(case[0], f.options()));
        try testing.expectEqualStrings(case[1], f.diagnostic.message);
    }
}

/// The statement with its values written in, as dbx logs it.
fn logged(arena: Allocator, e: Expression) !Bytes {
    return (try (query.Select{ .where = e }).build(arena)).logSql(arena);
}

test "FilterDataBuildExprWithParams" {
    var f: Fixture = .{ .simple = .{ .allowed_fields = &.{"^test\\w+$"} } };
    defer f.deinit();
    const a = f.arena.allocator();

    const filter =
        \\test1 = {:test1} ||
        \\test2 = {:test2} ||
        \\test3a = {:test3} ||
        \\test3b = {:test3} ||
        \\test4 = {:test4} ||
        \\test5 = {:test5} ||
        \\test6 = {:test6} ||
        \\test7 = {:test7} ||
        \\test8 = {:test8} ||
        \\test9 = {:test9} ||
        \\test10 = {:test10} ||
        \\test11 = {:test11} ||
        \\test12 = {:test12} ||
        \\test13 = {:test13}
    ;
    var object: json.Object = .empty;
    try object.put(a, "b", .{ .string = "quote\"" });
    try object.put(a, "a", .{ .integer = 123 });
    var options = f.options();
    options.replacements = &.{
        .{ .name = "test1", .value = .{ .bool = true } },
        .{ .name = "test2", .value = .{ .bool = false } },
        .{ .name = "test3", .value = .{ .float = 123.456 } },
        .{ .name = "test4", .value = .null },
        .{ .name = "test5", .value = .{ .string = "" } },
        .{ .name = "test6", .value = .{ .string = "simple" } },
        .{ .name = "test7", .value = .{ .string = "'single_quotes'" } },
        .{ .name = "test8", .value = .{ .string = "\"double_quotes\"" } },
        .{ .name = "test9", .value = .{ .string = "'\"quote_with_backslash\\" } },
        // A Go time is written by its String method.
        .{ .name = "test10", .value = .{ .string = "2023-01-01 00:00:00 +0000 UTC" } },
        .{ .name = "test11", .value = .{ .array = &.{ .{ .string = "a" }, .{ .string = "'quote" }, .{ .string = "\"quote" } } } },
        .{ .name = "test12", .value = .{ .object = object } },
        .{ .name = "test13", .value = .{ .string = "a\nb" } },
    };
    const expected = "SELECT * WHERE ([[test1]] = 1 OR [[test2]] = 0 OR [[test3a]] = 123.456 OR [[test3b]] = 123.456 OR ([[test4]] = '' OR [[test4]] IS NULL) OR ([[test5]] = '' OR [[test5]] IS NULL) OR [[test6]] = 'simple' OR [[test7]] = '''single_quotes''' OR [[test8]] = '\"double_quotes\"' OR [[test9]] = '''\"quote_with_backslash\\' OR [[test10]] = '2023-01-01 00:00:00 +0000 UTC' OR [[test11]] = '[\"a\",\"''quote\",\"\\\"quote\"]' OR [[test12]] = '{\"a\":123,\"b\":\"quote\\\"\"}' OR [[test13]] = 'a\nb')";
    try testing.expectEqualStrings(expected, try logged(a, try buildExpr(filter, options)));
}

test "FilterDataBuildExprWithParamsFallbackError" {
    var f: Fixture = .{ .simple = .{ .allowed_fields = &.{"test"} } };
    defer f.deinit();
    var options = f.options();
    var object: json.Object = .empty;
    try object.put(f.arena.allocator(), "a", .{ .string = "123" });
    options.replacements = &.{.{ .name = "test", .value = .{ .object = object } }};
    _ = try buildExpr("test = {:test}", options);

    // JSON has no NaN.
    options.replacements = &.{.{ .name = "test", .value = .{ .array = &.{.{ .float = std.math.nan(f64) }} } }};
    try testing.expectError(error.InvalidQuery, buildExpr("test = {:test}", options));
}

test "FilterDataBuildExprWithLimit" {
    var f: Fixture = .{ .simple = .{ .allowed_fields = &.{"^\\w+$"} } };
    defer f.deinit();
    const nested = "(1=1 || 1=1) && (1=1 || (1=1 || 1=1)) && (1=1)";
    const scenarios = [_]struct { i64, Bytes, bool }{
        .{ 1, "1 = 1", false },
        .{ 0, "1 = 1", true },
        .{ 2, "1 = 1 || 1 = 1", false },
        .{ 1, "1 = 1 || 1 = 1", true },
        .{ 3, "1 = 1 || 1 = 1", false },
        .{ 6, nested, false },
        .{ 5, nested, true },
    };
    for (scenarios) |s| {
        var options = f.options();
        options.max_expressions = s[0];
        if (s[2]) {
            try testing.expectError(error.InvalidQuery, buildExpr(s[1], options));
            try testing.expectEqualStrings("max filter expressions limit reached", f.diagnostic.message);
        } else _ = try buildExpr(s[1], options);
    }
}

test "LikeParamsWrapping" {
    var f: Fixture = .{ .simple = .{ .allowed_fields = &.{"^test\\w+$"} } };
    defer f.deinit();
    const a = f.arena.allocator();
    const values = [_]Bytes{
        "abc",      "ab%c",  "ab\\%c",  "%ab\\%c", "ab\\\\%c", "ab\\\\\\%c", "ab_c",
        "ab\\_c",   "%ab_c", "ab\\c",   "_ab\\c_", "ab\\c%",   "a\nb\\",
    };
    var filter: std.ArrayList(u8) = .empty;
    var replacements: [values.len]Replacement = undefined;
    for (values, &replacements, 1..) |value, *r, i| {
        r.* = .{ .name = try std.fmt.allocPrint(a, "p{d}", .{i}), .value = .{ .string = value } };
        if (i > 1) try filter.appendSlice(a, " || ");
        try filter.print(a, "test{d} ~ {{:p{d}}}", .{ i, i });
    }
    var options = f.options();
    options.replacements = &replacements;
    const expected =
        \\SELECT * WHERE ([[test1]] LIKE '%abc%' ESCAPE '\' OR [[test2]] LIKE 'ab%c' ESCAPE '\' OR [[test3]] LIKE '%ab\%c%' ESCAPE '\' OR [[test4]] LIKE '%ab\%c' ESCAPE '\' OR [[test5]] LIKE 'ab\\%c' ESCAPE '\' OR [[test6]] LIKE '%ab\\\%c%' ESCAPE '\' OR [[test7]] LIKE '%ab\_c%' ESCAPE '\' OR [[test8]] LIKE '%ab\_c%' ESCAPE '\' OR [[test9]] LIKE '%ab_c' ESCAPE '\' OR [[test10]] LIKE '%ab\\c%' ESCAPE '\' OR [[test11]] LIKE '%\_ab\\c\_%' ESCAPE '\' OR [[test12]] LIKE 'ab\c%' ESCAPE '\' OR [[test13]] LIKE '%a
    ++ "\nb\\\\%' ESCAPE '\\')";
    try testing.expectEqualStrings(expected, try logged(a, try buildExpr(filter.items, options)));
}

/// Resolves "many" and "many2" to columns of a multi valued relation.
const Relations = struct {
    fn resolve(_: *anyopaque, arena: Allocator, field: Bytes, _: *Diagnostic) Error!ResolverResult {
        if (!std.mem.startsWith(u8, field, "many")) return .{ .identifier = field };
        const MultiMatchSubquery = @import("multi_match_subquery.zig").MultiMatchSubquery;
        const mm = try arena.create(MultiMatchSubquery);
        mm.* = .{ .target_table_alias = "t", .from_table_name = "t", .from_table_alias = "__mm_t", .value_identifier = try std.fmt.allocPrint(arena, "[[__mm_t.{s}]]", .{field}) };
        return .{ .identifier = try std.fmt.allocPrint(arena, "[[{s}]]", .{field}), .multi_match = mm };
    }

    fn update(_: *anyopaque, _: Allocator, _: *query.Select, _: *Diagnostic) Error!void {}
};

test "multi match of all rows" {
    var f: Fixture = .{ .simple = .{ .allowed_fields = &.{} } };
    defer f.deinit();
    const a = f.arena.allocator();
    var options = f.options();
    options.resolver = .{ .context = &f, .resolve = Relations.resolve, .update_query = Relations.update };
    const sub = "SELECT [[__mm_t.many]] as [[multiMatchValue]] FROM `t` `__mm_t`  WHERE `__mm_t`.`id` = `t`.`id`";
    const sub2 = "SELECT [[__mm_t.many2]] as [[multiMatchValue]] FROM `t` `__mm_t`  WHERE `__mm_t`.`id` = `t`.`id`";
    const cases = [_]struct { Bytes, Bytes }{
        .{ "many > 1", "((([[many]] > {:TEST}) AND (NOT EXISTS (SELECT 1 FROM (" ++ sub ++ ") {{__sm2}} WHERE NOT ([[__sm2.multiMatchValue]] > {:TEST})))))" },
        .{ "1 > many", "((({:TEST} > [[many]]) AND (NOT EXISTS (SELECT 1 FROM (" ++ sub ++ ") {{__sm4}} WHERE NOT ({:TEST} > [[__sm4.multiMatchValue]])))))" },
        .{ "many < many2", "((([[many]] < [[many2]]) AND (NOT EXISTS (SELECT 1 FROM (" ++ sub ++ ") {{__ml5}} LEFT JOIN (" ++ sub2 ++ ") {{__mr6}} WHERE NOT ([[__ml5.multiMatchValue]] < [[__mr6.multiMatchValue]])))))" },
        .{ "many ?> 1", "[[many]] > {:TEST}" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try normalized(a, try buildExpr(case[0], options)));
}
