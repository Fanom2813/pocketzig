// Ported from: tools/search/provider.go
//! The list of a collection: page, perPage, sort, filter and skipTotal. Go runs the count and the rows
//! at the same time on two connections; here they run one after the other on the given one.
const std = @import("std");
const expression = @import("../../db/expression.zig");
const query = @import("../../db/query.zig");
const query_run = @import("../../db/query_run.zig");
const fexpr = @import("../fexpr.zig");
const dbutils = @import("../dbutils.zig");
const inflector = @import("../inflector.zig");
const DateTime = @import("../types/DateTime.zig");
const filters = @import("filter.zig");
const resolvers = @import("simple_field_resolver.zig");
const sorting = @import("sort.zig");
const SortField = sorting.SortField;
const FieldResolver = resolvers.FieldResolver;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Diagnostic = fexpr.Diagnostic;
const Error = fexpr.Error;
const fail = fexpr.fail;

pub const default_per_page = 30;
pub const default_sort_expr_limit = 8;
pub const max_per_page = 1000;
pub const max_filter_length = 3500;
pub const max_sort_field_length = 255;
const max_query_params = 10_000;

pub fn Result(comptime Item: type) type {
    return struct {
        items: []const Item,
        page: i64,
        per_page: i64,
        /// -1 with `skipTotal`, like the pages.
        total_items: i64,
        total_pages: i64,

        /// The JSON of PocketBase. `writeItem` writes one item.
        pub fn write(
            result: @This(),
            writer: *std.Io.Writer,
            context: anytype,
            comptime writeItem: fn (@TypeOf(context), *std.Io.Writer, Item) std.Io.Writer.Error!void,
        ) std.Io.Writer.Error!void {
            try writer.writeAll("{\"items\":[");
            for (result.items, 0..) |item, i| {
                if (i > 0) try writer.writeByte(',');
                try writeItem(context, writer, item);
            }
            try writer.print("],\"page\":{d},\"perPage\":{d},\"totalItems\":{d},\"totalPages\":{d}}}", .{
                result.page, result.per_page, result.total_items, result.total_pages,
            });
        }
    };
}

/// One search. Everything lives in the arena and borrows the strings given to it.
pub const Provider = struct {
    arena: Allocator,
    resolver: FieldResolver,
    /// The base statement, copied by `exec`.
    select: ?query.Select = null,
    count_col: Bytes = "id",
    sort: std.ArrayList(SortField) = .empty,
    filter: std.ArrayList(Bytes) = .empty,
    page: i64 = 1,
    per_page: i64 = default_per_page,
    skip_total: bool = false,
    max_filter_expr_limit: i64 = filters.default_filter_expr_limit,
    max_sort_expr_limit: i64 = default_sort_expr_limit,

    pub fn init(arena: Allocator, resolver: FieldResolver) Provider {
        return .{ .arena = arena, .resolver = resolver };
    }

    pub fn addSort(p: *Provider, field: SortField) Allocator.Error!void {
        try p.sort.append(p.arena, field);
    }

    /// An empty filter is dropped.
    pub fn addFilter(p: *Provider, filter: Bytes) Allocator.Error!void {
        if (filter.len > 0) try p.filter.append(p.arena, filter);
    }

    /// Takes the parameters of a URL query string. Sorts and filters are added to the ones there are.
    pub fn parse(p: *Provider, url_query: Bytes, diagnostic: *Diagnostic) Error!void {
        const params = try parseQuery(p.arena, url_query, diagnostic);
        if (params.get("skipTotal")) |raw| if (raw.len > 0) {
            p.skip_total = parseBool(raw) orelse return fail(p.arena, diagnostic, "strconv.ParseBool: parsing {s}: invalid syntax", .{
                try fexpr.quote(p.arena, raw),
            });
        };
        for ([_]struct { Bytes, *i64 }{ .{ "page", &p.page }, .{ "perPage", &p.per_page } }) |item| {
            const raw = params.get(item[0]) orelse continue;
            if (raw.len == 0) continue;
            item[1].* = atoi(raw) catch |err| return fail(p.arena, diagnostic, "strconv.Atoi: parsing {s}: {s}", .{
                try fexpr.quote(p.arena, raw),
                if (err == error.Overflow) "value out of range" else "invalid syntax",
            });
        }
        if (params.get("sort")) |raw| if (raw.len > 0) {
            try p.sort.appendSlice(p.arena, try sorting.parseSortFromString(p.arena, raw));
        };
        if (params.get("filter")) |raw| try p.addFilter(raw);
    }

    pub const ExecOptions = struct {
        /// Shared with everything else that is already in `select`.
        names: *filters.Names,
        now: DateTime,
        diagnostic: *Diagnostic,
    };

    /// Runs the count and the page on `connection`. `reader.read(arena, rows)` makes an item of the
    /// current row of a `query_run.Rows`.
    pub fn exec(p: *Provider, comptime Item: type, connection: anytype, reader: anytype, options: ExecOptions) !Result(Item) {
        const arena = p.arena;
        const diagnostic = options.diagnostic;
        var select = p.select orelse return fail(arena, diagnostic, "search query is not set", .{});

        for (p.filter.items) |filter| {
            if (filter.len > max_filter_length) return fail(arena, diagnostic, "max filter length limit reached", .{});
            const built = try filters.buildExpr(filter, .{
                .arena = arena,
                .resolver = p.resolver,
                .names = options.names,
                .now = options.now,
                .diagnostic = diagnostic,
                .max_expressions = p.max_filter_expr_limit,
            });
            try select.andWhere(arena, built);
        }

        if (p.sort.items.len > p.max_sort_expr_limit) {
            return fail(arena, diagnostic, "max sort expressions limit reached", .{});
        }
        for (p.sort.items) |field| {
            if (field.name.len > max_sort_field_length) return fail(arena, diagnostic, "max sort field length limit reached", .{});
            var order = try field.buildExpr(arena, p.resolver, diagnostic);
            // rowid belongs to the first table of the FROM.
            if (std.mem.eql(u8, field.name, sorting.rowid_sort_key) and std.mem.findScalar(u8, order, '.') == null and select.from.len > 0) {
                order = try std.mem.concat(arena, u8, &.{ "[[", try inflector.columnify(arena, select.from[0]), "]].", order });
            }
            try select.andOrderBy(arena, &.{order});
        }

        try p.resolver.update_query(p.resolver.context, arena, &select, diagnostic);

        if (p.page <= 0) p.page = 1;
        if (p.per_page <= 0) p.per_page = default_per_page else if (p.per_page > max_per_page) p.per_page = max_per_page;

        var result: Result(Item) = .{ .items = &.{}, .page = p.page, .per_page = p.per_page, .total_items = -1, .total_pages = -1 };
        if (!p.skip_total) {
            var count = select;
            var column = p.count_col;
            if (count.from.len > 0) column = try std.mem.concat(arena, u8, &.{ dbutils.aliasOrIdentifier(count.from[0]), ".", column });
            count.distinct = false;
            count.columns = try arena.dupe(Bytes, &.{try std.mem.concat(arena, u8, &.{ "COUNT(DISTINCT [[", column, "]])" })});
            count.group_by = &.{};
            count.order_by = &.{};
            result.total_items = try query_run.one(i64, arena, connection, try count.build(arena));
            result.total_pages = @divFloor(result.total_items + p.per_page - 1, p.per_page);
        }

        select.limit = p.per_page;
        select.offset = p.per_page *% (p.page -% 1); // wraps like Go
        var rows = try query_run.rows(arena, connection, try select.build(arena));
        defer rows.deinit();
        var items: std.ArrayList(Item) = .empty;
        while (try rows.next()) try items.append(arena, try reader.read(arena, &rows));
        result.items = items.items;
        return result;
    }
};

/// `strconv.Atoi`: a sign and digits.
pub fn atoi(text: Bytes) std.fmt.ParseIntError!i64 {
    if (std.mem.findScalar(u8, text, '_') != null) return error.InvalidCharacter;
    return std.fmt.parseInt(i64, text, 10);
}

/// `strconv.ParseBool`.
fn parseBool(text: Bytes) ?bool {
    for ([_]Bytes{ "1", "t", "T", "TRUE", "true", "True" }) |s| if (std.mem.eql(u8, s, text)) return true;
    for ([_]Bytes{ "0", "f", "F", "FALSE", "false", "False" }) |s| if (std.mem.eql(u8, s, text)) return false;
    return null;
}

/// `url.ParseQuery`, with the first value of each key. Any bad part fails the whole query.
fn parseQuery(arena: Allocator, url_query: Bytes, diagnostic: *Diagnostic) Error!std.array_hash_map.String(Bytes) {
    var result: std.array_hash_map.String(Bytes) = .empty;
    if (std.mem.countScalar(u8, url_query, '&') >= max_query_params) {
        return fail(arena, diagnostic, "number of URL query parameters exceeded limit", .{});
    }
    var parts = std.mem.splitScalar(u8, url_query, '&');
    while (parts.next()) |part| {
        if (std.mem.findScalar(u8, part, ';') != null) return fail(arena, diagnostic, "invalid semicolon separator in query", .{});
        if (part.len == 0) continue;
        const equals = std.mem.findScalar(u8, part, '=') orelse part.len;
        const key = try unescape(arena, part[0..equals], diagnostic);
        const value = try unescape(arena, part[@min(equals + 1, part.len)..], diagnostic);
        const entry = try result.getOrPut(arena, key);
        if (!entry.found_existing) entry.value_ptr.* = value;
    }
    return result;
}

fn unescape(arena: Allocator, text: Bytes, diagnostic: *Diagnostic) Error!Bytes {
    if (std.mem.findAny(u8, text, "%+") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '+' => try out.append(arena, ' '),
            '%' => {
                const byte: ?u8 = if (i + 2 < text.len and std.ascii.isHex(text[i + 1]) and std.ascii.isHex(text[i + 2]))
                    std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16) catch null
                else
                    null;
                try out.append(arena, byte orelse return fail(arena, diagnostic, "invalid URL escape {s}", .{
                    try fexpr.quote(arena, text[i..@min(i + 3, text.len)]),
                }));
                i += 2;
            },
            else => |c| try out.append(arena, c),
        }
    }
    return out.items;
}

const testing = std.testing;
const sqlite = @import("../../db/sqlite.zig");

/// Resolves every field to itself, except "unknown".
const TestResolver = struct {
    update_query_calls: usize = 0,

    fn resolver(r: *TestResolver) FieldResolver {
        return .{ .context = r, .resolve = resolve, .update_query = updateQuery };
    }

    fn resolve(_: *anyopaque, arena: Allocator, field: Bytes, diagnostic: *Diagnostic) Error!resolvers.ResolverResult {
        if (std.mem.eql(u8, field, "unknown")) return fail(arena, diagnostic, "test error", .{});
        return .{ .identifier = field };
    }

    fn updateQuery(context: *anyopaque, _: Allocator, _: *query.Select, _: *Diagnostic) Error!void {
        const r: *TestResolver = @ptrCast(@alignCast(context));
        r.update_query_calls += 1;
    }
};

const Row = struct { test1: i64, test2: []const u8, test3: []const u8 };

/// Reads a `Row` and notes the statements that ran.
const Reader = struct {
    fn read(_: Reader, arena: Allocator, rows: anytype) !Row {
        return rows.read(Row, arena);
    }
};

/// A connection that keeps the text of what it prepares.
const Recorder = struct {
    connection: *sqlite.Connection,
    arena: Allocator,
    queries: std.ArrayList(Bytes) = .empty,

    pub fn prepare(r: *Recorder, sql: []const u8) !*sqlite.Statement {
        if (sql.len > 0) try r.queries.append(r.arena, try r.arena.dupe(u8, sql));
        return r.connection.prepare(sql);
    }
};

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    connection: *sqlite.Connection,
    resolver: TestResolver = .{},
    names: filters.Names = .{},
    diagnostic: Diagnostic = .{},

    fn init() !Fixture {
        const connection = try sqlite.Connection.open(testing.allocator, testing.io, ":memory:", .{});
        errdefer connection.close();
        try connection.exec("CREATE TABLE test (id int default 0, test1 int default 0, test2 text default '', test3 text default '', " ++
            long_a ++ " text default '', " ++ long_b ++ " text default '');" ++
            "INSERT INTO test (id, test1, test2) VALUES (1, 1, 'test2.1'), (2, 2, 'test2.2');", &.{});
        return .{ .arena = .init(testing.allocator), .connection = connection };
    }

    fn deinit(f: *Fixture) void {
        f.connection.close();
        f.arena.deinit();
    }

    fn provider(f: *Fixture) Provider {
        var p: Provider = .init(f.arena.allocator(), f.resolver.resolver());
        p.select = .{
            .columns = &.{"*"},
            .from = &.{"test"},
            .where = .{ .not = comptime &.{ .hash = &.{expression.field("test1", null)} } },
            .order_by = &.{"test1 ASC"},
        };
        return p;
    }

    fn options(f: *Fixture) Provider.ExecOptions {
        return .{ .names = &f.names, .now = DateTime.parse("2023-02-03 04:05:06Z"), .diagnostic = &f.diagnostic };
    }

    fn encode(f: *Fixture, result: Result(Row)) !Bytes {
        var out: std.Io.Writer.Allocating = .init(f.arena.allocator());
        try result.write(&out.writer, {}, writeRow);
        return out.written();
    }

    fn writeRow(_: void, writer: *std.Io.Writer, row: Row) std.Io.Writer.Error!void {
        try writer.print("{{\"test1\":{d},\"test2\":\"{s}\",\"test3\":\"{s}\"}}", .{ row.test1, row.test2, row.test3 });
    }
};

const long_a = &@as([max_sort_field_length]u8, @splat('a'));
const long_b = &@as([max_sort_field_length + 1]u8, @splat('b'));

test "NewProvider" {
    var r: TestResolver = .{};
    const p: Provider = .init(testing.allocator, r.resolver());
    try testing.expectEqual(1, p.page);
    try testing.expectEqual(default_per_page, p.per_page);
    try testing.expectEqual(filters.default_filter_expr_limit, p.max_filter_expr_limit);
    try testing.expectEqual(default_sort_expr_limit, p.max_sort_expr_limit);
    try testing.expectEqualStrings("id", p.count_col);
    try testing.expect(!p.skip_total);
}

fn expectSort(expected: []const SortField, got: []const SortField) !void {
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| {
        try testing.expectEqualStrings(e.name, g.name);
        try testing.expectEqualStrings(e.direction, g.direction);
    }
}

test "ProviderSort, Filter and Parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: TestResolver = .{};
    const initial = [_]SortField{ .{ .name = "test1", .direction = "ASC" }, .{ .name = "test2", .direction = "ASC" } };
    const parsed = initial ++ [_]SortField{ .{ .name = "a", .direction = "DESC" }, .{ .name = "b", .direction = "ASC" }, .{ .name = "c", .direction = "ASC" } };

    const scenarios = [_]struct { Bytes, bool, i64, i64, []const SortField, []const Bytes }{
        .{ "", false, 2, 123, &initial, &.{ "test1", "test2" } },
        .{ "invalid;", true, 2, 123, &initial, &.{ "test1", "test2" } },
        .{ "page=a", true, 2, 123, &initial, &.{ "test1", "test2" } },
        .{ "perPage=a", true, 2, 123, &initial, &.{ "test1", "test2" } },
        .{ "page=3&perPage=456&filter=test3&sort=-a,b,+c&other=123", false, 3, 456, &parsed, &.{ "test1", "test2", "test3" } },
    };
    var diagnostic: Diagnostic = .{};
    for (scenarios) |s| {
        errdefer std.debug.print("query: {s}\n", .{s[0]});
        var p: Provider = .init(a, r.resolver());
        p.page = 2;
        p.per_page = 123;
        for (initial) |field| try p.addSort(field);
        try p.addFilter("test1");
        try p.addFilter("test2");
        if (p.parse(s[0], &diagnostic)) {
            try testing.expect(!s[1]);
        } else |err| {
            try testing.expectEqual(error.InvalidQuery, err);
            try testing.expect(s[1]);
        }
        try testing.expectEqual(s[2], p.page);
        try testing.expectEqual(s[3], p.per_page);
        try expectSort(s[4], p.sort.items);
        try testing.expectEqual(s[5].len, p.filter.items.len);
        for (s[5], p.filter.items) |e, g| try testing.expectEqualStrings(e, g);
    }

    var p: Provider = .init(a, r.resolver());
    const messages = [_][2]Bytes{
        .{ "page=a", "strconv.Atoi: parsing \"a\": invalid syntax" },
        .{ "perPage=99999999999999999999", "strconv.Atoi: parsing \"99999999999999999999\": value out of range" },
        .{ "skipTotal=a", "strconv.ParseBool: parsing \"a\": invalid syntax" },
        .{ "invalid;", "invalid semicolon separator in query" },
        .{ "filter=%zz", "invalid URL escape \"%zz\"" },
    };
    for (messages) |case| {
        try testing.expectError(error.InvalidQuery, p.parse(case[0], &diagnostic));
        try testing.expectEqualStrings(case[1], diagnostic.message);
    }
    try p.parse("filter=a+%3D+%27%2B%27", &diagnostic);
    try testing.expectEqualStrings("a = '+'", p.filter.items[0]);
}

test "ProviderExecEmptyQuery" {
    var f: Fixture = try .init();
    defer f.deinit();
    var p = f.provider();
    p.select = null;
    try testing.expectError(error.InvalidQuery, p.exec(Row, f.connection, Reader{}, f.options()));
    try testing.expectEqualStrings("search query is not set", f.diagnostic.message);
}

test "ProviderExecNonEmptyQuery" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();

    const count = "SELECT COUNT(DISTINCT `test`.`id`) FROM `test` WHERE ";
    const rows = "SELECT * FROM `test` WHERE ";
    const not_null = "NOT (`test1` IS NULL)";
    const two_filters = "((NOT (`test1` IS NULL)) AND (((test2 IS NOT '' AND test2 IS NOT NULL)))) AND (test1 >= ?)";
    const one_filter = "(NOT (`test1` IS NULL)) AND (((test3 IS NOT '' AND test3 IS NOT NULL)))";
    const second = "{\"test1\":2,\"test2\":\"test2.2\",\"test3\":\"\"}";
    const both = "{\"test1\":1,\"test2\":\"test2.1\",\"test3\":\"\"}," ++ second;
    const Scenario = struct {
        page: i64 = 1,
        per_page: i64 = 10,
        sort: []const SortField = &.{},
        filter: []const Bytes = &.{},
        skip_total: bool = false,
        /// Null expects an error.
        result: ?Bytes = null,
        queries: []const Bytes = &.{},
    };
    const scenarios = [_]Scenario{
        // page normalization
        .{
            .page = -1,
            .result = "{\"items\":[" ++ both ++ "],\"page\":1,\"perPage\":10,\"totalItems\":2,\"totalPages\":1}",
            .queries = &.{ count ++ not_null, rows ++ not_null ++ " ORDER BY `test1` ASC LIMIT 10" },
        },
        // perPage normalization
        .{
            .page = 10,
            .per_page = 0,
            .result = "{\"items\":[],\"page\":10,\"perPage\":30,\"totalItems\":2,\"totalPages\":1}",
            .queries = &.{ count ++ not_null, rows ++ not_null ++ " ORDER BY `test1` ASC LIMIT 30 OFFSET 270" },
        },
        // invalid sort field
        .{ .sort = &.{.{ .name = "unknown", .direction = "ASC" }} },
        // invalid filter
        .{ .filter = &.{ "test2 = 'test2.1'", "invalid" } },
        .{
            .per_page = 5555,
            .sort = &.{.{ .name = "test2", .direction = "DESC" }},
            .filter = &.{ "test2 != null", "test1 >= 2" },
            .result = "{\"items\":[" ++ second ++ "],\"page\":1,\"perPage\":1000,\"totalItems\":1,\"totalPages\":1}",
            .queries = &.{ count ++ two_filters, rows ++ two_filters ++ " ORDER BY `test1` ASC, `test2` DESC LIMIT 1000" },
        },
        .{
            .per_page = 5555,
            .sort = &.{.{ .name = "test2", .direction = "DESC" }},
            .filter = &.{ "test2 != null", "test1 >= 2" },
            .skip_total = true,
            .result = "{\"items\":[" ++ second ++ "],\"page\":1,\"perPage\":1000,\"totalItems\":-1,\"totalPages\":-1}",
            .queries = &.{rows ++ two_filters ++ " ORDER BY `test1` ASC, `test2` DESC LIMIT 1000"},
        },
        // zero results
        .{
            .sort = &.{.{ .name = "test3", .direction = "ASC" }},
            .filter = &.{"test3 != ''"},
            .result = "{\"items\":[],\"page\":1,\"perPage\":10,\"totalItems\":0,\"totalPages\":0}",
            .queries = &.{ count ++ one_filter, rows ++ one_filter ++ " ORDER BY `test1` ASC, `test3` ASC LIMIT 10" },
        },
        .{
            .sort = &.{.{ .name = "test3", .direction = "ASC" }},
            .filter = &.{"test3 != ''"},
            .skip_total = true,
            .result = "{\"items\":[],\"page\":1,\"perPage\":10,\"totalItems\":-1,\"totalPages\":-1}",
            .queries = &.{rows ++ one_filter ++ " ORDER BY `test1` ASC, `test3` ASC LIMIT 10"},
        },
        // pagination
        .{
            .page = 2,
            .per_page = 1,
            .result = "{\"items\":[" ++ second ++ "],\"page\":2,\"perPage\":1,\"totalItems\":2,\"totalPages\":2}",
            .queries = &.{ count ++ not_null, rows ++ not_null ++ " ORDER BY `test1` ASC LIMIT 1 OFFSET 1" },
        },
        .{
            .page = 2,
            .per_page = 1,
            .skip_total = true,
            .result = "{\"items\":[" ++ second ++ "],\"page\":2,\"perPage\":1,\"totalItems\":-1,\"totalPages\":-1}",
            .queries = &.{rows ++ not_null ++ " ORDER BY `test1` ASC LIMIT 1 OFFSET 1"},
        },
    };
    for (scenarios, 0..) |s, i| {
        errdefer std.debug.print("scenario {d}: {s}\n", .{ i, f.diagnostic.message });
        f.resolver.update_query_calls = 0;
        var recorder: Recorder = .{ .connection = f.connection, .arena = a };
        var p = f.provider();
        p.page = s.page;
        p.per_page = s.per_page;
        p.skip_total = s.skip_total;
        for (s.sort) |field| try p.addSort(field);
        for (s.filter) |filter| try p.addFilter(filter);
        const got = p.exec(Row, &recorder, Reader{}, f.options());
        const expected = s.result orelse {
            try testing.expectError(error.InvalidQuery, got);
            continue;
        };
        try testing.expectEqualStrings(expected, try f.encode(try got));
        try testing.expectEqual(1, f.resolver.update_query_calls);
        try testing.expectEqual(s.queries.len, recorder.queries.items.len);
        for (s.queries, recorder.queries.items) |e, g| try testing.expectEqualStrings(e, g);
    }
}

test "ProviderFilterAndSortLimits" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const nested: []const Bytes = &.{ "1=2", "(1=1 || 1=1) && (1=1 || (1=1 || 1=1)) && (1=1)" };
    const fitting = try std.mem.concat(a, u8, &.{ "1='", &@as([max_filter_length - 4]u8, @splat('a')), "'" });
    const too_long = try std.mem.concat(a, u8, &.{ "1='", &@as([max_filter_length - 3]u8, @splat('a')), "'" });
    const id: SortField = .{ .name = "id", .direction = "ASC" };
    const test1: SortField = .{ .name = "test1", .direction = "DESC" };
    const scenarios = [_]struct { []const Bytes, []const SortField, i64, i64, ?Bytes }{
        .{ &.{ "1=2", fitting }, &.{}, 1, 0, null },
        .{ &.{ "1=2", too_long }, &.{}, 1, 0, "max filter length limit reached" },
        .{ nested, &.{}, 6, 0, null },
        .{ nested, &.{}, 5, 0, "max filter expressions limit reached" },
        .{ &.{}, &.{ id, test1, .{ .name = long_a, .direction = "DESC" } }, 0, 10, null },
        .{ &.{}, &.{ id, test1, .{ .name = long_b, .direction = "DESC" } }, 0, 10, "max sort field length limit reached" },
        .{ &.{}, &.{ id, test1 }, 0, 2, null },
        .{ &.{}, &.{ id, test1 }, 0, 1, "max sort expressions limit reached" },
    };
    for (scenarios, 0..) |s, i| {
        errdefer std.debug.print("scenario {d}: {s}\n", .{ i, f.diagnostic.message });
        var p = f.provider();
        for (s[0]) |filter| try p.addFilter(filter);
        for (s[1]) |field| try p.addSort(field);
        p.max_filter_expr_limit = s[2];
        p.max_sort_expr_limit = s[3];
        const got = p.exec(Row, f.connection, Reader{}, f.options());
        if (s[4]) |message| {
            try testing.expectError(error.InvalidQuery, got);
            try testing.expectEqualStrings(message, f.diagnostic.message);
        } else _ = try got;
    }
}

test "ProviderParseAndExec" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const second = "{\"test1\":2,\"test2\":\"test2.2\",\"test3\":\"\"}";
    const scenarios = [_]struct { Bytes, ?Bytes }{
        .{ "", "{\"items\":[],\"page\":2,\"perPage\":123,\"totalItems\":2,\"totalPages\":1}" },
        .{ "invalid;", null },
        .{ "page=a", null },
        .{ "perPage=a", null },
        .{ "skipTotal=a", null },
        .{ "sort=-unknown", null },
        .{ "filter=unknown>1", null },
        .{ "page=3&perPage=9999", "{\"items\":[],\"page\":3,\"perPage\":1000,\"totalItems\":2,\"totalPages\":1}" },
        .{ "page=1&perPage=9999&filter=test1>1&sort=-test2,test3", "{\"items\":[" ++ second ++ "],\"page\":1,\"perPage\":1000,\"totalItems\":1,\"totalPages\":1}" },
        .{ "page=1&perPage=9999&filter=test1>1&sort=-test2,test3&skipTotal=1", "{\"items\":[" ++ second ++ "],\"page\":1,\"perPage\":1000,\"totalItems\":-1,\"totalPages\":-1}" },
    };
    for (scenarios) |s| {
        errdefer std.debug.print("query: {s}: {s}\n", .{ s[0], f.diagnostic.message });
        f.resolver.update_query_calls = 0;
        var recorder: Recorder = .{ .connection = f.connection, .arena = a };
        var p = f.provider();
        p.page = 2;
        p.per_page = 123;
        try p.addSort(.{ .name = "test2", .direction = "ASC" });
        try p.addFilter("test1 > 0");
        const got: anyerror!Result(Row) = if (p.parse(s[0], &f.diagnostic)) p.exec(Row, &recorder, Reader{}, f.options()) else |err| err;
        const expected = s[1] orelse {
            try testing.expectError(error.InvalidQuery, got);
            continue;
        };
        try testing.expectEqualStrings(expected, try f.encode(try got));
        try testing.expectEqual(1, f.resolver.update_query_calls);
        try testing.expectEqual(@as(usize, if (p.skip_total) 1 else 2), recorder.queries.items.len);
    }
}
