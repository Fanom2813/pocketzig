// Ported from: core/record_query_expand_test.go
const std = @import("std");
const fexpr = @import("../tools/fexpr.zig");
const Record = @import("Record.zig");
const Collection = @import("Collection.zig");
const Relation = @import("field.zig").Relation;
const Snapshot = @import("collections.zig").Snapshot;
const RequestInfo = @import("request_info.zig");
const record_query = @import("record_query.zig");
const expand = @import("record_query_expand.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const TestApp = @import("test_app.zig").TestApp;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Fetching = enum { all, failing, none };

const Fixture = struct {
    t: TestApp,
    snapshot: *Snapshot,
    fail: bool = false,
    calls: usize = 0,
    last_ids: []const Bytes = &.{},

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

    fn fetch(context: *anyopaque, arena: Allocator, _: *const Relation, collection: *const Collection, ids: []const Bytes, _: *fexpr.Diagnostic) anyerror![]*Record {
        const f: *Fixture = @ptrCast(@alignCast(context));
        if (f.fail) return error.TestError;
        f.calls += 1;
        f.last_ids = ids;
        return record_query.findRecordsByIds(f.t.app, arena, collection, ids);
    }

    fn expander(f: *Fixture, fetching: Fetching) expand.Expander {
        f.fail = fetching == .failing;
        return .{
            .app = f.t.app,
            .arena = f.t.arena.allocator(),
            .collections = f.snapshot,
            .fetch = if (fetching == .none) null else .{ .context = f, .func = fetch },
        };
    }

    fn records(f: *Fixture, name: Bytes, ids: []const Bytes) ![]*Record {
        const collection = f.snapshot.find(name) orelse return &.{};
        return record_query.findRecordsByIds(f.t.app, f.t.arena.allocator(), collection, ids);
    }

    /// The "expand" keys of the JSON that are not empty.
    fn count(f: *Fixture, list: []const *Record) !usize {
        var out: std.Io.Writer.Allocating = .init(f.t.arena.allocator());
        for (list) |record| try record.writeJson(&out.writer);
        return std.mem.count(u8, out.written(), "\"expand\":") - std.mem.count(u8, out.written(), "\"expand\":{}");
    }
};

const normalizations = [_]Bytes{
    "self_rel_one",     "self_rel_many.self_rel_many.rel_one_no_cascade",
    "self_rel_many.self_rel_one.self_rel_many.self_rel_one.rel_one_no_cascade",
    "self_rel_many",    "self_rel_many.",
    "  self_rel_many  ", "",
};
const too_deep = [_]Bytes{"self_rel_many.self_rel_many.self_rel_many.self_rel_many.self_rel_many.self_rel_many.self_rel_many.self_rel_many.self_rel_many.self_rel_many.self_rel_many.self_rel_many"};

const Scenario = struct { Bytes, Bytes, []const Bytes, []const Bytes, Fetching, usize, usize };

fn run(scenarios: []const Scenario) !void {
    var f: Fixture = try .init();
    defer f.deinit();
    var failed_scenarios: usize = 0;
    for (scenarios) |s| {
        const list = try f.records(s[1], s[2]);
        const failed = try f.expander(s[4]).expandRecords(list, s[3]);
        const nonempty = try f.count(list);
        if (failed.count() != s[6] or nonempty != s[5]) {
            std.debug.print("{s}: {d} failures, {d} expands\n", .{ s[0], failed.count(), nonempty });
            for (failed.keys(), failed.values()) |path, message| std.debug.print("  {s}: {s}\n", .{ path, message });
            failed_scenarios += 1;
        }
    }
    try testing.expectEqual(0, failed_scenarios);
}

const two_demo4 = [_]Bytes{ "i9naidtvr6qsgb4", "qzaqccwrmva4o1n" };
const three_users = [_]Bytes{ "bgs820n361vj1qd", "4q1xlclmfloku33", "oap640cot4yru2s" };
const demo3_one = [_]Bytes{"lcl9d87w22ml6jy"};
const demo4_two = [_]Bytes{"qzaqccwrmva4o1n"};
const self_two = [_]Bytes{ "self_rel_one", "self_rel_many.self_rel_one" };

test "ExpandRecords" {
    try run(&.{
        .{ "empty records", "", &.{}, &self_two, .all, 0, 0 },
        .{ "empty expand", "demo4", &two_demo4, &.{}, .all, 0, 0 },
        .{ "fetchFunc with error", "demo4", &two_demo4, &self_two, .failing, 0, 2 },
        .{ "missing relation field", "demo4", &two_demo4, &.{"missing"}, .all, 0, 1 },
        .{ "existing, but non-relation type field", "demo4", &two_demo4, &.{"title"}, .all, 0, 1 },
        .{ "invalid/missing second level expand", "demo4", &two_demo4, &.{"rel_one_no_cascade.title"}, .all, 0, 1 },
        .{ "with nil fetchfunc", "users", &three_users, &.{"rel"}, .none, 2, 0 },
        .{ "expand normalizations", "demo4", &two_demo4, &normalizations, .all, 9, 0 },
        .{ "single expand", "users", &three_users, &.{"rel"}, .all, 2, 0 },
        .{ "maxExpandDepth reached", "demo4", &demo4_two, &too_deep, .all, 6, 0 },
        .{ "simple back single relation field expand (deprecated syntax)", "demo3", &demo3_one, &.{"demo4(rel_one_no_cascade_required)"}, .all, 1, 0 },
        .{ "simple back expand via single relation field", "demo3", &demo3_one, &.{"demo4_via_rel_one_no_cascade_required"}, .all, 1, 0 },
        .{ "nested back expand via single relation field", "demo3", &demo3_one, &.{"demo4_via_rel_one_no_cascade_required.self_rel_many.self_rel_many.self_rel_one"}, .all, 5, 0 },
        .{ "nested back expand via multiple relation field", "demo3", &demo3_one, &.{"demo4_via_rel_many_no_cascade_required.self_rel_many.rel_many_no_cascade_required.demo4_via_rel_many_no_cascade_required"}, .all, 7, 0 },
        .{ "expand multiple relations sharing a common path", "demo4", &demo4_two, &.{
            "rel_one_no_cascade",
            "rel_many_no_cascade",
            "self_rel_many.self_rel_one.rel_many_cascade",
            "self_rel_many.self_rel_one.rel_many_no_cascade_required",
        }, .all, 5, 0 },
    });
}

test "ExpandRecord" {
    try run(&.{
        .{ "empty expand", "demo4", &.{"i9naidtvr6qsgb4"}, &.{}, .all, 0, 0 },
        .{ "fetchFunc with error", "demo4", &.{"i9naidtvr6qsgb4"}, &self_two, .failing, 0, 2 },
        .{ "missing relation field", "demo4", &.{"i9naidtvr6qsgb4"}, &.{"missing"}, .all, 0, 1 },
        .{ "existing, but non-relation type field", "demo4", &.{"i9naidtvr6qsgb4"}, &.{"title"}, .all, 0, 1 },
        .{ "invalid/missing second level expand", "demo4", &demo4_two, &.{"rel_one_no_cascade.title"}, .all, 0, 1 },
        .{ "expand normalizations", "demo4", &demo4_two, &normalizations, .all, 8, 0 },
        .{ "no rels to expand", "users", &.{"oap640cot4yru2s"}, &.{"rel"}, .all, 0, 0 },
        .{ "maxExpandDepth reached", "demo4", &demo4_two, &too_deep, .all, 6, 0 },
        .{ "simple indirect expand via single relation field (deprecated syntax)", "demo3", &demo3_one, &.{"demo4(rel_one_no_cascade_required)"}, .all, 1, 0 },
        .{ "simple indirect expand via single relation field", "demo3", &demo3_one, &.{"demo4_via_rel_one_no_cascade_required"}, .all, 1, 0 },
        .{ "nested indirect expand via single relation field (deprecated syntax)", "demo3", &demo3_one, &.{"demo4(rel_one_no_cascade_required).self_rel_many.self_rel_many.self_rel_one"}, .all, 5, 0 },
        .{ "nested indirect expand via single relation field", "demo3", &demo3_one, &.{"demo4_via_rel_many_no_cascade_required.self_rel_many.rel_many_no_cascade_required.demo4_via_rel_many_no_cascade_required"}, .all, 7, 0 },
    });
}

test "BackRelationExpandSingeVsArrayResult" {
    var f: Fixture = try .init();
    defer f.deinit();
    const record = (try f.records("demo3", &.{"7nwo8tuiatetxdm"}))[0];

    var failed = try f.expander(.none).expandRecord(record, &.{"demo4_via_rel_one_cascade"});
    try testing.expectEqual(0, failed.count());
    try testing.expect(record.expanded.?.get("demo4_via_rel_one_cascade").? == .many);

    // A unique index, added to the cached collection of this test only.
    for (f.snapshot.all) |c| if (std.mem.eql(u8, c.name, "demo4")) {
        try c.indexes.append(f.snapshot.arena.allocator(), "create unique index idx_unique_expand on demo4 (rel_one_cascade)");
    };
    record.clearExpand();
    failed = try f.expander(.none).expandRecord(record, &.{"demo4_via_rel_one_cascade"});
    try testing.expectEqual(0, failed.count());
    try testing.expect(record.expanded.?.get("demo4_via_rel_one_cascade").? == .one);
}

// Go logs the queries; here the one fetch of the relation and its ids are checked.
test "ExpandRecordsQuerySkipDuplicatedIds" {
    var f: Fixture = try .init();
    defer f.deinit();
    const list = try f.records("demo1", &.{ "84nmscqy84lsi1t", "al1h9ijdeojtsjy" });
    const failed = try f.expander(.all).expandRecords(list, &.{"rel_many"});
    try testing.expectEqual(0, failed.count());
    try testing.expectEqual(1, f.calls);
    const expected = [_]Bytes{ "oap640cot4yru2s", "bgs820n361vj1qd", "4q1xlclmfloku33" };
    try testing.expectEqual(expected.len, f.last_ids.len);
    for (expected, f.last_ids) |want, got| try testing.expectEqualStrings(want, got);
}

test "expand with the view rules" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const guest: RequestInfo = .{};
    var rules: expand.ViewRuleFetch = .{ .app = f.t.app, .collections = f.snapshot, .request_info = &guest, .now = DateTime.parse("2026-01-01 00:00:00Z") };
    var expander = f.expander(.none);
    expander.fetch = rules.fetch();

    // demo4 and demo3 of the test data: a relation to a collection with a view rule that no guest passes.
    const list = try f.records("demo4", &two_demo4);
    var failed = try expander.expandRecords(list, &.{"rel_one_cascade"});
    try testing.expectEqual(0, failed.count());
    try testing.expectEqual(0, try f.count(list));

    const admin = try record_query.findAllRecords(f.t.app, a, f.snapshot.find("_superusers").?, &.{});
    const superuser: RequestInfo = .{ .auth = admin[0] };
    rules.request_info = &superuser;
    failed = try expander.expandRecords(list, &.{"rel_one_cascade"});
    try testing.expectEqual(0, failed.count());
    try testing.expect(try f.count(list) > 0);
}
