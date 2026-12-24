// Partial port of: core/record_query_test.go (the tests with filters, tokens, emails and access rules)
const std = @import("std");
const json = @import("../tools/json.zig");
const dbutils = @import("../tools/dbutils.zig");
const expression = @import("../db/expression.zig");
const filters = @import("../tools/search/filter.zig");
const Record = @import("Record.zig");
const Collection = @import("Collection.zig");
const App = @import("App.zig");
const db = @import("db.zig");
const events = @import("events.zig");
const Snapshot = @import("collections.zig").Snapshot;
const RequestInfo = @import("request_info.zig");
const record_query = @import("record_query.zig");
const TestApp = @import("test_app.zig").TestApp;
const testing = std.testing;
const Bytes = []const u8;

const Fixture = struct {
    t: TestApp,
    snapshot: *Snapshot,

    fn init() !Fixture {
        var t: TestApp = try .init();
        errdefer t.deinit();
        const snapshot = try t.app.collections();
        return .{ .t = t, .snapshot = snapshot };
    }

    fn deinit(f: *Fixture) void {
        f.snapshot.release();
        f.t.deinit();
    }
};

const inactive = [_]filters.Replacement{.{ .name = "active", .value = .{ .bool = false } }};

test "FindRecordsByFilter" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    try testing.expectEqual(null, f.snapshot.find("missing"));
    try testing.expectError(error.InvalidQuery, record_query.findRecordsByFilter(f.t.app, a, f.snapshot.find("demo2").?, .{ .filter = "someMissingField > 1" }));

    const all_demo2 = [_]Bytes{ "llvuca81nly1qls", "achvryl401bhse3", "0yxhwia2amd8gec" };
    const Scenario = struct { Bytes, record_query.FilterOptions, []const Bytes };
    for ([_]Scenario{
        .{ "demo2", .{}, &all_demo2 },
        .{ "demo2", .{ .filter = "id != ''" }, &all_demo2 },
        .{ "demo2", .{ .filter = "id != '' && active=true", .sort = "-created,title", .limit = -1 }, &.{ "0yxhwia2amd8gec", "achvryl401bhse3" } },
        .{ "sz5l5z67tg7gku0", .{ .filter = "id != ''", .sort = "title", .limit = 2, .offset = 1 }, &.{ "achvryl401bhse3", "0yxhwia2amd8gec" } },
        .{ "demo2", .{ .filter = "active = {:active}", .limit = 10, .params = &inactive }, &.{"llvuca81nly1qls"} },
        .{ "demo4", .{ .filter = "json_object != null && json_object.a.b = 'test'", .sort = "-json_object.a", .limit = 10, .params = &inactive }, &.{"i9naidtvr6qsgb4"} },
    }) |s| {
        errdefer std.debug.print("{s}: {s}\n", .{ s[0], s[1].filter });
        const records = try record_query.findRecordsByFilter(f.t.app, a, f.snapshot.find(s[0]).?, s[1]);
        try testing.expectEqual(s[2].len, records.len);
        for (s[2], records) |id, record| try testing.expectEqualStrings(id, record.id);
    }
}

test "a record read after a change of the schema follows the new column names" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const demo2 = f.snapshot.find("demo2").?;
    const title = try (try record_query.findRecordById(f.t.app, a, demo2, "llvuca81nly1qls")).getString("title");
    // The titles and the flags change places; the statement of the query is in the cache of its connection.
    for ([_][2]Bytes{ .{ "title", "kept" }, .{ "active", "title" }, .{ "kept", "active" } }) |rename| {
        try f.t.app.exec(try a.print("ALTER TABLE `demo2` RENAME COLUMN `{s}` TO `{s}`", .{ rename[0], rename[1] }), &.{}, null);
    }
    const after = try (try record_query.findRecordById(f.t.app, a, demo2, "llvuca81nly1qls")).getString("title");
    try testing.expect(!std.mem.eql(u8, title, after));
}

fn titleOf(app: App, a: std.mem.Allocator, demo2: *const Collection) !Bytes {
    return a.dupe(u8, try (try record_query.findRecordById(app, a, demo2, "llvuca81nly1qls")).getString("title"));
}

test "a schema change by another connection or process is followed by cached statements" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const demo2 = f.snapshot.find("demo2").?;
    const title = try titleOf(f.t.app, a, demo2);
    const other = try App.open(testing.allocator, testing.io, f.t.app.shared.data_dir, .{ .max_readers = 1 });
    defer other.close();
    // As raw SQL of `$app.db()` in another process.
    try other.exec("ALTER TABLE `demo2` RENAME COLUMN `title` TO `gone`", &.{}, null);
    try testing.expectEqualStrings("", try titleOf(f.t.app, a, demo2));
    try other.exec("ALTER TABLE `demo2` RENAME COLUMN `gone` TO `title`", &.{}, null);
    try testing.expectEqualStrings(title, try titleOf(f.t.app, a, demo2));
}

test "a transaction that rolls back leaves no statement or collection of its schema behind" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const demo2 = f.snapshot.find("demo2").?;
    const title = try titleOf(f.t.app, a, demo2);
    const Change = struct {
        a: std.mem.Allocator,
        demo2: *const Collection,
        title: Bytes,

        fn run(c: @This(), tx: App) anyerror!void {
            // The writer keeps the statement of this read.
            try testing.expectEqualStrings(c.title, try titleOf(tx, c.a, c.demo2));
            try tx.exec("ALTER TABLE `demo2` RENAME COLUMN `title` TO `gone`", &.{}, null);
            try testing.expectEqualStrings("", try titleOf(tx, c.a, c.demo2));
            const new = try c.a.create(Collection);
            new.* = .{ .name = "rolled_back" };
            var failure: events.Failure = .{};
            try db.save(tx, c.a, .{ .collection = new }, &failure);
            const seen = try tx.collections();
            defer seen.release();
            try testing.expect(seen.find("rolled_back") != null);
            return error.Abort;
        }

        fn check(c: @This(), tx: App) anyerror!void {
            try testing.expectEqualStrings(c.title, try titleOf(tx, c.a, c.demo2));
            const seen = try tx.collections();
            defer seen.release();
            try testing.expect(seen.find("rolled_back") == null);
        }
    };
    const change: Change = .{ .a = a, .demo2 = demo2, .title = title };
    try testing.expectError(error.Abort, f.t.app.runInTransaction(change, Change.run));
    try f.t.app.runInTransaction(change, Change.check);
    try testing.expectEqualStrings(title, try titleOf(f.t.app, a, demo2));
    const after = try f.t.app.collections();
    defer after.release();
    try testing.expect(after.find("rolled_back") == null);
}

test "an import replaces the cached collections" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    var failure: events.Failure = .{};
    const items = (try json.parse(a, "[{\"name\":\"demo2\",\"listRule\":\"id != ''\"}]", .{})).array;
    try @import("collection_import.zig").importCollections(f.t.app, a, items, false, &failure);
    const after = try f.t.app.collections();
    defer after.release();
    try testing.expectEqualStrings("id != ''", after.find("demo2").?.list_rule.?);
}

test "FindFirstRecordByFilter" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const demo2 = f.snapshot.find("demo2").?;
    try testing.expectError(error.InvalidQuery, record_query.findFirstRecordByFilter(f.t.app, a, demo2, "someMissingField > 1", &.{}));
    try testing.expectError(error.NoRows, record_query.findFirstRecordByFilter(f.t.app, a, demo2, "id = 'test'", &.{}));
    const Scenario = struct { Bytes, Bytes, []const filters.Replacement };
    for ([_]Scenario{
        .{ "demo2", "", &.{} },
        .{ "sz5l5z67tg7gku0", "id != ''", &.{} },
        .{ "demo2", "active = {:active}", &inactive },
    }) |s| {
        const record = try record_query.findFirstRecordByFilter(f.t.app, a, f.snapshot.find(s[0]).?, s[1], s[2]);
        try testing.expectEqualStrings("llvuca81nly1qls", record.id);
    }
}

test "CountRecords" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const active: expression.Expression = .{ .hash = &.{expression.field("active", true)} };
    const missing: expression.Expression = .{ .like = .{ .column = "title", .values = &.{"missing"} } };
    const found: expression.Expression = .{ .like = .{ .column = "title", .values = &.{"test"} } };
    const Scenario = struct { Bytes, []const expression.Expression, i64 };
    for ([_]Scenario{
        .{ "demo2", &.{}, 3 },
        .{ "sz5l5z67tg7gku0", &.{}, 3 },
        .{ "demo2", &.{ missing, active }, 0 },
        .{ "demo2", &.{ found, active }, 2 },
    }) |s| {
        try testing.expectEqual(s[2], try record_query.countRecords(f.t.app, a, f.snapshot.find(s[0]).?, s[1]));
    }
}

const auth_token = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo";

test "FindAuthRecordByToken" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const Scenario = struct { Bytes, []const Bytes, ?Bytes };
    for ([_]Scenario{
        .{ "", &.{}, null },
        .{ "invalid", &.{}, null },
        // expired
        .{ "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoxNjQwOTkxNjYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.2D3tmqPn3vc5LoqqCz8V-iCDVXo9soYiH0d32G7FQT4", &.{}, null },
        .{ auth_token, &.{}, "4q1xlclmfloku33" },
        .{ "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6ImRjNDlrNmpnZWpuNDBoMyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6InZlcmlmaWNhdGlvbiIsImNvbGxlY3Rpb25JZCI6ImtwdjcwOXNrMmxxYnFrOCIsImVtYWlsIjoidGVzdEBleGFtcGxlLmNvbSJ9.5GmuZr4vmwk3Cb_3ZZWNxwbE75KZC-j71xxIPR9AsVw", &.{}, "dc49k6jgejn40h3" },
        .{ auth_token, &.{"file"}, null },
        .{ auth_token, &.{ "file", "auth" }, "4q1xlclmfloku33" },
    }) |s| {
        const got = record_query.findAuthRecordByToken(f.t.app, a, f.snapshot, s[0], s[1], 1_800_000_000);
        if (s[2]) |id| {
            try testing.expectEqualStrings(id, (try got).id);
        } else try testing.expect(std.meta.isError(got));
    }
}

test "FindAuthRecordByEmail" {
    const Scenario = struct { Bytes, Bytes, bool, bool };
    for ([_]Scenario{
        .{ "missing", "test@example.com", false, true },
        .{ "demo2", "test@example.com", false, true },
        .{ "users", "missing@example.com", false, true },
        .{ "users", "test@example.com", false, false },
        .{ "clients", "test2@example.com", false, false },
        // case insensitive
        .{ "clients", "TeSt2@example.com", false, true },
        .{ "clients", "TeSt2@example.com", true, false },
    }) |s| {
        errdefer std.debug.print("{s} {s}\n", .{ s[0], s[1] });
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.t.arena.allocator();
        const collection = for (f.snapshot.all) |c| {
            if (std.mem.eql(u8, c.name, s[0])) break c;
        } else {
            try testing.expect(s[3]);
            continue;
        };
        // The index of the collection in memory is what decides how the email is compared.
        for (collection.indexes.items) |*sql| {
            var index = try dbutils.parseIndex(a, sql.*);
            if (index.columns.len != 1 or !std.ascii.eqlIgnoreCase(index.columns[0].name, "email")) continue;
            const columns = try a.dupe(@TypeOf(index.columns[0]), index.columns);
            columns[0].collate = if (s[2]) "nocase" else "";
            index.columns = columns;
            sql.* = try index.build(a);
        }
        const got = record_query.findAuthRecordByEmail(f.t.app, a, collection, s[1]);
        if (s[3]) {
            try testing.expect(std.meta.isError(got));
        } else try testing.expect(std.ascii.eqlIgnoreCase(try (try got).email(), s[1]));
    }
}

test "CanAccessRecord" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const superuser = try record_query.findAuthRecordByEmail(f.t.app, a, f.snapshot.find("_superusers").?, "test@example.com");
    const user = try record_query.findAuthRecordByEmail(f.t.app, a, f.snapshot.find("users").?, "test@example.com");
    const record = try record_query.findRecordById(f.t.app, a, f.snapshot.find("demo1").?, "imy661ixudk5izi");
    const body_one = (try json.parse(a, "{\"test\":1}", .{})).object;
    const body_two = (try json.parse(a, "{\"test\":2}", .{})).object;

    // The expected access, or null for an error.
    const Scenario = struct { RequestInfo, ?Bytes, ?bool };
    for ([_]Scenario{
        .{ .{ .auth = superuser }, null, true },
        .{ .{ .auth = superuser }, "id = ''", true },
        .{ .{ .auth = superuser }, "id ?!@ 1", true },
        .{ .{}, null, false },
        .{ .{}, "", true },
        .{ .{}, "id ?!@ 1", null },
        .{ .{}, "@request.auth.id != ''", false },
        .{ .{ .body = body_one }, "@request.auth.id != '' || @request.body.test = 1", true },
        .{ .{ .auth = user }, null, false },
        .{ .{ .auth = user }, "", true },
        .{ .{ .auth = user }, "id ?!@ 1", null },
        .{ .{ .auth = user, .body = body_one }, "@request.auth.id != '' && @request.body.test > 1", false },
        .{ .{ .auth = user, .body = body_two }, "@request.auth.id != '' && @request.body.test > 1", true },
    }, 0..) |s, i| {
        errdefer std.debug.print("scenario {d}\n", .{i});
        const got = record_query.canAccessRecord(f.t.app, a, record, &s[0], s[1]);
        if (s[2]) |expected| {
            try testing.expectEqual(expected, try got);
        } else try testing.expect(std.meta.isError(got));
    }
}
