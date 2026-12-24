// Ported from: core/db_test.go, db_model_test.go, db_tx_test.go, record_model_superusers_test.go,
// collection_record_table_sync_test.go and the saving and deleting cases of record_model_test.go and
// collection_query_test.go
const std = @import("std");
const testing = std.testing;
const table = @import("../db/table.zig");
const db = @import("db.zig");
const events = @import("events.zig");
const collections = @import("collections.zig");
const record_query = @import("record_query.zig");
const collection_model = @import("collection_model.zig");
const sync = @import("collection_record_table_sync.zig");
const superusers = @import("record_model_superusers.zig");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Record = @import("Record.zig");
const TestApp = @import("test_app.zig").TestApp;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Env = struct {
    t: TestApp,
    failure: events.Failure = .{},

    fn init() !Env {
        return .{ .t = try .init() };
    }
    fn deinit(env: *Env) void {
        env.t.deinit();
    }
    fn a(env: *Env) Allocator {
        return env.t.arena.allocator();
    }
    fn collection(env: *Env, name: Bytes) !*Collection {
        return collections.findByNameOrId(env.t.app, env.a(), name);
    }
    fn new(env: *Env, name: Bytes) !*Record {
        return Record.init(env.a(), testing.io, try env.collection(name));
    }
    fn find(env: *Env, name: Bytes, id: Bytes) !*Record {
        return record_query.findRecordById(env.t.app, env.a(), try env.collection(name), id);
    }
    fn first(env: *Env, name: Bytes, key: Bytes, value: Bytes) !*Record {
        return record_query.findFirstRecordByData(env.t.app, env.a(), try env.collection(name), key, .{ .text = value });
    }
    fn save(env: *Env, record: *Record) !void {
        return db.save(env.t.app, env.a(), .{ .record = record }, &env.failure);
    }
    fn saveNoValidate(env: *Env, record: *Record) !void {
        return db.saveNoValidate(env.t.app, env.a(), .{ .record = record }, &env.failure);
    }
    fn delete(env: *Env, record: *Record) !void {
        return db.delete(env.t.app, env.a(), .{ .record = record }, &env.failure);
    }
    fn saveCollection(env: *Env, c: *Collection) !void {
        return db.save(env.t.app, env.a(), .{ .collection = c }, &env.failure);
    }
};

fn text(record: *Record, key: Bytes, value: Bytes) !void {
    try record.set(key, .{ .text = value });
}

fn expectFails(result: anyerror!void) !void {
    if (result) |_| return error.TestExpectedError else |_| {}
}

test "GenerateDefaultRandomId" { // TestGenerateDefaultRandomId
    const a = try db.generateDefaultRandomId(testing.io);
    const b = try db.generateDefaultRandomId(testing.io);
    try testing.expect(!std.mem.eql(u8, &a, &b));
    try testing.expectEqual(15, a.len);
}

const Mock = struct {
    id: Bytes = "",
    last: Bytes = "",

    pub fn tableName(_: *Mock) Bytes {
        return "_superusers";
    }
    pub fn pk(m: *Mock) Bytes {
        return m.id;
    }
    pub fn lastSavedPk(m: *Mock) Bytes {
        return m.last;
    }
    pub fn markAsNew(m: *Mock) void {
        m.last = "";
    }
    pub fn markAsNotNew(m: *Mock) void {
        m.last = m.id;
    }
    pub fn dbExport(_: *Mock, _: App, _: Allocator) ![]const @import("../db/expression.zig").Field {
        return &.{};
    }
};

fn failValidation(_: ?*anyopaque, _: *events.ModelEvent, _: *events.ModelHook.Chain) anyerror!void {
    return error.Test;
}

test "Validate and the pk methods of a custom model" { // TestValidate, TestBaseModel
    var env: Env = try .init();
    defer env.deinit();
    var mock: Mock = .{ .id = "test_id" };
    const model: events.Model = .{ .custom = .from(&mock) };
    try testing.expect(model.isNew());
    model.markAsNotNew();
    try testing.expectEqualStrings("test_id", model.lastSavedPk());
    model.markAsNew();
    try testing.expectEqualStrings("test_id", model.pk());
    try testing.expect(model.isNew());

    _ = try env.t.app.hooks().on_model_validate.bind(.{ .call = failValidation });
    try testing.expectError(error.Test, db.validate(env.t.app, env.a(), model, &env.failure));
}

/// How often each model hook ran, and whether an "after" one saw a transaction.
const Counts = struct {
    create: u32 = 0,
    update: u32 = 0,
    delete: u32 = 0,
    after_create: u32 = 0,
    after_update: u32 = 0,
    after_delete: u32 = 0,
    in_transaction: bool = false,

    fn bind(counts: *Counts, hooks: *events.Hooks) !void {
        inline for (.{ "create", "update", "delete" }) |op| {
            _ = try @field(hooks, "on_model_" ++ op).bind(.{ .ctx = counts, .call = count(op) });
            _ = try @field(hooks, "on_model_after_" ++ op ++ "_success").bind(.{ .ctx = counts, .call = count("after_" ++ op) });
        }
    }
    fn count(comptime member: Bytes) *const fn (?*anyopaque, *events.ModelEvent, *events.ModelHook.Chain) anyerror!void {
        return struct {
            fn call(ptr: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
                const counts: *Counts = @ptrCast(@alignCast(ptr.?));
                @field(counts, member) += 1;
                if (comptime std.mem.startsWith(u8, member, "after_")) counts.in_transaction = counts.in_transaction or e.app.isTransactional();
                return chain.next();
            }
        }.call;
    }
    fn expect(counts: Counts, expected: [6]u32) !void {
        try testing.expectEqual(expected, [6]u32{ counts.create, counts.update, counts.delete, counts.after_create, counts.after_update, counts.after_delete });
        try testing.expect(!counts.in_transaction);
    }
};

const Script = struct {
    env: *Env,
    existing: *Record,
    fail: bool,

    fn outer(s: Script, app: App) anyerror!void {
        try app.runInTransaction(s, inner);
    }
    fn inner(s: Script, app: App) anyerror!void {
        const a = s.env.a();
        const record = try Record.init(a, testing.io, s.existing.collection);
        try text(record, "email", "test_new1@example.com");
        try text(record, "password", "1234567890");
        try db.save(app, a, .{ .record = record }, &s.env.failure);
        try db.save(app, a, .{ .record = s.existing }, &s.env.failure);
        try db.save(app, a, .{ .record = s.existing }, &s.env.failure);
        try db.delete(app, a, .{ .record = record }, &s.env.failure);
        if (s.fail) return error.Test;
    }
};

test "hooks of a transaction" { // TestTransactionHooksCallsOnFailure, TestTransactionHooksCallsOnSuccess
    for ([_]bool{ true, false }) |fail| {
        var env: Env = try .init();
        defer env.deinit();
        var counts: Counts = .{};
        try counts.bind(env.t.app.hooks());
        const existing = try env.first("_superusers", "email", "test@example.com");
        const result = env.t.app.runInTransaction(Script{ .env = &env, .existing = existing, .fail = fail }, Script.outer);
        if (fail) try testing.expectError(error.Test, result) else try result;
        try counts.expect(if (fail) .{ 1, 2, 1, 0, 0, 0 } else .{ 1, 2, 1, 1, 2, 1 });
    }
}

const Nested = struct {
    env: *Env,
    record: *Record,
    fail: bool,

    fn outer(n: Nested, app: App) anyerror!void {
        try app.runInTransaction(n, inner);
    }
    fn inner(n: Nested, app: App) anyerror!void {
        try db.delete(app, n.env.a(), .{ .record = n.record }, &n.env.failure);
        if (n.fail) return error.Test;
    }
};

test "RunInTransaction" { // TestRunInTransaction
    var env: Env = try .init();
    defer env.deinit();
    for ([_]bool{ true, false }) |fail| {
        const record = try env.first("_superusers", "email", "test@example.com");
        const result = env.t.app.runInTransaction(Nested{ .env = &env, .record = record, .fail = fail }, Nested.outer);
        if (fail) try testing.expectError(error.Test, result) else try result;
        const found = env.first("_superusers", "email", "test@example.com");
        if (fail) _ = try found else try testing.expectError(error.NoRows, found);
    }
}

fn saveInOwnTransaction(_: ?*anyopaque, e: *events.RecordEvent, chain: *events.RecordHook.Chain) anyerror!void {
    const original = e.app;
    defer e.app = original;
    const Run = struct {
        e: *events.RecordEvent,
        chain: *events.RecordHook.Chain,
        fn run(r: @This(), app: App) anyerror!void {
            r.e.app = app;
            return r.chain.next();
        }
    };
    try original.runInTransaction(Run{ .e = e, .chain = chain }, Run.run);
}

fn countAfter(ptr: ?*anyopaque, e: *events.RecordEvent, chain: *events.RecordHook.Chain) anyerror!void {
    const calls: *u32 = @ptrCast(@alignCast(ptr.?));
    if (e.app.isTransactional()) return error.StillTransactional;
    calls.* += 1;
    _ = try record_query.findRecordById(e.app, e.arena, e.record.collection, "achvryl401bhse3");
    return chain.next();
}

test "transaction from an inner hook" { // TestTransactionFromInner{Create,Update,Delete}Hook
    var env: Env = try .init();
    defer env.deinit();
    const hooks = env.t.app.hooks();
    var calls: u32 = 0;
    inline for (.{ "create", "update", "delete" }) |op| {
        _ = try @field(hooks, "on_record_" ++ op ++ "_execute").bind(.{ .call = saveInOwnTransaction, .tags = &.{"demo2"} });
        _ = try @field(hooks, "on_record_after_" ++ op ++ "_success").bind(.{ .call = countAfter, .ctx = &calls, .tags = &.{"demo2"} });
    }
    const record = try env.new("demo2");
    try text(record, "title", "test_inner_tx");
    try env.save(record);
    try env.save(record);
    try env.delete(record);
    try testing.expectEqual(3, calls);
}

fn expectSaved(env: *Env, record: *Record) !void {
    try env.save(record);
    try testing.expect(record.id.len > 0);
    try testing.expect(!record.isNew());
    const refreshed = try record_query.findRecordById(env.t.app, env.a(), record.collection, record.id);
    var saved: std.Io.Writer.Allocating = .init(env.a());
    try record.writeJson(&saved.writer);
    var loaded: std.Io.Writer.Allocating = .init(env.a());
    try refreshed.writeJson(&loaded.writer);
    try testing.expectEqualStrings(loaded.written(), saved.written());
}

test "record save" { // TestRecordSave
    // A new app for each case, as in Go.
    for (0..7) |case| {
        var env: Env = try .init();
        defer env.deinit();
        errdefer std.debug.print("case {d}: {s} {s}\n", .{ case, env.failure.message, env.failure.errors.render(env.a()) catch "" });
        switch (case) {
            0 => try expectFails(env.save(try env.new("demo2"))),
            1 => {
                const record = try env.first("demo2", "title", "test1");
                try text(record, "title", "");
                try expectFails(env.save(record));
            },
            2 => {
                const record = try env.new("demo2");
                try text(record, "title", "new_test");
                try expectSaved(&env, record);
            },
            3 => {
                const record = try env.new("nologin");
                try text(record, "email", "test_new@example.com");
                try text(record, "password", "1234567890");
                try expectSaved(&env, record);
            },
            4 => {
                const record = try env.new("view2");
                try record.set("state", .{ .bool = true });
                try expectFails(env.save(record));
            },
            5 => {
                const record = try env.first("demo2", "title", "test1");
                try text(record, "title", "test_new");
                try expectSaved(&env, record);
            },
            else => {
                const record = try env.first("nologin", "email", "test@example.com");
                try text(record, "name", "test_new");
                try text(record, "email", "test_new@example.com");
                try expectSaved(&env, record);
            },
        }
    }
}

test "a failed unique index is a validation error" {
    var env: Env = try .init();
    defer env.deinit();
    const record = try env.new("nologin");
    try text(record, "email", "test@example.com");
    try text(record, "password", "1234567890");
    try testing.expectError(error.Validation, env.save(record));
    try testing.expectEqualStrings("email: Value must be unique.", try env.failure.errors.render(env.a()));
    try testing.expect(record.isNew());
}

test "record id from another collection" { // TestRecordSaveIdFromOtherCollection
    var env: Env = try .init();
    defer env.deinit();
    const r1 = try env.new("demo2");
    try text(r1, "title", "test_new");
    try text(r1, "id", "mk5fmymtx4wsprk");
    try env.save(r1);

    const r2 = try env.new("nologin");
    try text(r2, "email", "test_new@example.com");
    try text(r2, "password", "1234567890");
    try text(r2, "id", "gk390qegs4y47wn");
    try testing.expectError(error.Validation, env.save(r2));
    try text(r2, "id", "aaaaaaaaaaaaaaa");
    try env.save(r2);
}

test "changed id without validation" { // TestRecordSaveIdUpdateNoValidation
    var env: Env = try .init();
    defer env.deinit();
    const record = try env.find("demo3", "7nwo8tuiatetxdm");
    try text(record, "id", "aaaaaaaaaaaaaaa");
    try expectFails(env.saveNoValidate(record));
    try text(record, "id", record.last_saved_pk);
    try env.saveNoValidate(record);
}

test "token key refresh" { // TestRecordSaveWithAutoTokenKeyRefresh
    var env: Env = try .init();
    defer env.deinit();
    const Case = struct { Bytes, Bytes, bool };
    for ([_]Case{ .{ "name", "example", false }, .{ "password", "1234567890", true }, .{ "email", "test_update@example.com", true } }) |s| {
        const record = try env.first("nologin", "email", "test@example.com");
        const before = try env.a().dupe(u8, try record.tokenKey());
        try text(record, s[0], s[1]);
        try env.save(record);
        try testing.expectEqual(s[2], !std.mem.eql(u8, before, try record.tokenKey()));
    }
}

test "record delete" { // TestRecordDelete
    var env: Env = try .init();
    defer env.deinit();
    try expectFails(env.delete(try env.new("demo2")));
    const view = try env.find("view2", "84nmscqy84lsi1t");
    try expectFails(env.delete(view));
    _ = try env.find("view2", "84nmscqy84lsi1t");

    // The external auths go with their own hooks, which are not ported.
    try env.delete(try env.find("users", "4q1xlclmfloku33"));
    try testing.expectError(error.NoRows, env.find("users", "4q1xlclmfloku33"));

    // Part of a required relation without cascade.
    try testing.expectError(error.RequiredReference, env.delete(try env.find("demo3", "7nwo8tuiatetxdm")));
    _ = try env.find("demo3", "7nwo8tuiatetxdm");

    try env.delete(try env.find("users", "oap640cot4yru2s"));
    try testing.expectError(error.NoRows, env.find("users", "oap640cot4yru2s"));
    try testing.expectError(error.NoRows, env.find("demo1", "84nmscqy84lsi1t"));
}

test "cascade through a self referencing multiple relation" { // TestRecordDeleteWithMultipleRelationCascade
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    var c = try Collection.init(a, testing.io, "base", "test", "");
    try env.saveCollection(&c);
    c.fields.getByName("id").?.text.min = 1;
    try c.fields.add(a, .{ .relation = .{ .name = "rels", .collection_id = c.id, .max_select = 99, .cascade_delete = true } });
    try env.saveCollection(&c);

    const data = [_]struct { Bytes, []const Bytes }{ .{ "a", &.{} }, .{ "b", &.{"a"} }, .{ "c", &.{ "a", "b" } }, .{ "d", &.{} }, .{ "e", &.{ "c", "d" } } };
    for (data) |d| {
        const record = try env.new("test");
        try text(record, "id", d[0]);
        try record.set("rels", .{ .list = d[1] });
        try env.saveNoValidate(record);
    }
    try env.delete(try env.find("test", "a"));

    const left = try record_query.findAllRecords(env.t.app, a, try env.collection("test"), &.{});
    try testing.expectEqual(2, left.len);
    for (left) |record| {
        const rels = try record.getStringSlice("rels");
        if (std.mem.eql(u8, record.id, "d")) {
            try testing.expectEqual(0, rels.len);
        } else {
            try testing.expectEqualStrings("e", record.id);
            try testing.expectEqual(1, rels.len);
            try testing.expectEqualStrings("d", rels[0]);
        }
    }
}

const Batch = struct {
    env: *Env,

    // In one transaction, which Go does not need for 9000 saves.
    fn insert(b: Batch, app: App) anyerror!void {
        const env = b.env;
        const a = env.a();
        const c1 = try env.collection("c1");
        const c2 = try env.collection("c2");
        const c3 = try env.collection("c3");
        for ([_]Bytes{ "a", "b" }) |id| {
            const record = try Record.init(a, testing.io, c1);
            try text(record, "id", id);
            try text(record, "rel", "a");
            try db.saveNoValidate(app, a, .{ .record = record }, &env.failure);
        }
        for (0..4500) |_| {
            const r2 = try Record.init(a, testing.io, c2);
            try r2.set("rel", .{ .list = &.{ "a", "b" } });
            try db.saveNoValidate(app, a, .{ .record = r2 }, &env.failure);
            const r3 = try Record.init(a, testing.io, c3);
            try text(r3, "rel", "a");
            try db.saveNoValidate(app, a, .{ .record = r3 }, &env.failure);
        }
        const same = try Record.init(a, testing.io, c3);
        try text(same, "rel", "a");
        try text(same, "id", "a");
        try db.saveNoValidate(app, a, .{ .record = same }, &env.failure);
    }
};

test "cascade in batches" { // TestRecordDeleteBatchProcessing
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    const Def = struct { Bytes, i64, bool, bool };
    for ([_]Def{ .{ "c1", 1, false, true }, .{ "c2", 10, false, true }, .{ "c3", 1, true, false } }) |d| {
        var c = try Collection.init(a, testing.io, "base", d[0], d[0]);
        if (d[3]) try c.fields.add(a, .{ .text = .{ .name = "text" } });
        try c.fields.add(a, .{ .relation = .{ .name = "rel", .collection_id = "c1", .max_select = d[1], .cascade_delete = d[2] } });
        try db.saveNoValidate(env.t.app, a, .{ .collection = &c }, &env.failure);
    }
    try env.t.app.runInTransaction(Batch{ .env = &env }, Batch.insert);

    try env.delete(try env.find("c1", "a"));
    try testing.expectError(error.NoRows, env.find("c1", "a"));
    try testing.expectEqualStrings("", try (try env.find("c1", "b")).getString("rel"));
    const c2 = try record_query.findAllRecords(env.t.app, a, try env.collection("c2"), &.{});
    try testing.expectEqual(4500, c2.len);
    for (c2) |record| {
        const ids = try record.getStringSlice("rel");
        try testing.expectEqual(1, ids.len);
        try testing.expectEqualStrings("b", ids[0]);
    }
    try testing.expectEqual(0, try record_query.countRecords(env.t.app, a, try env.collection("c3"), &.{}));
}

test "superusers" { // TestRecordIsSuperUser and the hooks
    var env: Env = try .init();
    defer env.deinit();
    try testing.expect(!superusers.isSuperuser(try env.find("demo1", "84nmscqy84lsi1t")));
    try testing.expect(!superusers.isSuperuser(try env.first("users", "email", "test@example.com")));
    try testing.expect(superusers.isSuperuser(try env.first("_superusers", "email", "test@example.com")));

    const record = try env.new("_superusers");
    try text(record, "email", "new@example.com");
    try text(record, "password", "1234567890");
    try env.save(record);
    try testing.expect(record.verified());

    const all = try record_query.findAllRecords(env.t.app, env.a(), record.collection, &.{});
    for (all[1..]) |other| try env.delete(other);
    try testing.expectError(error.BadRequest, env.delete(all[0]));
    try testing.expectEqualStrings("You can't delete the only existing superuser", env.failure.message);
}

fn expectTable(env: *Env, name: Bytes, expected: []const Bytes, index_count: usize) !void {
    var lease = try env.t.app.reader();
    defer lease.release();
    const columns = try table.columns(env.a(), lease.connection, name);
    errdefer for (columns) |column| std.debug.print("{s} ", .{column});
    try testing.expectEqual(expected.len, columns.len);
    for (expected) |column| {
        for (columns) |found| {
            if (std.mem.eql(u8, found, column)) break;
        } else return error.MissingColumn;
    }
    const indexes = try table.indexes(env.a(), lease.connection, name);
    try testing.expectEqual(index_count, indexes.count());
}

test "SyncRecordTableSchema" { // TestSyncRecordTableSchema
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    const old = try env.collection("demo2");
    var updated = try env.collection("demo2");
    updated.name = "demo_renamed";
    updated.fields.removeByName("active");
    try updated.fields.add(a, .{ .email = .{ .name = "new_field" } });
    try updated.fields.add(a, .{ .email = .{ .id = updated.fields.getByName("title").?.id(), .name = "title_renamed" } });
    updated.indexes = .empty;
    try updated.indexes.append(a, "create index idx_title_renamed on anything (title_renamed)");
    updated.shape = .empty;

    var base = try Collection.init(a, testing.io, "base", "new_base", "");
    try base.fields.add(a, .{ .text = .{ .name = "test" } });
    var auth = try Collection.init(a, testing.io, "auth", "new_auth", "");
    try auth.fields.add(a, .{ .text = .{ .name = "test" } });
    try auth.addIndex(a, "idx_auth_test", false, "email, id", "");

    const Case = struct { new: *const Collection, old: ?*const Collection, columns: []const Bytes, indexes: usize };
    for ([_]Case{
        .{ .new = &base, .old = null, .columns = &.{ "id", "test" }, .indexes = 0 },
        .{ .new = &auth, .old = null, .columns = &.{ "id", "test", "email", "verified", "emailVisibility", "tokenKey", "password" }, .indexes = 3 },
        .{ .new = old, .old = old, .columns = &.{ "id", "created", "updated", "title", "active" }, .indexes = 3 },
        .{ .new = updated, .old = old, .columns = &.{ "id", "created", "updated", "title_renamed", "new_field" }, .indexes = 1 },
    }) |s| {
        try sync.syncRecordTableSchema(env.t.app, a, s.new, s.old, &env.failure);
        try expectTable(&env, s.new.name, s.columns, s.indexes);
    }
}

fn viewCount(env: *Env) !i64 {
    var lease = try env.t.app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare("SELECT count(*) FROM sqlite_master WHERE sql is not null AND type='view'");
    defer statement.finish();
    _ = try statement.step();
    return statement.column(0).integer;
}

test "single and multiple values normalization" { // TestSingleVsMultipleValuesNormalization
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    const c = try env.collection("demo1");
    const before = try viewCount(&env);
    c.fields.getByName("select_one").?.select.max_select = 2;
    c.fields.getByName("select_many").?.select.max_select = 1;
    c.fields.getByName("file_one").?.file.max_select = 2;
    c.fields.getByName("file_many").?.file.max_select = 1;
    c.fields.getByName("rel_one").?.relation.max_select = 2;
    c.fields.getByName("rel_many").?.relation.max_select = 1;
    try c.fields.add(a, .{ .select = .{ .name = "new_multiple", .values = &.{ "a", "b", "c" }, .max_select = 3 } });
    try env.saveCollection(c);
    try testing.expectEqual(before, try viewCount(&env));

    const names = [_]Bytes{ "select_one", "select_many", "file_one", "file_many", "rel_one", "rel_many", "new_multiple" };
    var lease = try env.t.app.reader();
    defer lease.release();
    const info = try table.info(a, lease.connection, c.name);
    for (names, [_]Bytes{ "'[]'", "''", "'[]'", "''", "'[]'", "''", "'[]'" }) |name, default| {
        for (info) |column| {
            if (!std.mem.eql(u8, column.name, name)) continue;
            try testing.expectEqualStrings(default, column.default_value.?);
            break;
        } else return error.MissingColumn;
    }
    const Row = struct { Bytes, [7]Bytes };
    for ([_]Row{
        .{ "imy661ixudk5izi", .{ "[]", "", "[]", "", "[]", "", "[]" } },
        .{ "al1h9ijdeojtsjy", .{ "[\"optionB\"]", "optionB", "[\"300_Jsjq7RdBgA.png\"]", "", "[\"84nmscqy84lsi1t\"]", "oap640cot4yru2s", "[]" } },
        .{ "84nmscqy84lsi1t", .{ "[\"optionB\"]", "optionC", "[\"test_d61b33QdDU.txt\"]", "test_tC1Yc87DfC.txt", "[]", "oap640cot4yru2s", "[]" } },
    }) |row| {
        const statement = try lease.connection.prepare("SELECT select_one, select_many, file_one, file_many, rel_one, rel_many, new_multiple FROM demo1 WHERE id = ?");
        defer statement.finish();
        try statement.bindAll(&.{.{ .text = row[0] }});
        try testing.expect(try statement.step());
        for (row[1], 0..) |expected, i| try testing.expectEqualStrings(expected, statement.column(i).text);
    }
}

test "an index without a table name" { // TestDropIndexWithoutTableName
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    const proper = "CREATE INDEX `new_test_idx2` ON `new_test` (`test`)";
    var c = try Collection.init(a, testing.io, "base", "new_test", "");
    try c.fields.add(a, .{ .text = .{ .name = "test" } });
    try c.indexes.append(a, proper);
    try env.saveCollection(&c);
    // Behind the back of the hooks.
    try env.t.app.exec("UPDATE _collections SET indexes = ? WHERE id = ?", &.{
        .{ .text = "[\"CREATE INDEX `new_test_idx2` ON `` (`test`)\"]" }, .{ .text = c.id },
    }, null);
    try env.t.app.reloadCollections();
    try env.saveCollection(try env.collection("new_test"));
    const saved = try env.collection("new_test");
    try testing.expectEqual(1, saved.indexes.items.len);
    try testing.expectEqualStrings(proper, saved.indexes.items[0]);
}

const Uncommitted = struct {
    env: *Env,
    outside: App,

    fn run(u: Uncommitted, app: App) anyerror!void {
        var c = try Collection.init(u.env.a(), testing.io, "base", "uncommitted", "");
        try db.saveNoValidate(app, u.env.a(), .{ .collection = &c }, &u.env.failure);
        const mine = try app.collections();
        defer mine.release();
        try testing.expect(mine.find("uncommitted") != null);
        const theirs = try u.outside.collections();
        defer theirs.release();
        try testing.expect(theirs.find("uncommitted") == null);
    }
};

test "only the transaction sees its uncommitted collections" {
    var env: Env = try .init();
    defer env.deinit();
    (try env.t.app.collections()).release();
    try env.t.app.runInTransaction(Uncommitted{ .env = &env, .outside = env.t.app }, Uncommitted.run);
    const after = try env.t.app.collections();
    defer after.release();
    try testing.expect(after.find("uncommitted") != null);
}

test "IsCollectionNameUnique" { // TestIsCollectionNameUnique
    var env: Env = try .init();
    defer env.deinit();
    const Case = struct { Bytes, Bytes, bool };
    for ([_]Case{ .{ "", "", false }, .{ "demo1", "", false }, .{ "Demo1", "", false }, .{ "new", "", true }, .{ "demo1", "wsmn24bux7wo113", true } }) |s| {
        try testing.expectEqual(s[2], collection_model.isNameUnique(env.t.app, env.a(), s[0], &.{s[1]}));
    }
}

test "TruncateCollection" { // TestFindCollectionTruncate, without the files
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    try expectFails(collection_model.truncate(env.t.app, a, try env.collection("view2"), &env.failure));
    const demo3 = try env.collection("demo3");
    const total = try record_query.countRecords(env.t.app, a, demo3, &.{});
    try expectFails(collection_model.truncate(env.t.app, a, demo3, &env.failure));
    try testing.expectEqual(total, try record_query.countRecords(env.t.app, a, demo3, &.{}));
    const demo5 = try env.collection("demo5");
    for (0..2) |_| {
        try collection_model.truncate(env.t.app, a, demo5, &env.failure);
        try testing.expectEqual(0, try record_query.countRecords(env.t.app, a, demo5, &.{}));
    }
}

test "collection delete" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    const system = try env.collection("_superusers");
    try testing.expectError(error.SystemCollection, db.delete(env.t.app, a, .{ .collection = system }, &env.failure));
    const referenced = try env.collection("demo3");
    try testing.expectError(error.CollectionReferenced, db.delete(env.t.app, a, .{ .collection = referenced }, &env.failure));
}

fn failAfterError(_: ?*anyopaque, e: *events.ModelEvent, _: *events.ModelHook.Chain) anyerror!void {
    e.failure.message = "the hook failed too";
    return error.Test;
}

test "the error of an after error hook is joined to the one of the save" {
    var env: Env = try .init();
    defer env.deinit();
    _ = try env.t.app.hooks().on_model_after_create_error.bind(.{ .call = failAfterError });
    var c = try Collection.init(env.a(), testing.io, "base", "demo1", "");
    try testing.expectError(error.Constraint, db.saveNoValidate(env.t.app, env.a(), .{ .collection = &c }, &env.failure));
    try testing.expect(std.mem.endsWith(u8, env.failure.message, "\nthe hook failed too"));
    try testing.expect(env.failure.message.len > "\nthe hook failed too".len);
}

const Failing = struct {
    message: Bytes,

    fn call(ptr: ?*anyopaque, e: *events.RecordEvent, _: *events.RecordHook.Chain) anyerror!void {
        const f: *const Failing = @ptrCast(@alignCast(ptr.?));
        e.failure.message = f.message;
        return error.Test;
    }
};

const Saving = struct {
    env: *Env,
    record: *Record,
    fail: bool,

    fn run(s: Saving, app: App) anyerror!void {
        try db.save(app, s.env.a(), .{ .record = s.record }, &s.env.failure);
        if (s.fail) {
            s.env.failure.message = "rolled back";
            return error.Own;
        }
    }
};

test "the errors of the hooks after a transaction are joined to its own" {
    for ([_]bool{ false, true }) |fail| {
        var env: Env = try .init();
        defer env.deinit();
        const record = try env.first("_superusers", "email", "test@example.com");
        var first: Failing = .{ .message = "first" };
        const hook = if (fail) &env.t.app.hooks().on_record_after_update_error else &env.t.app.hooks().on_record_after_update_success;
        _ = try hook.bind(.{ .ctx = &first, .call = Failing.call });
        var app = env.t.app;
        app.report = &env.failure;
        const result = app.runInTransaction(Saving{ .env = &env, .record = record, .fail = fail }, Saving.run);
        try testing.expectError(if (fail) error.Own else error.Test, result);
        try testing.expectEqualStrings(if (fail)
            "rolled back\ntransaction afterFunc errors: first"
        else
            "transaction afterFunc errors: first", env.failure.message);
    }
}

test "the error of an after success hook of a delete, which has its own transaction" {
    var env: Env = try .init();
    defer env.deinit();
    var failing: Failing = .{ .message = "after delete" };
    _ = try env.t.app.hooks().on_record_after_delete_success.bind(.{ .ctx = &failing, .call = Failing.call });
    const record = try env.first("users", "email", "test@example.com");
    try testing.expectError(error.Test, env.delete(record));
    // The user's refs are deleted in the delete's transaction, so each of them fails once after it.
    try testing.expect(std.mem.startsWith(u8, env.failure.message, "transaction afterFunc errors: after delete\nafter delete"));
}

test "the records that point at an auth record go with it" { // recordRefHooks
    var env: Env = try .init();
    defer env.deinit();
    const user = try env.first("users", "email", "test@example.com");
    const names = [_]Bytes{ "_externalAuths", "_authOrigins", "_mfas", "_otps" };
    var before: usize = 0;
    for (names) |name| before += (try refsOf(&env, name, user.id)).len;
    try testing.expect(before > 0);
    try env.delete(user);
    for (names) |name| try testing.expectEqual(0, (try refsOf(&env, name, user.id)).len);
}

fn refsOf(env: *Env, name: Bytes, id: Bytes) ![]const *Record {
    const expression = @import("../db/expression.zig");
    return record_query.findAllRecords(env.t.app, env.a(), try env.collection(name), &.{
        .{ .hash = &.{expression.field("recordRef", id)} },
    });
}
