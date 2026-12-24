// Ported from: core/collection_model_view_options_test.go and the cases of core/collection_model_test.go,
// collection_query_test.go and record_model_test.go (TestRecordValidate) that need saving or validation.
// The constructors, predicates and JSON are tested in Collection.zig. Not ported: TestCollectionSerializeNotModifyingCache, TestCollectionDBExport, and the query counts of the cached lookups.
const std = @import("std");
const testing = std.testing;
const table = @import("../db/table.zig");
const dbutils = @import("../tools/dbutils.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const collections = @import("collections.zig");
const checks = @import("collection_validate_test.zig");
const fields = @import("field.zig");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Record = @import("Record.zig");
const TestApp = @import("test_app.zig").TestApp;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

fn find(t: *TestApp, name: Bytes) !*Collection {
    return collections.findByNameOrId(t.app, t.arena.allocator(), name);
}

fn save(t: *TestApp, c: *Collection) !void {
    var failure: events.Failure = .{};
    const a = t.arena.allocator();
    db.save(t.app, a, .{ .collection = c }, &failure) catch |err| {
        std.debug.print("save {s}: {s}\n", .{ c.name, try db.describe(a, err, failure) });
        return err;
    };
}

fn viewOption(comptime select: Bytes) *const fn (App, Allocator) anyerror!*Collection {
    return struct {
        fn make(app: App, a: Allocator) anyerror!*Collection {
            const c = try checks.new(app, a, "view", "new_auth");
            c.view.view_query = select;
            return c;
        }
    }.make;
}

fn updatedView(app: App, a: Allocator) anyerror!*Collection {
    const c = try collections.findByNameOrId(app, a, "view2");
    c.view.view_query = "select demo1.id, text as example from demo1";
    return c;
}

test "view options of a collection" { // TestCollectionViewOptionsValidate
    try checks.runCases(&.{
        .{ .name = "empty query", .make = viewOption(""), .keys = &.{ "fields", "viewQuery" } },
        .{ .name = "invalid query", .make = viewOption("invalid"), .keys = &.{ "fields", "viewQuery" } },
        .{ .name = "missing id", .make = viewOption("select 1"), .keys = &.{ "fields", "viewQuery" } },
        .{ .name = "empty sample id", .make = viewOption("select '' as id"), .keys = &.{"viewQuery"} },
        .{ .name = "duplicated sample id", .make = viewOption("(select 'a' as id union all select 'a' as id union all select 'c' as id)"), .keys = &.{"viewQuery"} },
        .{ .name = "valid query", .make = viewOption("select demo1.id, text as example from demo1") },
        .{ .name = "update view query", .make = updatedView },
    });
}

test "collection deleting" { // TestCollectionDelete
    const Case = struct { name: Bytes, checked: bool = true, fails: bool };
    for ([_]Case{
        .{ .name = "", .fails = true },
        .{ .name = "_superusers", .fails = true },
        .{ .name = "demo1", .fails = true },
        .{ .name = "demo1", .checked = false, .fails = false },
        .{ .name = "view1", .fails = true },
        .{ .name = "view1", .checked = false, .fails = false },
        .{ .name = "view2", .checked = false, .fails = false },
    }) |case| {
        errdefer std.debug.print("case: {s} {}\n", .{ case.name, case.checked });
        var t: TestApp = try .init();
        defer t.deinit();
        const a = t.arena.allocator();
        const c = if (case.name.len == 0) try checks.new(t.app, a, "base", "test") else try find(&t, case.name);
        c.integrity_checks = case.checked;
        var failure: events.Failure = .{};
        const result = db.delete(t.app, a, .{ .collection = c }, &failure);
        if (case.fails) {
            if (result) |_| return error.TestExpectedError else |_| {}
        } else try result;
        if (!c.isNew()) {
            var lease = try t.app.reader();
            defer lease.release();
            try testing.expectEqual(case.fails, table.exists(lease.connection, c.name));
        }
        if (!case.fails) {
            const snapshot = try t.app.collections();
            defer snapshot.release();
            try testing.expect(snapshot.find(c.id) == null);
        }
    }
}

fn expectSynced(t: *TestApp, c: *const Collection, columns: []const Bytes) !void {
    const a = t.arena.allocator();
    var lease = try t.app.reader();
    defer lease.release();
    try testing.expect(c.id.len > 0);
    try testing.expect(!c.created.isZero());
    try testing.expect(!c.updated.isZero());
    try testing.expect(table.exists(lease.connection, c.name));
    const found = try table.columns(a, lease.connection, c.name);
    try testing.expectEqual(columns.len, found.len);
    for (found) |name| {
        for (columns) |column| {
            if (std.mem.eql(u8, column, name)) break;
        } else return error.TestUnexpectedColumn;
    }
    if (c.isView()) return;
    const indexes = try table.indexes(a, lease.connection, c.name);
    try testing.expectEqual(c.indexes.items.len, indexes.count());
    for (c.indexes.items) |raw| try testing.expect(indexes.contains((try dbutils.parseIndex(a, raw)).index_name));
}

fn addExample(t: *TestApp, c: *Collection) !void {
    const a = t.arena.allocator();
    try c.fields.add(a, .{ .text = .{ .name = "example" } });
    try c.addIndex(a, "test_save_idx", false, "example", "");
}

test "saving collections creates and changes their tables" { // TestCollectionSaveModel
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    var failure: events.Failure = .{};

    const invalid = try checks.new(t.app, a, "base", "!invalid");
    try addExample(&t, invalid);
    try testing.expectError(error.Validation, db.save(t.app, a, .{ .collection = invalid }, &failure));
    const renamed = try find(&t, "demo5");
    renamed.name = "demo1";
    renamed.fields.removeByName("file");
    try addExample(&t, renamed);
    try testing.expectError(error.Validation, db.save(t.app, a, .{ .collection = renamed }, &failure));

    const base = try checks.new(t.app, a, "base", "new_base");
    base.type = "";
    base.fields.removeByName("id");
    try addExample(&t, base);
    try save(&t, base);
    try expectSynced(&t, base, &.{ "id", "example" });

    const auth = try checks.new(t.app, a, "auth", "new_accounts");
    auth.fields.removeByName("id");
    auth.fields.removeByName("email");
    try auth.fields.add(a, .{ .text = .{ .name = "example" } });
    try auth.addIndex(a, "test_save_idx2", false, "example", "");
    try save(&t, auth);
    try expectSynced(&t, auth, &.{ "id", "email", "tokenKey", "password", "verified", "emailVisibility", "example" });

    const view = try checks.new(t.app, a, "view", "new_view");
    try view.fields.add(a, .{ .text = .{ .name = "ignored" } });
    view.view.view_query = "select 1 as id, 2 as example";
    try save(&t, view);
    try expectSynced(&t, view, &.{ "id", "example" });

    const oauth2 = try checks.new(t.app, a, "auth", "new_oauth2");
    oauth2.auth.oauth2.enabled = true;
    oauth2.auth.oauth2.mapped_fields = .{ .id = "missing", .name = "missing", .username = "missing", .avatar_url = "missing" };
    try save(&t, oauth2);
    try expectSynced(&t, oauth2, &.{ "id", "email", "emailVisibility", "password", "tokenKey", "verified" });
}

test "saving over existing collections" { // TestCollectionSaveModel, the updates
    const Case = struct { name: Bytes, renamed: Bytes = "", new_name: Bytes = "", columns: []const Bytes };
    for ([_]Case{
        .{ .name = "demo5", .renamed = "total", .new_name = "total_updated", .columns = &.{ "id", "select_one", "select_many", "rel_one", "rel_many", "total_updated", "created", "updated", "example" } },
        .{ .name = "clients", .renamed = "name", .new_name = "name_updated", .columns = &.{ "id", "email", "emailVisibility", "password", "tokenKey", "verified", "username", "name_updated", "created", "updated", "example" } },
    }) |case| {
        var t: TestApp = try .init();
        defer t.deinit();
        const c = try find(&t, case.name);
        c.fields.removeByName("file");
        c.fields.getByName(case.renamed).?.setName(case.new_name);
        try addExample(&t, c);
        try save(&t, c);
        try expectSynced(&t, c, case.columns);
    }
    var t: TestApp = try .init();
    defer t.deinit();
    const view = try find(&t, "view2");
    try view.fields.add(t.arena.allocator(), .{ .text = .{ .name = "example" } });
    view.view.view_query = "select 1 as id, 2 as example";
    try save(&t, view);
    try expectSynced(&t, view, &.{ "id", "example" });
}

test "a change of a collection updates the views that read it" { // TestCollectionSaveIndirectViewsUpdate
    var t: TestApp = try .init();
    defer t.deinit();
    const c = try find(&t, "demo1");
    c.fields.getByName("rel_many").?.relation.max_select = 1;
    c.fields.getByName("file_one").?.file.max_select = 10;
    try save(&t, c);
    const first = try find(&t, "view1");
    try testing.expectEqual(1, first.fields.getByName("rel_many").?.relation.max_select);
    try testing.expectEqual(10, first.fields.getByName("file_one").?.file.max_select);
    const second = try find(&t, "view2");
    try testing.expectEqual(1, second.fields.getByName("rel_many").?.relation.max_select);
}

test "the query of a view is wrapped when its id is not text" { // TestCollectionSaveViewWrapping
    const Case = struct { Bytes, ?Bytes };
    // null: the view has the query as written; else the columns of the wrapping select.
    for ([_]Case{
        .{ "select id, bool from demo1", null },
        .{ "select text as id, bool from demo1 limit 0", null },
        .{ "select rel_one as id, bool from demo1 limit 0", null },
        .{ "select select_many as id, bool from demo1 limit 0", null },
        .{ "select email as id, bool from demo1 limit 0", null },
        .{ "select datetime as id, bool from demo1 limit 0", null },
        .{ "select url as id, bool from demo1 limit 0", null },
        .{ "select bool as id, text as txt, url from demo1 limit 0", "CAST(`id` as TEXT) `id`,`txt`,`url`" },
        .{ "select text as txt, url, bool as id from demo1 limit 0", "`txt`,`url`,CAST(`id` as TEXT) `id`" },
        .{ "select json as id, text, url from demo1 limit 0", "CAST(`id` as TEXT) `id`,`text`,`url`" },
        .{ "select 1 as id", "CAST(`id` as TEXT) `id`" },
        .{ "select ('test') as id", "CAST(`id` as TEXT) `id`" },
        .{ "select cast('test' as text) as id", null },
    }) |case| {
        errdefer std.debug.print("query: {s}\n", .{case[0]});
        var t: TestApp = try .init();
        defer t.deinit();
        const a = t.arena.allocator();
        const c = try checks.new(t.app, a, "view", "test_wrapping");
        c.view.view_query = case[0];
        try save(&t, c);
        const expected = if (case[1]) |columns|
            try a.print("CREATE VIEW `test_wrapping` AS SELECT * FROM (SELECT {s} FROM ({s}))", .{ columns, case[0] })
        else
            try a.print("CREATE VIEW `test_wrapping` AS SELECT * FROM ({s})", .{case[0]});
        var lease = try t.app.reader();
        defer lease.release();
        const statement = try lease.connection.prepare("SELECT sql FROM sqlite_master WHERE type='view' AND name='test_wrapping'");
        defer statement.finish();
        try testing.expect(try statement.step());
        try testing.expectEqualStrings(expected, statement.column(0).text);
    }
}

test "saving renames the table of the indexes" { // TestCollectionSaveIndexesTableNameNormalization
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const c = try checks.new(t.app, a, "base", "new_test");
    try c.fields.add(a, .{ .text = .{ .name = "test" } });
    try c.indexes.appendSlice(a, &.{
        "create index `new_test_idx1` on `` (`test`) where 1=1",
        "create index `new_test_idx2` on `test` (`test`) where 1=2",
        "create index `new_test_idx3` on `someting_else` (`test`) where 1=3",
    });
    try save(&t, c);
    const stored = try find(&t, "new_test");
    try testing.expectEqual(3, stored.indexes.items.len);
    for (stored.indexes.items) |raw| try testing.expectEqualStrings("new_test", (try dbutils.parseIndex(a, raw)).table_name);
}

test "finding collections" { // TestFindAllCollections, TestFindCollectionByNameOrId, TestFindCollectionReferences
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    for ([_]struct { []const Bytes, usize }{
        .{ &.{}, 16 },                   .{ &.{""}, 16 },              .{ &.{"unknown"}, 0 },
        .{ &.{ "unknown", "auth" }, 4 }, .{ &.{ "auth", "view" }, 7 },
    }) |case| try testing.expectEqual(case[1], (try collections.findAll(t.app, a, case[0])).len);

    for ([_]Bytes{ "", "missing" }) |name| try testing.expectError(error.NoRows, collections.findByNameOrId(t.app, a, name));
    for ([_]Bytes{ "wsmn24bux7wo113", "demo1", "DEMO1" }) |name| _ = try collections.findByNameOrId(t.app, a, name);

    const demo3 = try find(&t, "demo3");
    const references = try collections.findReferences(a, try collections.findAll(t.app, a, &.{}), demo3.id, &.{ demo3.id, "", "" });
    try testing.expectEqual(1, references.len);
    try testing.expectEqualStrings("demo4", references[0].collection.name);
    try testing.expectEqual(8, references[0].fields.len);
}

test "record validation runs the validators of the fields" { // TestRecordValidate
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const c = try checks.new(t.app, a, "base", "validate_test");
    try c.fields.add(a, .{ .text = .{ .name = "f1", .min = 3 } });
    try c.fields.add(a, .{ .number = .{ .name = "f2", .required = true } });
    try save(&t, c);
    const record = try Record.init(a, testing.io, try find(&t, "validate_test"));
    record.id = "!invalid";

    const expect = struct {
        fn keys(app: App, arena: Allocator, target: *Record, expected: []const Bytes) !void {
            var failure: events.Failure = .{};
            db.validate(app, arena, .{ .record = target }, &failure) catch |err| if (err != error.Validation) return err;
            try checks.expectKeys(failure.errors, expected);
        }
    };
    try record.set("id", .{ .text = "!invalid" });
    try expect.keys(t.app, a, record, &.{ "id", "f2" });
    try record.set("f1", .{ .text = "a" });
    try expect.keys(t.app, a, record, &.{ "id", "f1", "f2" });
    try record.set("id", .{ .text = "b" ++ "bbbbbbbbbbbbbb" });
    try record.set("f1", .{ .text = "abc" });
    try record.set("f2", .{ .text = "1" });
    try expect.keys(t.app, a, record, &.{});
}

/// The cases of TestCollectionModelEventSync and TestRecordModelEventSync: what the handlers of one event change
/// is seen by those of the other. The types and errors of Go's strings are a, b, c and d here.
fn Sync(comptime kind: enum { record, collection }) type {
    const is_record = kind == .record;
    const Item = if (is_record) Record else Collection;
    const Event = if (is_record) events.RecordEvent else events.CollectionEvent;
    const Hook = if (is_record) events.RecordHook else events.CollectionHook;
    const name = @tagName(kind);
    const a: events.EventType = .create;
    const b: events.EventType = .update;
    const c: events.EventType = .delete;
    const d: events.EventType = .validate;

    return struct {
        items: [4]*Item,
        /// Whether the hook under test is an "after error" one.
        errors: bool = false,
        /// How many of the four checks of one trigger passed.
        passed: u32 = 0,

        const Self = @This();

        fn pk(item: *const Item) Bytes {
            return item.id;
        }

        fn check(s: *Self, ok: bool) void {
            if (ok) s.passed += 1;
        }

        fn modelHandler(ptr: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
            const s: *Self = @ptrCast(@alignCast(ptr.?));
            s.check(e.type == a and std.mem.eql(u8, e.model.pk(), pk(s.items[0])) and (!s.errors or e.err.? == error.A));
            // Go's handler drops the result too.
            chain.next() catch {};
            // The record of a model event is not replaced by the one of the record event.
            const last = s.items[if (is_record) 2 else 3];
            s.check(e.type == d and std.mem.eql(u8, e.model.pk(), pk(last)) and (!s.errors or e.err.? == error.D));
        }

        fn kindHandler(ptr: ?*anyopaque, e: *Event, chain: *Hook.Chain) anyerror!void {
            const s: *Self = @ptrCast(@alignCast(ptr.?));
            s.check(e.type == a and std.mem.eql(u8, pk(@field(e, name)), pk(s.items[0])) and (!s.errors or e.err.? == error.A));
            e.type = b;
            @field(e, name) = s.items[1];
            if (s.errors) e.err = error.B;
            chain.next() catch {};
            const seen = s.items[if (is_record) 1 else 2];
            s.check(e.type == c and std.mem.eql(u8, pk(@field(e, name)), pk(seen)) and (!s.errors or e.err.? == error.C));
            e.type = d;
            @field(e, name) = s.items[3];
            if (s.errors) e.err = error.D;
        }

        const Last = struct { s: *Self };

        fn final(last: Last, e: *events.ModelEvent) anyerror!void {
            const s = last.s;
            e.type = c;
            e.model = @unionInit(events.Model, name, s.items[2]);
            if (s.errors) e.err = error.C;
        }

        fn run(t: *TestApp, items: [4]*Item) !void {
            var s: Self = .{ .items = items };
            const arena = t.arena.allocator();
            inline for (events.Hooks.operations) |op| {
                const model_hook = &@field(t.app.hooks(), "on_model_" ++ op);
                _ = try @field(t.app.hooks(), "on_" ++ name ++ "_" ++ op).bind(.{ .ctx = &s, .priority = -999, .call = kindHandler });
                _ = try model_hook.bind(.{ .ctx = &s, .priority = -999, .call = modelHandler });
                s.errors = std.mem.endsWith(u8, op, "_error");
                s.passed = 0;
                var failure: events.Failure = .{};
                var event: events.ModelEvent = .{
                    .app = t.app,
                    .arena = arena,
                    .model = @unionInit(events.Model, name, items[0]),
                    .type = a,
                    .failure = &failure,
                    .err = if (s.errors) error.A else null,
                };
                try events.trigger(model_hook, arena, &event, try event.model.tags(arena), Last{ .s = &s }, final);
                testing.expectEqual(4, s.passed) catch |err| {
                    std.debug.print("case {s} {s}\n", .{ name, op });
                    return err;
                };
            }
        }
    };
}

test "TestCollectionModelEventSync" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    var items: [4]*Collection = undefined;
    for (&items, 0..) |*item, i| {
        item.* = try checks.new(t.app, arena, "base", try arena.print("sync_test_{d}", .{i}));
        try save(&t, item.*);
    }
    try Sync(.collection).run(&t, items);
}

test "TestRecordModelEventSync" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const demo = try find(&t, "demo3");
    var items: [4]*Record = undefined;
    for (&items, 0..) |*item, i| {
        item.* = try Record.init(arena, testing.io, demo);
        try item.*.set("title", .{ .text = try arena.print("sync_test_{d}", .{i}) });
        var failure: events.Failure = .{};
        try db.save(t.app, arena, .{ .record = item.* }, &failure);
    }
    try Sync(.record).run(&t, items);
}
