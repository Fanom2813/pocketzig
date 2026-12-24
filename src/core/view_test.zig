// Ported from: core/view_test.go
const std = @import("std");
const testing = std.testing;
const events = @import("events.zig");
const db = @import("db.zig");
const view = @import("view.zig");
const fields = @import("field.zig");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const TestApp = @import("test_app.zig").TestApp;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

fn ensureNoTempViews(app: App) !void {
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare("SELECT count(*) FROM sqlite_master WHERE `type` = 'view' AND `name` LIKE '%temp%'");
    defer statement.finish();
    try testing.expect(try statement.step());
    try testing.expectEqual(0, statement.column(0).integer);
}

test "DeleteView" { // TestDeleteView
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    var failure: events.Failure = .{};
    for ([_]Bytes{ "", "demo1" }) |name| {
        if (view.deleteView(t.app, a, name, &failure)) |_| return error.TestExpectedError else |_| {}
    }
    for ([_]Bytes{ "missing", "view1", "VieW1" }) |name| try view.deleteView(t.app, a, name, &failure);
    try ensureNoTempViews(t.app);
}

test "SaveView" { // TestSaveView
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    var failure: events.Failure = .{};
    for ([_][2]Bytes{
        .{ "", "" },
        .{ "", "select * from _superusers" },
        .{ "123Test", "" },
        .{ "123Test", "123 456" },
        .{ "123Test", "select id from missing" },
        .{ "123Test", "drop table _superusers" },
        .{ "123Test", "select *, count(id) as c  from _superusers; select * from demo1;" },
        .{ "123Test", "select *, count(id) as c  from `_superusers`)" },
    }) |s| {
        errdefer std.debug.print("query: {s}\n", .{s[1]});
        if (view.saveView(t.app, a, s[0], s[1], &failure)) |_| return error.TestExpectedError else |_| {}
    }
    try view.saveView(t.app, a, "123Test", ";select *, count(id) as c  from _superusers;", &failure);
    try expectColumns(t.app, a, "123Test", &.{ "id", "created", "updated", "password", "tokenKey", "email", "emailVisibility", "verified", "c" });
    try view.saveView(t.app, a, "123Test", "select 1 as test from _superusers", &failure);
    try expectColumns(t.app, a, "123Test", &.{"test"});
    try ensureNoTempViews(t.app);
}

fn expectColumns(app: App, a: Allocator, name: Bytes, expected: []const Bytes) !void {
    var lease = try app.reader();
    defer lease.release();
    const info = try @import("../db/table.zig").info(a, lease.connection, name);
    try testing.expectEqual(expected.len, info.len);
    for (info) |row| {
        for (expected) |column| {
            if (std.mem.eql(u8, column, row.name)) break;
        } else return error.TestUnexpectedColumn;
    }
}

test "CreateViewFields in a transaction that goes on" { // TestCreateViewFieldsWithDiscardedNestedTransaction
    var t: TestApp = try .init();
    defer t.deinit();
    const Run = struct {
        a: Allocator,

        fn run(r: @This(), tx: App) anyerror!void {
            var failure: events.Failure = .{};
            if (view.createViewFields(tx, r.a, "select id from missing", &failure)) |_| return error.TestExpectedError else |_| {}
        }
    };
    try t.app.runInTransaction(Run{ .a = t.arena.allocator() }, Run.run);
    try ensureNoTempViews(t.app);
}

const Expected = struct { Bytes, fields.Type };

fn expectFields(list: anytype, expected: []const Expected) !void {
    try testing.expectEqual(expected.len, list.items().len);
    for (expected) |item| {
        errdefer std.debug.print("field: {s}\n", .{item[0]});
        const f = list.getByName(item[0]) orelse return error.TestMissingField;
        try testing.expectEqual(item[1], std.meta.activeTag(f.*));
    }
}

test "CreateViewFields" { // TestCreateViewFields
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    var failure: events.Failure = .{};
    for ([_]Bytes{
        "",
        "test 123456",
        "select id from missing",
        "select a.id, a.* from demo1 a",
        "select * from (select 1 as id)",
        "select text, url, created, updated from demo1",
    }) |select| {
        errdefer std.debug.print("query: {s}\n", .{select});
        if (view.createViewFields(t.app, a, select, &failure)) |_| return error.TestExpectedError else |_| {}
    }
    const Case = struct { select: Bytes, expected: []const Expected };
    for ([_]Case{
        .{ .select = 
        \\select
        \\-- test single line
        \\demo1.id,
        \\demo1.text,
        \\/* multi
        \\ * line comment block */
        \\demo1.url, demo1.created, demo1.updated from/* inline comment block with no spaces between the identifiers */demo1
        \\-- comment before join
        \\join demo2 ON (
        \\    -- comment inside join
        \\    demo2.id = demo1.id
        \\)
        \\-- comment before where
        \\where (
        \\    -- comment inside where
        \\    demo2.id = demo1.id
        \\)
        , .expected = &.{ .{ "id", .text }, .{ "text", .text }, .{ "url", .url }, .{ "created", .autodate }, .{ "updated", .autodate } } },
        .{ .select = 
        \\select
        \\  "id",
        \\  "created",
        \\  "updated",
        \\  [text],
        \\  `bool`,
        \\  "url",
        \\  "select_one",
        \\  "select_many",
        \\  "file_one",
        \\  "demo1"."file_many",
        \\  `demo1`.`number` number_alias,
        \\  "email",
        \\  "datetime",
        \\  "json",
        \\  "rel_one",
        \\  "rel_many",
        \\  'single_quoted_custom_literal' as 'single_quoted_column'
        \\from demo1
        , .expected = &.{
            .{ "id", .text },          .{ "created", .autodate },  .{ "updated", .autodate }, .{ "text", .text },
            .{ "bool", .bool },        .{ "url", .url },           .{ "select_one", .select }, .{ "select_many", .select },
            .{ "file_one", .file },    .{ "file_many", .file },    .{ "number_alias", .number }, .{ "email", .email },
            .{ "datetime", .date },    .{ "json", .json },         .{ "rel_one", .relation }, .{ "rel_many", .relation },
            .{ "single_quoted_column", .json },
        } },
        .{ .select = "select a.id, b.id as bid, b.created from demo1 as a left join demo2 b", .expected = &.{ .{ "id", .text }, .{ "bid", .relation }, .{ "created", .autodate } } },
        .{ .select = 
        \\select
        \\  a.id as id,
        \\  b.id as bid,
        \\  lj.id cid,
        \\  ij.id as did,
        \\  a.bool,
        \\  _superusers.id as eid,
        \\  _superusers.email
        \\from demo1 a, demo2 as b
        \\left join demo3 lj on lj.id = 123
        \\inner join demo4 as ij on ij.id = 123
        \\join _superusers
        \\where 1=1
        \\group by a.id
        \\limit 10
        , .expected = &.{ .{ "id", .text }, .{ "bid", .relation }, .{ "cid", .relation }, .{ "did", .relation }, .{ "bool", .bool }, .{ "eid", .relation }, .{ "email", .email } } },
        .{ .select = 
        \\select
        \\  a.id,
        \\  count(a.id) count,
        \\  cast(a.id as int) cast_int,
        \\  cast(a.id as integer) cast_integer,
        \\  cast(a.id as real) cast_real,
        \\  cast(a.id as decimal) cast_decimal,
        \\  cast(a.id as numeric) cast_numeric,
        \\  cast(a.id as text) cast_text,
        \\  cast(a.id as bool) cast_bool,
        \\  cast(a.id as boolean) cast_boolean,
        \\  avg(a.id) avg,
        \\  sum(a.id) sum,
        \\  total(a.id) total,
        \\  min(a.id) min,
        \\  max(a.id) max
        \\from demo1 a
        , .expected = &.{
            .{ "id", .text },             .{ "count", .number },        .{ "total", .number },        .{ "cast_int", .number },
            .{ "cast_integer", .number }, .{ "cast_real", .number },    .{ "cast_decimal", .number }, .{ "cast_numeric", .number },
            .{ "cast_text", .text },      .{ "cast_bool", .bool },      .{ "cast_boolean", .bool },   .{ "sum", .json },
            .{ "avg", .json },            .{ "min", .json },            .{ "max", .json },
        } },
        .{ .select = 
        \\select
        \\  id,
        \\  cast(
        \\    (
        \\      case
        \\        when count(a.id) = 1 then 21
        \\        when count(a.id) = 2 then 18
        \\        else 0
        \\      end
        \\    ) as int
        \\  ) as cast_int
        \\from demo1 a
        , .expected = &.{ .{ "id", .text }, .{ "cast_int", .number } } },
        .{ .select = "select id, CaSt( a.id  aS iNt ) as cast_int from demo1 a", .expected = &.{ .{ "id", .text }, .{ "cast_int", .number } } },
        .{ .select = "select a.id, a.username, a.email, a.emailVisibility, a.verified, demo1.id relid from users a left join demo1", .expected = &.{ .{ "id", .text }, .{ "username", .text }, .{ "email", .email }, .{ "emailVisibility", .bool }, .{ "verified", .bool }, .{ "relid", .relation } } },
        .{ .select = 
        \\select
        \\  id,
        \\  id as id2,
        \\  text as text_alias,
        \\  url as url_alias,
        \\  "demo1"."bool" as bool_alias,
        \\  number as number_alias,
        \\  created created_alias,
        \\  updated updated_alias,
        \\  123 as custom
        \\from demo1
        , .expected = &.{ .{ "id", .text }, .{ "id2", .relation }, .{ "text_alias", .text }, .{ "url_alias", .url }, .{ "bool_alias", .bool }, .{ "number_alias", .number }, .{ "created_alias", .autodate }, .{ "updated_alias", .autodate }, .{ "custom", .json } } },
        .{ .select = "select distinct\n id as id2,\n id,\n 123 as custom\nfrom demo1", .expected = &.{ .{ "id2", .relation }, .{ "id", .text }, .{ "custom", .json } } },
        .{ .select = "select\n a.id as id,\n a.text as alias1,\n a.text as alias2,\n b.text as alias3,\n b.text as alias4\nfrom demo1 a\nleft join demo1 as b", .expected = &.{ .{ "id", .text }, .{ "alias1", .text }, .{ "alias2", .text }, .{ "alias3", .text }, .{ "alias4", .text } } },
    }) |case| {
        errdefer std.debug.print("query: {s}\n{s}\n", .{ case.select, failure.message });
        try expectFields(try view.createViewFields(t.app, a, case.select, &failure), case.expected);
    }
    try ensureNoTempViews(t.app);
}

test "CreateViewFields tells whole numbers" { // TestCreateViewFieldsWithNumberOnlyInt
    var t: TestApp = try .init();
    defer t.deinit();
    var failure: events.Failure = .{};
    const list = try view.createViewFields(t.app, t.arena.allocator(),
        \\select a.id, count(a.id) count, total(a.id) total, cast(a.id as int) cast_int, cast(a.id as integer) cast_integer,
        \\cast(a.id as real) cast_real, cast(a.id as decimal) cast_decimal, cast(a.id as numeric) cast_numeric
        \\from demo1 a
    , &failure);
    try testing.expectEqual(8, list.items().len);
    for ([_]struct { Bytes, bool }{
        .{ "count", true },     .{ "total", false },        .{ "cast_int", true },      .{ "cast_integer", true },
        .{ "cast_real", false }, .{ "cast_decimal", false }, .{ "cast_numeric", false },
    }) |item| try testing.expectEqual(item[1], list.getByName(item[0]).?.number.only_int);
}

test "FindRecordByViewFile" { // TestFindRecordByViewFile
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    var failure: events.Failure = .{};

    var previous: Bytes = "demo1";
    var one: Bytes = "file_one one0";
    var many: Bytes = "file_many many0";
    for (0..7) |i| {
        const c = try a.create(Collection);
        c.* = .{ .type = Collection.type_view, .name = try a.print("_test_view{d}", .{i}) };
        c.view.view_query = try a.print("select id, {s}, {s} from {s}", .{ one, many, previous });
        errdefer std.debug.print("view {d}: {s}\n", .{ i, failure.message });
        try db.save(t.app, a, .{ .collection = c }, &failure);
        previous = c.name;
        one = try a.print("one{d} one{d}", .{ i, i + 1 });
        many = try a.print("many{d} many{d}", .{ i, i + 1 });
    }

    const file_one = "test_d61b33QdDU.txt";
    const file_many = "test_QZFjKjXchk.txt";
    for ([_][3]Bytes{
        .{ "missing", "a", file_one },
        .{ "demo1", "file_one", file_one },
        .{ "_test_view5", "one5", file_one },
    }) |s| {
        if (view.findRecordByViewFile(t.app, a, s[0], s[1], s[2], &failure)) |_| return error.TestExpectedError else |_| {}
    }
    for ([_][3]Bytes{
        .{ "_test_view0", "one0", file_one },
        .{ "_test_view0", "many0", file_many },
        .{ "_test_view4", "one4", file_one },
        .{ "_test_view4", "many4", file_many },
    }) |s| {
        errdefer std.debug.print("{s} {s}: {s}\n", .{ s[0], s[1], failure.message });
        const record = try view.findRecordByViewFile(t.app, a, s[0], s[1], s[2], &failure);
        try testing.expectEqualStrings("84nmscqy84lsi1t", record.id);
    }
}

test "DryRunView" { // TestDryRunView
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    var failure: events.Failure = .{};
    for ([_]Bytes{
        "",
        "CREATE TABLE t1(x INT)",
        "select 'a' as id; select 'b' as id",
        "select 'a' as id, count(*)",
        "select id from (select 'a' as id UNION ALL select null as id UNION ALL select 'c' as id)",
        "select id from (select 'a' as id UNION ALL select 'a' as id UNION ALL select 'c' as id)",
    }) |select| {
        errdefer std.debug.print("query: {s}\n", .{select});
        if (view.dryRunView(t.app, a, select, 10, &failure)) |_| return error.TestExpectedError else |_| {}
    }
    const none = try view.dryRunView(t.app, a, "select id from (select 'a' as id UNION ALL select 'a' as id UNION ALL select 'c' as id)", 0, &failure);
    try expectFields(none.fields, &.{.{ "id", .text }});
    try testing.expectEqual(0, none.sample.len);
    const three = try view.dryRunView(t.app, a, "select id from (select 'a' as id UNION ALL select 'b' as id UNION ALL select 'c' as id UNION ALL select 'd' as id)", 3, &failure);
    try expectFields(three.fields, &.{.{ "id", .text }});
    try testing.expectEqual(3, three.sample.len);
    for (three.sample, [_]Bytes{ "a", "b", "c" }) |record, id| try testing.expectEqualStrings(id, record.id);
    try ensureNoTempViews(t.app);
}
