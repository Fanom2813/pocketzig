//! Compares the query builder and the index helpers with answers of the real dbx and dbutils, made by gen_sql.go.
const std = @import("std");
const pz = @import("pocketzig");
const json = pz.tools.json;
const query = pz.db.query;
const expression = pz.db.expression;
const dbutils = pz.tools.dbutils;
const search = pz.tools.search;
const Expression = expression.Expression;
const Allocator = std.mem.Allocator;

const Kind = enum { select, insert, update, delete, index, unique, json_each, json_array_length, json_extract, alias, filter, sort };

fn str(v: json.Value, name: []const u8) []const u8 {
    return v.get(name).?.string;
}

fn strings(a: Allocator, v: json.Value) ![]const []const u8 {
    const out = try a.alloc([]const u8, v.array.len);
    for (out, v.array) |*o, item| o.* = item.string;
    return out;
}

fn scalar(v: json.Value) pz.db.Value {
    return switch (v) {
        .null => .null,
        .bool => |x| .{ .boolean = x },
        .integer => |x| .{ .integer = x },
        .string => |x| .{ .text = x },
        else => unreachable,
    };
}

fn term(a: Allocator, v: json.Value) anyerror!expression.Term {
    return switch (v) {
        .object => .{ .expression = try child(a, v.get("e").?) },
        .array => .{ .list = try terms(a, v) },
        else => .{ .value = scalar(v) },
    };
}

fn terms(a: Allocator, v: json.Value) anyerror![]const expression.Term {
    const out = try a.alloc(expression.Term, v.array.len);
    for (out, v.array) |*o, item| o.* = try term(a, item);
    return out;
}

fn fields(a: Allocator, v: json.Value) anyerror![]const expression.Field {
    const out = try a.alloc(expression.Field, v.object.count());
    for (out, v.object.keys(), v.object.values()) |*o, name, item| o.* = .{ .name = name, .term = try term(a, item) };
    return out;
}

fn params(a: Allocator, v: json.Value) ![]const expression.Param {
    const out = try a.alloc(expression.Param, v.object.count());
    for (out, v.object.keys(), v.object.values()) |*o, name, item| o.* = .{ .name = name, .value = scalar(item) };
    return out;
}

fn child(a: Allocator, v: json.Value) anyerror!*const Expression {
    const e = try a.create(Expression);
    e.* = try tree(a, v);
    return e;
}

fn tree(a: Allocator, v: json.Value) anyerror!Expression {
    switch (std.meta.stringToEnum(std.meta.Tag(Expression), str(v, "k")).?) {
        .raw => return .{ .raw = .{ .sql = str(v, "s"), .params = try params(a, v.get("p").?) } },
        .hash => return .{ .hash = try fields(a, v.get("f").?) },
        .in => return .{ .in = .{ .column = str(v, "c"), .values = try terms(a, v.get("v").?), .negate = v.get("n").?.bool } },
        .like => {
            const mode = v.get("m").?.integer;
            return .{ .like = .{
                .column = str(v, "c"),
                .values = try strings(a, v.get("v").?),
                .operator = if (mode & 1 == 0) "LIKE" else "NOT LIKE",
                .either = mode >= 2,
                .left = v.get("l").?.bool,
                .right = v.get("r").?.bool,
                .escape = if (v.get("x").?.bool) &.{ .{ "a", "!a" }, .{ "_", "#" } } else expression.default_like_escape,
            } };
        },
        .between => return .{ .between = .{ .column = str(v, "c"), .from = scalar(v.get("a").?), .to = scalar(v.get("b").?), .negate = v.get("n").?.bool } },
        inline .all, .any => |tag| {
            const items = v.get("v").?.array;
            const list = try a.alloc(?Expression, items.len);
            for (list, items) |*o, item| o.* = if (item == .null) null else try tree(a, item);
            return @unionInit(Expression, @tagName(tag), list);
        },
        inline .not, .enclose => |tag| return @unionInit(Expression, @tagName(tag), try child(a, v.get("e").?)),
        .exists => return .{ .exists = .{ .expression = try child(a, v.get("e").?), .negate = v.get("n").?.bool } },
        .custom => unreachable,
    }
}

fn select(a: Allocator, v: json.Value) !query.Query {
    var s: query.Select = .{
        .columns = try strings(a, v.get("columns").?),
        .distinct = v.get("distinct").?.bool,
        .option = str(v, "option"),
        .from = try strings(a, v.get("from").?),
        .group_by = try strings(a, v.get("group").?),
        .order_by = try strings(a, v.get("order").?),
        .limit = v.get("limit").?.integer,
        .offset = v.get("offset").?.integer,
        .pre_fragment = str(v, "pre"),
        .post_fragment = str(v, "post"),
        .having = if (v.get("having")) |e| try tree(a, e) else null,
    };
    for (v.get("joins").?.array) |j| try s.leftJoin(a, str(j, "t"), if (j.get("on")) |e| try tree(a, e) else null);
    for (v.get("wheres").?.array) |w| {
        const e = try tree(a, w.get("e").?);
        if (w.get("or").?.bool) try s.orWhere(a, e) else try s.andWhere(a, e);
    }
    for (v.get("unions").?.array) |u| {
        var q = query.raw(str(u, "sql"));
        try q.bind(a, try params(a, u.get("p").?));
        try s.addUnion(a, q, u.get("all").?.bool);
    }
    return s.build(a);
}

fn show(a: Allocator, q: query.Query) ![]const u8 {
    var object: json.Object = .empty;
    for (q.params.keys(), q.params.values()) |name, v| try object.put(a, name, switch (v) {
        .null => .null,
        .boolean => |x| .{ .bool = x },
        .integer => |x| .{ .integer = x },
        .text => |x| .{ .string = x },
        else => unreachable,
    });
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.print("{s}\n", .{q.sql});
    try (json.Value{ .object = object }).writeOrdered(a, &out.writer, true);
    return out.written();
}

fn answer(a: Allocator, kind: Kind, arg: []const u8, input: []const u8) ![]const u8 {
    switch (kind) {
        .select => return show(a, try select(a, try json.parse(a, input, .{}))),
        .insert, .update, .delete => {
            const v = try json.parse(a, input, .{});
            const table = str(v, "t");
            if (kind == .insert) return show(a, try query.insert(a, table, try fields(a, v.get("f").?)));
            const where = try tree(a, v.get("e").?);
            if (kind == .delete) return show(a, try query.delete(a, table, where));
            return show(a, try query.update(a, table, try fields(a, v.get("f").?), where));
        },
        .index => {
            const p = try dbutils.parseIndex(a, input);
            var out: std.Io.Writer.Allocating = .init(a);
            const w = &out.writer;
            for ([_][]const u8{ p.schema_name, p.index_name, p.table_name, p.where }) |s| {
                try quote(w, s);
                try w.writeByte(' ');
            }
            try w.print("{} {}", .{ p.unique, p.optional });
            for (p.columns) |c| {
                try w.writeAll(" [");
                try quote(w, c.name);
                try w.writeByte(' ');
                try quote(w, c.collate);
                try w.writeByte(' ');
                try quote(w, c.sort);
                try w.writeByte(']');
            }
            try w.print("\n{s}", .{try p.build(a)});
            return out.written();
        },
        .unique => return if (try dbutils.hasSingleColumnUniqueIndex(a, arg, &.{input})) "true" else "false",
        .json_each => return dbutils.jsonEach(a, input),
        .json_array_length => return dbutils.jsonArrayLength(a, input),
        .json_extract => return dbutils.jsonExtract(a, input, arg),
        .filter => return buildFilter(a, arg, input),
        .sort => {
            var fields_resolver: Fields = .{};
            var out: std.Io.Writer.Allocating = .init(a);
            for (try search.sort.parseSortFromString(a, input), 0..) |f, i| {
                if (i > 0) try out.writer.writeByte('\n');
                var diagnostic: pz.tools.fexpr.Diagnostic = .{};
                if (f.buildExpr(a, fields_resolver.resolver(), &diagnostic)) |text| {
                    try out.writer.writeAll(text);
                } else |_| try out.writer.print("error: {s}", .{diagnostic.message});
            }
            return out.written();
        },
        .alias => return dbutils.aliasOrIdentifier(input),
    }
}

/// The same made up fields as in gen_sql.go.
const Fields = struct {
    simple: search.resolver.SimpleFieldResolver = .{ .allowed_fields = &.{ "a", "title", "^b\\.[\\w\\.\\-]+$", "lat", "lon", "created" } },

    fn resolver(f: *Fields) search.resolver.FieldResolver {
        return .{ .context = f, .resolve = resolve, .update_query = undefined };
    }

    fn many(a: Allocator, value: []const u8) !*search.MultiMatchSubquery {
        const m = try a.create(search.MultiMatchSubquery);
        m.* = .{ .target_table_alias = "posts", .from_table_name = "posts", .from_table_alias = "__mm_posts", .value_identifier = value };
        const on = try a.dupe(expression.Param, &.{expression.param("mm", 5)});
        try m.joins.append(a, .{ .table_name = "users", .table_alias = "__mm_u", .on = .{ .raw = .{ .sql = "[[__mm_u.id]] = {:mm}", .params = on } } });
        try m.joins.append(a, .{ .table_name = "json_each([[x]])", .table_alias = "je" });
        try m.params.put(a, "outer", .{ .text = "o" });
        return m;
    }

    fn guard(_: *const anyopaque, a: Allocator, e: Expression) Allocator.Error!Expression {
        const both = try a.create(Expression);
        both.* = .{ .all = try a.dupe(?Expression, &.{ e, .new("[[visible]] = TRUE") }) };
        return .{ .enclose = both };
    }

    fn resolve(context: *anyopaque, a: Allocator, name: []const u8, diagnostic: *pz.tools.fexpr.Diagnostic) pz.tools.fexpr.Error!search.resolver.ResolverResult {
        const f: *Fields = @ptrCast(@alignCast(context));
        const Known = enum { many, many2, broken, enforced, empty, guarded };
        const broken = try a.create(search.MultiMatchSubquery);
        broken.* = .{};
        return switch (std.meta.stringToEnum(Known, name) orelse return f.simple.resolve(a, name, diagnostic)) {
            .many => .{ .identifier = "[[u.name]]", .multi_match = try many(a, "__mm_u.name") },
            .many2 => .{ .identifier = "[[u.tags]]", .null_fallback = .disabled, .multi_match = try many(a, "je.value") },
            .broken => .{ .identifier = "[[u.x]]", .multi_match = broken },
            .enforced => .{ .identifier = "[[e]]", .null_fallback = .enforced },
            .empty => .{ .identifier = "{:fixed}", .params = try a.dupe(expression.Param, &.{expression.param("fixed", @as([]const u8, ""))}) },
            .guarded => .{ .identifier = "[[g]]", .after_build = .{ .apply = guard } },
        };
    }
};

fn buildFilter(a: Allocator, arg: []const u8, input: []const u8) ![]const u8 {
    const split = std.mem.findScalar(u8, arg, '{').?;
    const given = (try json.parse(a, arg[split..], .{})).object;
    const replacements = try a.alloc(search.filter.Replacement, given.count());
    for (replacements, given.keys(), given.values()) |*r, name, v| r.* = .{ .name = name, .value = v };
    var fields_resolver: Fields = .{};
    var names: search.filter.Names = .{};
    var diagnostic: pz.tools.fexpr.Diagnostic = .{};
    const e = search.filter.buildExpr(input, .{
        .arena = a,
        .resolver = fields_resolver.resolver(),
        .names = &names,
        .now = pz.tools.DateTime.parse("2024-02-29 13:04:05.678Z"),
        .diagnostic = &diagnostic,
        .max_expressions = try std.fmt.parseInt(i64, arg[0..split], 10),
        .replacements = replacements,
    }) catch |err| switch (err) {
        error.InvalidQuery => return std.fmt.allocPrint(a, "error: {s}", .{diagnostic.message}),
        else => return err,
    };
    var b: expression.Builder = .{ .arena = a };
    try e.build(&b);
    return readable(a, b.sql.items, b.params);
}

/// Puts the values into the text and numbers the aliases, like gen_sql.go.
fn readable(a: Allocator, sql: []const u8, values: expression.Params) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var seen: std.array_hash_map.String(void) = .empty;
    var i: usize = 0;
    outer: while (i < sql.len) {
        const rest = sql[i..];
        if (std.mem.startsWith(u8, rest, "{:")) {
            if (std.mem.findScalar(u8, rest, '}')) |end| if (values.get(rest[2..end])) |v| {
                try out.writer.writeByte('<');
                const as_json: json.Value = switch (v) {
                    .null => .null,
                    .boolean => |x| .{ .bool = x },
                    .integer => |x| .{ .integer = x },
                    .float => |x| .{ .float = x },
                    .text, .blob => |x| .{ .string = x },
                };
                try as_json.writeOrdered(a, &out.writer, true);
                try out.writer.writeByte('>');
                i += end + 1;
                continue;
            };
        }
        for ([_][]const u8{ "__ml", "__mr", "__sm" }) |prefix| if (std.mem.startsWith(u8, rest, prefix)) {
            var end = prefix.len;
            while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) end += 1;
            const entry = try seen.getOrPut(a, rest[0..end]);
            try out.writer.print("{s}#{d}", .{ prefix, entry.index + 1 });
            i += end;
            continue :outer;
        };
        try out.writer.writeByte(sql[i]);
        i += 1;
    }
    return out.written();
}

/// `%q` of Go for the characters that the generator uses.
fn quote(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |c| switch (c) {
        '\n' => try w.writeAll("\\n"),
        '"', '\\' => try w.print("\\{c}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

fn unhex(a: Allocator, text: []const u8) ![]const u8 {
    return std.fmt.hexToBytes(try a.alloc(u8, text.len / 2), text);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.arena.allocator(), .unlimited);
    const shown = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 6;
    var total: std.EnumArray(Kind, usize) = .initFill(0);
    var wrong: std.EnumArray(Kind, usize) = .initFill(0);
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    const a = arena_state.allocator();
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        _ = arena_state.reset(.retain_capacity);
        var parts = std.mem.splitScalar(u8, line, '\t');
        const kind = std.meta.stringToEnum(Kind, parts.next().?) orelse return error.UnknownKind;
        const arg = try unhex(a, parts.next().?);
        const input = try unhex(a, parts.next().?);
        const want = try unhex(a, parts.next().?);
        total.getPtr(kind).* += 1;
        const got = answer(a, kind, arg, input) catch |err| @errorName(err);
        if (std.mem.eql(u8, want, got)) continue;
        wrong.getPtr(kind).* += 1;
        if (wrong.get(kind) <= shown) std.debug.print("{t} {s}\n   in   {s}\n   go   {s}\n   zig  {s}\n", .{ kind, arg, input, want, got });
    }
    var failed = false;
    for (std.enums.values(Kind)) |kind| {
        std.debug.print("{t}: {d} of {d} differ\n", .{ kind, wrong.get(kind), total.get(kind) });
        if (wrong.get(kind) != 0) failed = true;
    }
    if (failed) return error.Different;
}
