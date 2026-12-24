// Ported from: core/record_field_resolver_runner.go
//! Resolving one field: the walk over its path, with the joins of the statement and of the multi match subquery.
const std = @import("std");
const json = @import("../tools/json.zig");
const fexpr = @import("../tools/fexpr.zig");
const dbutils = @import("../tools/dbutils.zig");
const inflector = @import("../tools/inflector.zig");
const filters = @import("../tools/search/filter.zig");
const resolvers = @import("../tools/search/simple_field_resolver.zig");
const MultiMatchSubquery = @import("../tools/search/multi_match_subquery.zig").MultiMatchSubquery;
const atoi = @import("../tools/search/provider.zig").atoi;
const expression = @import("../db/expression.zig");
const DbValue = @import("../db/value.zig").Value;
const Value = @import("value.zig").Value;
const Collection = @import("Collection.zig");
const Field = @import("field.zig").Field;
const fields = @import("field.zig");
const RequestInfo = @import("request_info.zig");
const RecordFieldResolver = @import("record_field_resolver.zig").RecordFieldResolver;
const ReplaceWithExpression = @import("record_field_resolver_replace_expr.zig").ReplaceWithExpression;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Diagnostic = fexpr.Diagnostic;
const Error = fexpr.Error;
const ResolverResult = resolvers.ResolverResult;
const Param = expression.Param;

pub const max_nested_rels = 6;

/// Keeps the parts of aliases apart: no collection or field name can have it.
const delimiter = "-";

const Modifier = enum { isset, each, length, lower, changed };

/// Auth fields that need no join and no other check.
const plain_auth_fields = std.StaticStringMap(void).initComptime(.{
    .{"@request.auth.id"},       .{"@request.auth.collectionId"},    .{"@request.auth.collectionName"},
    .{"@request.auth.email"},    .{"@request.auth.emailVisibility"}, .{"@request.auth.verified"},
});

pub fn run(resolver: *RecordFieldResolver, field_name: Bytes, diagnostic: *Diagnostic) Error!ResolverResult {
    const arena = resolver.arena;
    if (!try resolver.isAllowed(field_name)) {
        return fexpr.fail(arena, diagnostic, "failed to resolve field {s}", .{try fexpr.quote(arena, field_name)});
    }

    const props = try arena.alloc(Bytes, std.mem.countScalar(u8, field_name, '.') + 1);
    var split = std.mem.splitScalar(u8, field_name, '.');
    for (props) |*part| part.* = split.next() orelse "";

    if (std.mem.eql(u8, props[0], "@request")) {
        const info = resolver.request_info orelse return .{ .identifier = "NULL" };
        if (std.mem.startsWith(u8, field_name, "@request.auth.")) {
            const auth = info.auth orelse return .{ .identifier = "NULL" };
            var r: Runner = .{ .resolver = resolver, .diagnostic = diagnostic, .field_name = field_name, .props = props };
            if (plain_auth_fields.has(field_name)) return r.static(info, props[1..]);
            try r.prepare();
            return r.authField(auth);
        }
        var r: Runner = .{ .resolver = resolver, .diagnostic = diagnostic, .field_name = field_name, .props = props };
        if (std.mem.startsWith(u8, field_name, "@request.body.") and props.len > 2) {
            const name, const modifier = try r.splitModifier(props[2]);
            const body_field = resolver.base_collection.field(name) orelse return r.static(info, props[1..]);
            if (body_field.* == .relation and props.len > 3) {
                try r.prepare();
                return r.bodyRelation(info, body_field);
            }
            if (props.len == 3) if (modifier) |m| switch (m) {
                .each => {
                    try r.prepare();
                    return r.bodyEach(info, body_field);
                },
                .length => return r.bodyLength(info, body_field),
                .lower => return r.bodyLower(info, body_field),
                .changed => return r.bodyChanged(body_field),
                .isset => {},
            };
        }
        return r.static(info, props[1..]);
    }

    var r: Runner = .{ .resolver = resolver, .diagnostic = diagnostic, .field_name = field_name, .props = props };
    try r.prepare();
    if (std.mem.eql(u8, props[0], "@collection")) return r.collectionField();
    return r.activeProps();
}

/// What the `:changed` modifier puts in place of its placeholder once the comparison is built.
const Changed = struct { placeholder: Bytes, new: expression.Expression };

/// A value of the request on its way into a parameter.
const Static = union(enum) { missing, value: DbValue };

const Runner = struct {
    resolver: *RecordFieldResolver,
    diagnostic: *Diagnostic,
    field_name: Bytes,
    /// The parts of the path that are still to be processed.
    props: []Bytes,
    collection_name: Bytes = "",
    table_alias: Bytes = "",
    /// Missing @request.* fields are NULL, for consistency with the static ones.
    nullify_missing: bool = false,
    with_multi_match: bool = false,
    mm_alias: Bytes = "",
    multi_match: MultiMatchSubquery = .{},

    fn fail(r: *const Runner, comptime format: []const u8, args: anytype) Error {
        return fexpr.fail(r.resolver.arena, r.diagnostic, format, args);
    }

    fn quote(r: *const Runner, text: Bytes) Allocator.Error!Bytes {
        return fexpr.quote(r.resolver.arena, text);
    }

    fn concat(r: *const Runner, parts: []const Bytes) Allocator.Error!Bytes {
        return std.mem.concat(r.resolver.arena, u8, parts);
    }

    fn columnify(r: *const Runner, text: Bytes) Allocator.Error!Bytes {
        return inflector.columnify(r.resolver.arena, text);
    }

    fn column(r: *const Runner, alias: Bytes, name: Bytes) Allocator.Error!Bytes {
        return r.concat(&.{ "[[", alias, ".", name, "]]" });
    }

    fn prepare(r: *Runner) Allocator.Error!void {
        const resolver = r.resolver;
        r.collection_name = resolver.base_collection.name;
        r.table_alias = if (resolver.base_collection_alias.len == 0)
            try r.columnify(r.collection_name)
        else
            resolver.base_collection_alias;
        r.nullify_missing = std.mem.eql(u8, r.props[0], "@request");
        r.multi_match = .{
            .target_table_alias = r.table_alias,
            .from_table_name = try r.columnify(r.collection_name),
            .from_table_alias = try r.concat(&.{ "__mm" ++ delimiter, r.table_alias }),
        };
        r.mm_alias = r.multi_match.from_table_alias;
    }

    /// The subquery for a result, once its path is complete.
    fn multiMatch(r: *const Runner) Allocator.Error!*MultiMatchSubquery {
        const subquery = try r.resolver.arena.create(MultiMatchSubquery);
        subquery.* = r.multi_match;
        return subquery;
    }

    fn addMultiJoin(r: *Runner, table_name: Bytes, table_alias: Bytes, on: ?expression.Expression) Allocator.Error!void {
        try r.multi_match.joins.append(r.resolver.arena, .{ .table_name = table_name, .table_alias = table_alias, .on = on });
    }

    fn registerJoin(r: *Runner, table_name: Bytes, table_alias: Bytes, on: ?expression.Expression) Error!void {
        return r.resolver.registerJoin(table_name, table_alias, on, r.diagnostic);
    }

    fn idEquals(r: *const Runner, alias: Bytes, id: Bytes) Allocator.Error!expression.Expression {
        const hash = try r.resolver.arena.alloc(expression.Field, 1);
        hash[0] = .{ .name = try r.concat(&.{ alias, ".id" }), .term = .{ .value = .{ .text = id } } };
        return .{ .hash = hash };
    }

    /// `[[result.a]] = [[b]]` and the like.
    fn joinOn(r: *const Runner, comptime format: []const u8, args: anytype) Allocator.Error!expression.Expression {
        return .new(try r.resolver.arena.print(format, args));
    }

    fn collectionField(r: *Runner) Error!ResolverResult {
        if (r.props.len < 3) return r.fail("invalid @collection field path in {s}", .{try r.quote(r.field_name)});

        // nameOrId or nameOrId:alias
        const spec = r.props[1];
        const colon = std.mem.findScalar(u8, spec, ':');
        const collection = r.resolver.loadCollection(spec[0 .. colon orelse spec.len]) orelse
            return r.fail("failed to load collection {s} from field path {s}", .{ try r.quote(spec), try r.quote(r.field_name) });
        const alias = if (colon) |i| spec[i + 1 ..] else "";

        r.collection_name = collection.name;
        const prefixed = if (alias.len > 0)
            try r.concat(&.{ "__collection_alias" ++ delimiter, alias })
        else
            try r.concat(&.{ "__collection" ++ delimiter, collection.name });
        r.table_alias = try r.concat(&.{ try r.columnify(prefixed), r.resolver.join_alias_suffix });
        r.with_multi_match = true;

        const table = try r.columnify(collection.name);
        try r.registerJoin(table, r.table_alias, null);
        r.mm_alias = try r.concat(&.{ "__mm" ++ delimiter, r.table_alias });
        try r.addMultiJoin(table, r.mm_alias, null);

        r.props = r.props[2..];
        return r.activeProps();
    }

    fn authField(r: *Runner, auth: anytype) Error!ResolverResult {
        const collection = auth.collection;
        r.collection_name = collection.name;
        const table = try r.columnify(collection.name);
        r.table_alias = try r.concat(&.{ "__auth" ++ delimiter, table, r.resolver.join_alias_suffix });
        try r.registerJoin(table, r.table_alias, try r.idEquals(r.table_alias, auth.id));
        r.mm_alias = try r.concat(&.{ "__mm" ++ delimiter, r.table_alias });
        try r.addMultiJoin(table, r.mm_alias, try r.idEquals(r.mm_alias, auth.id));
        r.props = r.props[2..];
        return r.activeProps();
    }

    fn splitModifier(r: *const Runner, combined: Bytes) Error!struct { Bytes, ?Modifier } {
        const colon = std.mem.findScalar(u8, combined, ':') orelse return .{ combined, null };
        const rest = combined[colon + 1 ..];
        if (std.mem.findScalar(u8, rest, ':') != null) return .{ combined, null };
        const modifier = std.meta.stringToEnum(Modifier, rest) orelse return r.fail("unknown modifier in {s}", .{try r.quote(combined)});
        return .{ combined[0..colon], modifier };
    }

    fn jsonText(r: *const Runner, value: json.Value) Error!Bytes {
        var out: std.Io.Writer.Allocating = .init(r.resolver.arena);
        value.writeOrdered(r.resolver.arena, &out.writer, true) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => return r.fail("failed to serialize request data: {s}", .{@errorName(err)}),
        };
        return out.written();
    }

    /// Go decodes every number as a float, and anything that is not plain becomes its JSON text.
    fn plain(r: *const Runner, value: json.Value) Error!DbValue {
        return switch (value) {
            .null => .null,
            .bool => |x| .{ .boolean = x },
            .integer => |x| .{ .float = @floatFromInt(x) },
            .float => |x| .{ .float = x },
            .string => |x| .{ .text = x },
            .array, .object => .{ .text = try r.jsonText(value) },
        };
    }

    fn parseRaw(r: *const Runner, text: Bytes) Allocator.Error!?json.Value {
        return json.parse(r.resolver.arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }

    /// The value at `path` of the request data: context, method, query, headers, body or auth.
    fn extract(r: *const Runner, info: *const RequestInfo, path: []const Bytes) Error!Static {
        const arena = r.resolver.arena;
        const root = path[0];
        const rest = path[1..];
        if (std.mem.eql(u8, root, "context") or std.mem.eql(u8, root, "method")) {
            if (rest.len > 0) return .missing;
            return .{ .value = .{ .text = if (root[0] == 'c') info.context else info.method } };
        }
        if (rest.len == 0) return .missing;
        if (std.mem.eql(u8, root, "query") or std.mem.eql(u8, root, "headers")) {
            if (rest.len > 1) return .missing;
            const found = if (root[0] == 'q') info.queryValue(rest[0]) else try info.header(arena, rest[0]);
            return if (found) |text| .{ .value = .{ .text = text } } else .missing;
        }
        if (std.mem.eql(u8, root, "auth")) {
            const auth = info.auth orelse return .missing;
            if (rest.len > 1) return .missing;
            const name = rest[0];
            const value: DbValue = if (std.mem.eql(u8, name, fields.name_id))
                .{ .text = auth.id }
            else if (std.mem.eql(u8, name, fields.name_collection_id))
                .{ .text = auth.collection.id }
            else if (std.mem.eql(u8, name, fields.name_collection_name))
                .{ .text = auth.collection.name }
            else if (auth.collection.indexOf(name) == null)
                return .missing
            else if (std.mem.eql(u8, name, fields.name_email))
                .{ .text = try auth.email() }
            else
                .{ .boolean = auth.getBool(name) };
            return .{ .value = value };
        }
        if (!std.mem.eql(u8, root, "body")) return .missing;

        var value = info.body.get(rest[0]) orelse return .missing;
        if (value == .string and info.isRawBody(rest[0])) {
            // Alone it is its text, as Go's JSONRaw is a Stringer.
            if (rest.len == 1) return .{ .value = .{ .text = value.string } };
            value = try r.parseRaw(value.string) orelse return .missing;
        }
        for (rest[1..]) |key| switch (value) {
            .object => |object| value = object.get(key) orelse return .missing,
            .array => |array| {
                const index = std.math.cast(usize, atoi(key) catch return .missing) orelse return .missing;
                if (index >= array.len) return .missing;
                value = array[index];
            },
            else => return .missing,
        };
        return .{ .value = try r.plain(value) };
    }

    fn static(r: *Runner, info: *const RequestInfo, path: []Bytes) Error!ResolverResult {
        const arena = r.resolver.arena;
        const name, const modifier = try r.splitModifier(path[path.len - 1]);
        path[path.len - 1] = name;

        const found = try r.extract(info, path);
        if (modifier == .isset) return .{ .identifier = if (found == .missing) "FALSE" else "TRUE" };

        // The request data is dynamic, so a missing key is no error.
        var value: DbValue = if (found == .value) found.value else .null;
        // Multipart requests send numbers as text.
        if (value == .text) if (r.resolver.base_collection.field(name)) |field| {
            if (field.* == .number) {
                if (parseFloat(value.text)) |number| value = .{ .float = number };
            }
        };
        if (modifier) |m| if (m != .lower) return r.fail("invalid modifier sequence {s}:{s}", .{ name, @tagName(m) });
        if (value == .null) return .{ .identifier = "NULL" };
        return r.param("f", value, modifier == .lower, arena);
    }

    fn param(r: *const Runner, prefix: Bytes, value: DbValue, lower: bool, arena: Allocator) Error!ResolverResult {
        const name = try r.resolver.names.next(arena, prefix);
        return .{
            .identifier = try r.concat(&.{ if (lower) "LOWER({:" else "{:", name, if (lower) "})" else "}" }),
            .params = try arena.dupe(Param, &.{.{ .name = name, .value = value }}),
        };
    }

    fn requireMultiValue(r: *const Runner, field: *const Field) Error!void {
        switch (field.*) {
            .select, .relation, .file => {},
            else => return r.fail("field {s} doesn't support multivalue operations", .{try r.quote(field.name())}),
        }
    }

    fn items(r: *const Runner, info: *const RequestInfo, name: Bytes) Allocator.Error![]const json.Value {
        const value = info.body.get(name) orelse return &.{};
        return switch (value) {
            .null => &.{},
            .array => |array| array,
            else => try r.resolver.arena.dupe(json.Value, &.{value}),
        };
    }

    fn bodyChanged(r: *Runner, field: *const Field) Error!ResolverResult {
        const resolver = r.resolver;
        const arena = resolver.arena;
        const name = field.name();
        const text = try arena.print("@request.body.{s}:isset = true && @request.body.{s} != {s}", .{ name, name, name });
        const changed = try filters.buildExpr(text, .{
            .arena = arena,
            .resolver = resolver.fieldResolver(),
            .names = resolver.names,
            .now = resolver.now,
            .diagnostic = r.diagnostic,
        });
        const replace = try arena.create(Changed);
        replace.* = .{
            .placeholder = try resolver.names.next(arena, try r.concat(&.{ "@changed@", name, "@" })),
            .new = changed,
        };
        return .{
            .identifier = replace.placeholder,
            .null_fallback = .disabled,
            .after_build = .{ .context = replace, .apply = applyChanged },
        };
    }

    fn applyChanged(context: *const anyopaque, arena: Allocator, built: expression.Expression) Allocator.Error!expression.Expression {
        const changed: *const Changed = @ptrCast(@alignCast(context));
        const replace = try arena.create(ReplaceWithExpression);
        replace.* = .{ .placeholder = changed.placeholder, .old = built, .new = changed.new };
        return replace.asExpression();
    }

    fn bodyLower(r: *Runner, info: *const RequestInfo, field: *const Field) Error!ResolverResult {
        const arena = r.resolver.arena;
        const value: Value = .fromJson(info.body.get(field.name()) orelse .null);
        return r.param(try r.concat(&.{ "infoLower", field.name() }), .{ .text = try value.toString(arena) }, true, arena);
    }

    fn bodyLength(r: *Runner, info: *const RequestInfo, field: *const Field) Error!ResolverResult {
        try r.requireMultiValue(field);
        return .{ .identifier = try r.resolver.arena.print("{d}", .{(try r.items(info, field.name())).len}) };
    }

    fn bodyEach(r: *Runner, info: *const RequestInfo, field: *const Field) Error!ResolverResult {
        const resolver = r.resolver;
        const arena = resolver.arena;
        try r.requireMultiValue(field);
        // Bound as text: SQLite reads a JSON blob as text too.
        const raw: DbValue = .{ .text = try r.jsonText(.{ .array = try r.items(info, field.name()) }) };
        const placeholder = try resolver.names.next(arena, "dataEach");
        const alias = try r.concat(&.{ "__dataEach_je" ++ delimiter, try r.columnify(field.name()), resolver.join_alias_suffix });
        try r.registerJoin(try r.concat(&.{ "json_each({:", placeholder, "})" }), alias, null);

        var result: ResolverResult = .{
            .identifier = try r.column(alias, "value"),
            .params = try arena.dupe(Param, &.{.{ .name = placeholder, .value = raw }}),
        };
        if (field.isMultiple()) r.with_multi_match = true;
        if (r.with_multi_match) {
            const placeholder2 = try r.concat(&.{ "mm", placeholder });
            const alias2 = try r.concat(&.{ "__mm" ++ delimiter, alias });
            try r.addMultiJoin(try r.concat(&.{ "json_each({:", placeholder2, "})" }), alias2, null);
            try r.multi_match.params.put(arena, placeholder2, raw);
            r.multi_match.value_identifier = try r.column(alias2, "value");
            result.multi_match = try r.multiMatch();
        }
        return result;
    }

    fn inIds(r: *const Runner, alias: Bytes, ids: []const Bytes) Allocator.Error!expression.Expression {
        const terms = try r.resolver.arena.alloc(expression.Term, ids.len);
        for (terms, ids) |*term, id| term.* = .{ .value = .{ .text = id } };
        return .{ .in = .{ .column = try r.column(alias, "id"), .values = terms } };
    }

    fn bodyRelation(r: *Runner, info: *const RequestInfo, field: *const Field) Error!ResolverResult {
        const resolver = r.resolver;
        const arena = resolver.arena;
        const relation = &field.relation;
        const collection = resolver.loadCollection(relation.collection_id) orelse
            return r.fail("failed to load collection {s} from data field {s}", .{ try r.quote(relation.collection_id), try r.quote(relation.name) });

        const value: Value = .fromJson(info.body.get(relation.name) orelse .null);
        const ids = try value.toStringSlice(arena);
        if (ids.len == 0) return .{ .identifier = "NULL" };

        r.collection_name = collection.name;
        r.table_alias = try r.concat(&.{
            try r.columnify(try r.concat(&.{ "__data" ++ delimiter, collection.name, delimiter, relation.name })),
            resolver.join_alias_suffix,
        });
        try r.registerJoin(r.collection_name, r.table_alias, try r.inIds(r.table_alias, ids));
        if (field.isMultiple()) r.with_multi_match = true;
        r.mm_alias = try r.concat(&.{ "__mm" ++ delimiter, r.table_alias });
        try r.addMultiJoin(r.collection_name, r.mm_alias, try r.inIds(r.mm_alias, ids));

        r.props = r.props[3..];
        return r.activeProps();
    }

    fn missing(r: *const Runner, comptime format: []const u8, args: anytype) Error!ResolverResult {
        if (r.nullify_missing) return .{ .identifier = "NULL" };
        return r.fail(format, args);
    }

    fn jsonPath(r: *const Runner, parts: []const Bytes) Allocator.Error!Bytes {
        const arena = r.resolver.arena;
        var path: std.ArrayList(u8) = .empty;
        for (parts, 0..) |part, i| {
            const clean = try r.columnify(part);
            if (atoi(part)) |_| {
                try path.print(arena, "[{s}]", .{clean});
            } else |_| {
                if (i > 0) try path.append(arena, '.');
                try path.appendSlice(arena, clean);
            }
        }
        return path.items;
    }

    fn extractJson(r: *const Runner, alias: Bytes, name: Bytes, path: Bytes) Allocator.Error!Bytes {
        return dbutils.jsonExtract(r.resolver.arena, try r.concat(&.{ alias, ".", name }), path);
    }

    fn jsonEach(r: *const Runner, alias: Bytes, name: Bytes) Allocator.Error!Bytes {
        return dbutils.jsonEach(r.resolver.arena, try r.concat(&.{ alias, ".", name }));
    }

    fn activeProps(r: *Runner) Error!ResolverResult {
        const resolver = r.resolver;
        const arena = resolver.arena;
        const total = r.props.len;

        for (r.props, 0..) |prop, i| {
            const collection = resolver.loadCollection(r.collection_name) orelse
                return r.fail("failed to resolve field {s}", .{try r.quote(prop)});

            if (i == total - 1) return r.finalize(collection, prop);

            const found = collection.field(prop);
            if (found) |field| {
                if (field.hidden() and !resolver.allow_hidden_fields) return r.fail("non-filterable field {s}", .{try r.quote(prop)});

                // The rest of the path is a JSON path.
                if (field.* == .json or field.* == .geo_point) {
                    const path = try r.jsonPath(r.props[i + 1 ..]);
                    const name = try r.columnify(prop);
                    var result: ResolverResult = .{ .null_fallback = .disabled, .identifier = try r.extractJson(r.table_alias, name, path) };
                    if (r.with_multi_match) {
                        r.multi_match.value_identifier = try r.extractJson(r.mm_alias, name, path);
                        result.multi_match = try r.multiMatch();
                    }
                    return result;
                }
            }

            if (i >= max_nested_rels) return r.fail("max nested relations reached for field {s}", .{try r.quote(prop)});

            const field = found orelse {
                // A back relation: yourCollection_via_yourRelField.
                const via = splitVia(prop) orelse return r.missing("failed to resolve field {s}", .{try r.quote(prop)});
                const back = resolver.loadCollection(via[0]) orelse
                    return r.missing("failed to load back relation field {s} collection", .{try r.quote(prop)});
                const back_field = back.field(via[1]) orelse
                    return r.missing("missing back relation field {s}", .{try r.quote(via[1])});
                if (back_field.* != .relation) return r.missing("invalid back relation field {s}", .{try r.quote(via[1])});
                if (back_field.hidden() and !resolver.allow_hidden_fields) {
                    return r.fail("non-filterable back relation field {s}", .{try r.quote(back_field.name())});
                }
                const relation = &back_field.relation;
                if (!std.mem.eql(u8, relation.collection_id, collection.id)) {
                    return r.missing("invalid collection reference of a back relation field {s}", .{try r.quote(back_field.name())});
                }

                const clean_prop = try r.columnify(prop);
                const back_name = try r.columnify(relation.name);
                const table = try r.columnify(back.name);
                const alias = try r.concat(&.{ r.table_alias, delimiter, clean_prop, resolver.join_alias_suffix });
                const multiple = back_field.isMultiple();
                try r.registerJoin(table, alias, try r.backOn(alias, back_name, r.table_alias, multiple));

                r.collection_name = table;
                r.table_alias = alias;

                if (multiple) {
                    r.with_multi_match = true;
                } else if (!r.with_multi_match) {
                    // Without a unique index on the relation there can be many.
                    r.with_multi_match = try dbutils.findSingleColumnUniqueIndex(arena, back.indexes.items, relation.name) == null;
                }

                const alias2 = try r.concat(&.{ r.mm_alias, delimiter, clean_prop, resolver.join_alias_suffix });
                try r.addMultiJoin(table, alias2, try r.backOn(alias2, back_name, r.mm_alias, multiple));
                r.mm_alias = alias2;
                continue;
            };

            if (field.* != .relation) return r.fail("field {s} is not a valid relation", .{try r.quote(prop)});
            const relation = &field.relation;
            const related = resolver.loadCollection(relation.collection_id) orelse
                return r.fail("failed to load field {s} collection", .{try r.quote(prop)});
            const multiple = field.isMultiple();

            // "rel.id" of a single relation is "rel": no join needed.
            if (!multiple and i == total - 2 and std.mem.eql(u8, r.props[i + 1], fields.name_id)) {
                return r.finalize(collection, relation.name);
            }

            const name = try r.columnify(relation.name);
            const alias = try r.concat(&.{ r.table_alias, delimiter, name, resolver.join_alias_suffix });
            const table = try r.columnify(related.name);
            if (!multiple) {
                try r.registerJoin(table, alias, try r.joinOn("[[{s}.id]] = [[{s}.{s}]]", .{ alias, r.table_alias, name }));
            } else {
                const je = try r.concat(&.{ "__je" ++ delimiter, alias });
                try r.registerJoin(try r.jsonEach(r.table_alias, name), je, null);
                try r.registerJoin(table, alias, try r.joinOn("[[{s}.id]] = [[{s}.value]]", .{ alias, je }));
                r.with_multi_match = true;
            }
            r.collection_name = related.name;
            r.table_alias = alias;

            const alias2 = try r.concat(&.{ r.mm_alias, delimiter, name });
            if (!multiple) {
                try r.addMultiJoin(table, alias2, try r.joinOn("[[{s}.id]] = [[{s}.{s}]]", .{ alias2, r.mm_alias, name }));
            } else {
                const je2 = try r.concat(&.{ r.mm_alias, delimiter, name, delimiter ++ "je" });
                try r.addMultiJoin(try r.jsonEach(r.mm_alias, name), je2, null);
                try r.addMultiJoin(table, alias2, try r.joinOn("[[{s}.id]] = [[{s}.value]]", .{ alias2, je2 }));
            }
            r.mm_alias = alias2;
        }
        return r.fail("failed to resolve field {s}", .{try r.quote(r.field_name)});
    }

    /// The condition of a back relation join: `alias.field` points at `target.id`.
    fn backOn(r: *const Runner, alias: Bytes, name: Bytes, target: Bytes, multiple: bool) Allocator.Error!expression.Expression {
        if (!multiple) return r.joinOn("[[{s}.{s}]] = [[{s}.id]]", .{ alias, name, target });
        const je = try r.concat(&.{ "__je" ++ delimiter, alias });
        return r.joinOn("[[{s}.id]] IN (SELECT [[{s}.value]] FROM {s} {{{{{s}}}}})", .{
            target, je, try r.jsonEach(alias, name), je,
        });
    }

    fn finalize(r: *Runner, collection: *const Collection, prop: Bytes) Error!ResolverResult {
        const resolver = r.resolver;
        const arena = resolver.arena;
        const name, const modifier = try r.splitModifier(prop);

        const field = collection.field(name) orelse return r.missing("unknown field {s}", .{try r.quote(name)});
        if (field.hidden() and !resolver.allow_hidden_fields) return r.fail("non-filterable field {s}", .{try r.quote(name)});

        const multi_value = switch (field.*) {
            .select, .relation, .file => true,
            else => false,
        };
        const clean = try r.columnify(field.name());

        if (modifier == .length and multi_value) {
            var result: ResolverResult = .{ .identifier = try dbutils.jsonArrayLength(arena, try r.concat(&.{ r.table_alias, ".", clean })) };
            if (r.with_multi_match) {
                r.multi_match.value_identifier = try dbutils.jsonArrayLength(arena, try r.concat(&.{ r.mm_alias, ".", clean }));
                result.multi_match = try r.multiMatch();
            }
            return result;
        }

        if (modifier == .each and multi_value) {
            const je = try r.concat(&.{ "__je" ++ delimiter, r.table_alias, delimiter, clean, resolver.join_alias_suffix });
            try r.registerJoin(try r.jsonEach(r.table_alias, clean), je, null);
            var result: ResolverResult = .{ .identifier = try r.column(je, "value") };
            if (field.isMultiple()) r.with_multi_match = true;
            if (r.with_multi_match) {
                const je2 = try r.concat(&.{ "__je" ++ delimiter, r.mm_alias, delimiter, clean, resolver.join_alias_suffix });
                try r.addMultiJoin(try r.jsonEach(r.mm_alias, clean), je2, null);
                r.multi_match.value_identifier = try r.column(je2, "value");
                result.multi_match = try r.multiMatch();
            }
            return result;
        }

        var result: ResolverResult = .{ .identifier = try r.column(r.table_alias, clean) };
        if (r.with_multi_match) r.multi_match.value_identifier = try r.column(r.mm_alias, clean);

        // Only records that made their email public can be asked for by it.
        if (std.mem.eql(u8, field.name(), fields.name_email) and !resolver.allow_hidden_fields and collection.isAuth()) {
            const visible = try arena.create(VisibleEmails);
            visible.* = .{ .condition = try r.concat(&.{ "[[", r.table_alias, "." ++ fields.name_email_visibility ++ "]] = TRUE" }) };
            result.after_build = .{ .context = visible, .apply = onlyVisibleEmails };
        }

        // Top level primitives in a JSON field must compare like SQL values.
        if (field.* == .json) {
            result.null_fallback = .disabled;
            result.identifier = try r.extractJson(r.table_alias, clean, "");
            if (r.with_multi_match) r.multi_match.value_identifier = try r.extractJson(r.mm_alias, clean, "");
        }

        if (modifier == .lower) {
            result.identifier = try r.concat(&.{ "LOWER(", result.identifier, ")" });
            if (r.with_multi_match) r.multi_match.value_identifier = try r.concat(&.{ "LOWER(", r.multi_match.value_identifier, ")" });
        }
        if (r.with_multi_match) result.multi_match = try r.multiMatch();
        return result;
    }
};

const VisibleEmails = struct { condition: Bytes };

fn onlyVisibleEmails(context: *const anyopaque, arena: Allocator, built: expression.Expression) Allocator.Error!expression.Expression {
    const visible: *const VisibleEmails = @ptrCast(@alignCast(context));
    const both = try arena.dupe(?expression.Expression, &.{ built, .new(visible.condition) });
    const all = try arena.create(expression.Expression);
    all.* = .{ .all = both };
    return .{ .enclose = all };
}

/// `^(\w+)_via_(\w+)$`: the collection and its field.
fn splitVia(prop: Bytes) ?[2]Bytes {
    for (prop) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    if (prop.len < 7) return null;
    const i = std.mem.findLast(u8, prop[1 .. prop.len - 1], "_via_") orelse return null;
    return .{ prop[0 .. i + 1], prop[i + 6 ..] };
}

/// `strconv.ParseFloat`: no digit separators, and a number out of range is an error.
fn parseFloat(text: Bytes) ?f64 {
    if (std.mem.findScalar(u8, text, '_') != null) return null;
    const number = std.fmt.parseFloat(f64, text) catch return null;
    if (std.math.isInf(number) and std.ascii.findIgnoreCase(text, "inf") == null) return null;
    return number;
}
