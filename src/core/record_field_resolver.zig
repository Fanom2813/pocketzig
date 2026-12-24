// Ported from: core/record_field_resolver.go
//! What the fields of a filter, rule or sort mean for the records of a collection. Resolving notes the joins that
//! are needed; `update_query` adds them, with the list rules of the joined collections.
const std = @import("std");
const json = @import("../tools/json.zig");
const list = @import("../tools/list.zig");
const fexpr = @import("../tools/fexpr.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const filters = @import("../tools/search/filter.zig");
const resolvers = @import("../tools/search/simple_field_resolver.zig");
const Join = @import("../tools/search/multi_match_subquery.zig").Join;
const expression = @import("../db/expression.zig");
const query = @import("../db/query.zig");
const Collection = @import("Collection.zig");
const Snapshot = @import("collections.zig").Snapshot;
const RequestInfo = @import("request_info.zig");
const runner = @import("record_field_resolver_runner.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Diagnostic = fexpr.Diagnostic;
const Error = fexpr.Error;

/// What can be resolved unless `allowed_fields` says otherwise. `isAllowed` checks them without a regexp.
const default_allowed_fields = [_]Bytes{
    "^\\w+[\\w\\.\\:]*$",
    "^\\@request\\.context$",
    "^\\@request\\.method$",
    "^\\@request\\.auth\\.[\\w\\.\\:]*\\w+$",
    "^\\@request\\.body\\.[\\w\\.\\:]*\\w+$",
    "^\\@request\\.query\\.[\\w\\.\\:]*\\w+$",
    "^\\@request\\.headers\\.[\\w\\.\\:]*\\w+$",
    "^\\@collection\\.\\w+(\\:\\w+)?\\.[\\w\\.\\:]*\\w+$",
};

const RuleJoin = struct { collection: *const Collection, table_alias: Bytes };

/// One resolver is for one statement. Everything lives in `arena`.
pub const RecordFieldResolver = struct {
    arena: Allocator,
    /// The caller holds it for as long as the statement is used.
    collections: *const Snapshot,
    base_collection: *const Collection,
    request_info: ?*const RequestInfo = null,
    /// Not only from the request info: internal callers have no request.
    allow_hidden_fields: bool = false,
    /// Shared with everything else in the statement.
    names: *filters.Names,
    /// For the macros of rules that are built on the way.
    now: DateTime,
    allowed_fields: ?[]const Bytes = null,

    joins: std.ArrayList(Join) = .empty,
    list_rule_joins: std.ArrayList(RuleJoin) = .empty,
    /// Keeps the aliases of a joined list rule apart from the others.
    join_alias_suffix: Bytes = "",
    base_collection_alias: Bytes = "",

    /// Borrows the resolver, which must not move.
    pub fn fieldResolver(r: *RecordFieldResolver) resolvers.FieldResolver {
        return .{ .context = r, .resolve = resolveErased, .update_query = updateQueryErased };
    }

    pub fn allowedFields(r: *const RecordFieldResolver) Allocator.Error![]const Bytes {
        return r.arena.dupe(Bytes, r.allowed_fields orelse &default_allowed_fields);
    }

    pub fn setAllowedFields(r: *RecordFieldResolver, fields: []const Bytes) Allocator.Error!void {
        r.allowed_fields = try r.arena.dupe(Bytes, fields);
    }

    pub fn isAllowed(r: *const RecordFieldResolver, field: Bytes) Allocator.Error!bool {
        const custom = r.allowed_fields orelse return isDefaultAllowed(field);
        if (custom.len == 0) return true;
        return list.matches(r.arena, field, custom) catch error.OutOfMemory;
    }

    pub fn resolve(r: *RecordFieldResolver, field: Bytes, diagnostic: *Diagnostic) Error!resolvers.ResolverResult {
        return runner.run(r, field, diagnostic);
    }

    fn fromContext(context: *anyopaque) *RecordFieldResolver {
        return @ptrCast(@alignCast(context));
    }

    fn resolveErased(context: *anyopaque, _: Allocator, field: Bytes, diagnostic: *Diagnostic) Error!resolvers.ResolverResult {
        return fromContext(context).resolve(field, diagnostic);
    }

    fn updateQueryErased(context: *anyopaque, _: Allocator, select: *query.Select, diagnostic: *Diagnostic) Error!void {
        return fromContext(context).updateQuery(select, diagnostic);
    }

    pub fn updateQuery(r: *RecordFieldResolver, select: *query.Select, diagnostic: *Diagnostic) Error!void {
        try r.addJoins(select, r.joins.items);
        // Not applied to multi match subqueries, to avoid excessive checks.
        for (r.list_rule_joins.items) |join| try r.addListRule(join, select, diagnostic);
    }

    fn addJoins(r: *const RecordFieldResolver, select: *query.Select, joins: []const Join) Allocator.Error!void {
        if (joins.len == 0) return;
        select.distinct = true;
        const added = try r.arena.alloc(query.Join, joins.len);
        for (added, joins) |*to, join| to.* = .{
            .type = "LEFT JOIN",
            .table = try std.mem.concat(r.arena, u8, &.{ join.table_name, " ", join.table_alias }),
            .on = join.on,
        };
        select.joins = try std.mem.concat(r.arena, query.Join, &.{ select.joins, added });
    }

    fn addListRule(r: *RecordFieldResolver, join: RuleJoin, select: *query.Select, diagnostic: *Diagnostic) Error!void {
        const rule = join.collection.list_rule orelse return;
        if (r.allow_hidden_fields or rule.len == 0) return;

        var inner = r.*;
        inner.joins = .empty;
        inner.base_collection = join.collection;
        inner.base_collection_alias = join.table_alias;
        inner.allow_hidden_fields = true;
        inner.join_alias_suffix = try r.names.next(r.arena, "_l");

        // Without `id=''` a client filter such as "a.name != '' || b.name != ''" would be false whenever one of
        // the relations is empty. The line breaks are for comments at the start and end of the rule.
        const text = try std.mem.concat(r.arena, u8, &.{ "id='' || (\n", rule, "\n)" });
        const built = filters.buildExpr(text, .{
            .arena = r.arena,
            .resolver = inner.fieldResolver(),
            .names = r.names,
            .now = r.now,
            .diagnostic = diagnostic,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidQuery => return fexpr.fail(r.arena, diagnostic, "failed to build {s} ListRule join subquery filter expression: {s}", .{
                try fexpr.quote(r.arena, join.collection.name), diagnostic.message,
            }),
        };
        // On the top level of the statement: stricter, and safer against side channels.
        try select.andWhere(r.arena, built);
        try r.addJoins(select, inner.joins.items);
    }

    pub fn loadCollection(r: *const RecordFieldResolver, name_or_id: Bytes) ?*const Collection {
        const base = r.base_collection;
        if (std.mem.eql(u8, name_or_id, base.name) or std.mem.eql(u8, name_or_id, base.id)) return base;
        return r.collections.find(name_or_id);
    }

    pub fn registerJoin(r: *RecordFieldResolver, table_name: Bytes, table_alias: Bytes, on: ?expression.Expression, diagnostic: *Diagnostic) Error!void {
        if (!r.allow_hidden_fields) {
            // The table can also be an expression, such as json_each.
            if (r.loadCollection(table_name)) |c| {
                if (c.list_rule == null) {
                    return fexpr.fail(r.arena, diagnostic, "{s} fields can be accessed only when allowHiddenFields is enabled or by superusers", .{
                        try fexpr.quote(r.arena, c.name),
                    });
                }
                try r.registerRuleJoin(c, table_alias);
            }
        }
        const join: Join = .{ .table_name = table_name, .table_alias = table_alias, .on = on };
        for (r.joins.items) |*old| if (std.mem.eql(u8, old.table_alias, table_alias)) {
            old.* = join;
            return;
        };
        try r.joins.append(r.arena, join);
    }

    fn registerRuleJoin(r: *RecordFieldResolver, collection: *const Collection, table_alias: Bytes) Allocator.Error!void {
        for (r.list_rule_joins.items) |*old| if (std.mem.eql(u8, old.table_alias, table_alias)) {
            old.collection = collection;
            return;
        };
        try r.list_rule_joins.append(r.arena, .{ .collection = collection, .table_alias = table_alias });
    }
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// A path of word characters, dots and colons that ends with a word character.
fn isPath(text: Bytes) bool {
    for (text) |c| if (!isWord(c) and c != '.' and c != ':') return false;
    return text.len > 0 and isWord(text[text.len - 1]);
}

fn isDefaultAllowed(field: Bytes) bool {
    if (field.len == 0) return false;
    if (isWord(field[0])) {
        for (field[1..]) |c| if (!isWord(c) and c != '.' and c != ':') return false;
        return true;
    }
    if (std.mem.startsWith(u8, field, "@request.")) {
        const rest = field["@request.".len..];
        if (std.mem.eql(u8, rest, "context") or std.mem.eql(u8, rest, "method")) return true;
        for ([_]Bytes{ "auth.", "body.", "query.", "headers." }) |prefix| {
            if (std.mem.startsWith(u8, rest, prefix)) return isPath(rest[prefix.len..]);
        }
        return false;
    }
    if (std.mem.startsWith(u8, field, "@collection.")) {
        var rest = field["@collection.".len..];
        for (0..2) |part| {
            var n: usize = 0;
            while (n < rest.len and isWord(rest[n])) n += 1;
            if (n == 0 or n == rest.len) return false;
            const end = rest[n];
            rest = rest[n + 1 ..];
            if (end == '.') return isPath(rest);
            if (end != ':' or part == 1) return false;
        }
    }
    return false;
}

test "the default allowed fields" {
    for ([_]Bytes{ "id", "a.b:each", "a.", "@request.context", "@request.method", "@request.body.a:isset", "@collection.a.b", "@collection.a:x.b.c" }) |field| {
        try std.testing.expect(isDefaultAllowed(field));
    }
    for ([_]Bytes{ "", " ", "a b", "@request", "@request.query", "@request.body.a.", "@request.missing", "@collection", "@collection.a", "@collection.a.", "@collection.a:x", "@collection.a:x.", "@collect" }) |field| {
        try std.testing.expect(!isDefaultAllowed(field));
    }
}

test {
    _ = @import("record_field_resolver_test.zig");
}
