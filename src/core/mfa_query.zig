// Ported from: core/mfa_query.go
const std = @import("std");
const expression = @import("../db/expression.zig");
const App = @import("App.zig");
const Record = @import("Record.zig");
const common = @import("auth_origin_query.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const DateTime = @import("../tools/types/DateTime.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const collections = @import("collections.zig");
const record_query = @import("record_query.zig");
const model = @import("mfa_model.zig");
const Mfa = model.Mfa;

pub fn findAllByRecord(app: App, arena: Allocator, auth_record: *const Record) ![]const Mfa {
    return common.find(Mfa, app, arena, model.collection_name, &.{try common.ownedBy(arena, auth_record)}, -1);
}

pub fn findAllByCollection(app: App, arena: Allocator, collection_id: Bytes) ![]const Mfa {
    return common.find(Mfa, app, arena, model.collection_name, &.{try common.equals(arena, "collectionRef", collection_id)}, -1);
}

pub fn deleteAllByRecord(app: App, arena: Allocator, auth_record: *const Record) !void {
    return common.deleteAll(app, arena, try findAllByRecord(app, arena, auth_record));
}

pub fn findById(app: App, arena: Allocator, id: Bytes) !Mfa {
    return common.first(Mfa, app, arena, model.collection_name, &.{try common.equals(arena, "id", id)});
}

/// Deletes the expired ones of every auth collection, also of those where mfa is off.
pub fn deleteExpired(app: App, arena: Allocator, now: DateTime) !void {
    const collection = try collections.findByNameOrId(app, arena, model.collection_name);
    for (try collections.findAll(app, arena, &.{"auth"})) |auth| {
        const oldest = now.add(0 -| (auth.auth.mfa.duration *| std.time.ns_per_s));
        var buffer: [48]u8 = undefined;
        const items = try record_query.findAllRecords(app, arena, collection, &.{
            try common.equals(arena, "collectionRef", auth.id),
            .{ .raw = .{ .sql = "[[created]] < {:date}", .params = try arena.dupe(expression.Param, &.{
                expression.param("date", try arena.dupe(u8, oldest.string(&buffer))),
            }) } },
        });
        for (items) |record| {
            var failure: events.Failure = .{};
            try db.delete(app, arena, .{ .record = record }, &failure);
        }
    }
}

// Ported from: core/mfa_query_test.go
const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;
const proxy_test = @import("proxy_test.zig");

const Stub = struct {
    method: Bytes,
    date: DateTime,

    fn fill(item: Stub, m: Mfa) !void {
        try m.setMethod(item.method);
    }
};

/// tests.StubMFARecords, with `now` in place of the current time.
fn stub(t: *TestApp, now: DateTime) !void {
    const arena = t.arena.allocator();
    const at = struct {
        fn ago(time: DateTime, millis: i64) DateTime {
            return time.add(-millis * std.time.ns_per_ms);
        }
    }.ago;
    const old = at(now, 3_600_000);
    const stubs = [_]struct { Bytes, Bytes, Bytes, []const Stub }{
        .{ "_superusers", "test2@example.com", "superuser2", &.{
            .{ .method = "otp", .date = now },
            .{ .method = "otp", .date = old },
            .{ .method = "password", .date = at(now, 120_000) },
            .{ .method = "password", .date = at(now, 1) },
            .{ .method = "oauth2", .date = at(old, 1) },
        } },
        .{ "_superusers", "test3@example.com", "superuser3", &.{
            .{ .method = "oauth2", .date = at(now, 3) },
            .{ .method = "password", .date = at(now, 180_000) },
        } },
        .{ "users", "test@example.com", "user1", &.{.{ .method = "oauth2", .date = old }} },
    };
    for (stubs) |owner| {
        const record = try proxy_test.find(t, owner[0], owner[1]);
        for (owner[3], 0..) |item, i| {
            const m = try Mfa.init(t.app, arena);
            try m.record.set("id", .{ .text = try arena.print("{s}_{d}", .{ owner[2], i }) });
            try m.setRecordRef(record.id);
            try m.setCollectionRef(record.collection.id);
            try item.fill(m);
            try m.record.setRaw("created", .{ .date = item.date });
            var failure: events.Failure = .{};
            try db.saveNoValidate(t.app, arena, .{ .record = m.record }, &failure);
        }
    }
}

fn testNow() DateTime {
    return .parse("2026-01-02 12:00:00.000Z");
}

test "TestFindAllMFAsByRecord" {
    var t = try TestApp.init();
    defer t.deinit();
    try stub(&t, testNow());
    const cases = [_]struct { Bytes, Bytes, []const Bytes }{
        .{ "demo1", "84nmscqy84lsi1t", &.{} },
        .{ "_superusers", "test2@example.com", &.{ "superuser2_0", "superuser2_3", "superuser2_2", "superuser2_1", "superuser2_4" } },
        .{ "_superusers", "test4@example.com", &.{} },
        .{ "users", "test@example.com", &.{"user1_0"} },
    };
    for (cases) |case| {
        const record = try proxy_test.find(&t, case[0], case[1]);
        try proxy_test.expectIds(case[2], try findAllByRecord(t.app, t.arena.allocator(), record));
    }
}

test "TestFindAllMFAsByCollection" {
    var t = try TestApp.init();
    defer t.deinit();
    try stub(&t, testNow());
    const cases = [_]struct { Bytes, []const Bytes }{
        .{ "demo1", &.{} },
        .{ "_superusers", &.{ "superuser2_0", "superuser2_3", "superuser3_0", "superuser2_2", "superuser3_1", "superuser2_1", "superuser2_4" } },
        .{ "clients", &.{} },
        .{ "users", &.{"user1_0"} },
    };
    for (cases) |case| {
        const collection = try t.collection(case[0]);
        try proxy_test.expectIds(case[1], try findAllByCollection(t.app, t.arena.allocator(), collection.id));
    }
}

test "TestFindMFAsById" {
    var t = try TestApp.init();
    defer t.deinit();
    try stub(&t, testNow());
    const arena = t.arena.allocator();
    try testing.expectError(error.NoRows, findById(t.app, arena, ""));
    try testing.expectError(error.NoRows, findById(t.app, arena, "84nmscqy84lsi1t"));
    _ = try findById(t.app, arena, "superuser2_0");
    _ = try findById(t.app, arena, "superuser2_4");
    _ = try findById(t.app, arena, "user1_0");
}

test "TestDeleteAllMFAsByRecord" {
    const cases = [_]struct { Bytes, Bytes, []const Bytes }{
        .{ "demo1", "84nmscqy84lsi1t", &.{} },
        .{ "_superusers", "test2@example.com", &.{ "superuser2_0", "superuser2_1", "superuser2_3", "superuser2_2", "superuser2_4" } },
        .{ "_superusers", "test4@example.com", &.{} },
        .{ "users", "test@example.com", &.{"user1_0"} },
    };
    for (cases) |case| {
        var t = try TestApp.init();
        defer t.deinit();
        try stub(&t, testNow());
        const record = try proxy_test.find(&t, case[0], case[1]);
        var deleted: proxy_test.Deleted = .{};
        _ = try t.app.hooks().on_record_after_delete_success.bind(deleted.handler());
        try deleteAllByRecord(t.app, t.arena.allocator(), record);
        try deleted.expect(case[2]);
    }
}

test "TestDeleteExpiredMFAs: default test collections and a shorter duration" {
    for ([_]bool{ false, true }) |mock| {
        var t = try TestApp.init();
        defer t.deinit();
        const arena = t.arena.allocator();
        if (mock) {
            const superusers = try collections.findByNameOrId(t.app, arena, "_superusers");
            superusers.auth.mfa.duration = 60;
            var failure: events.Failure = .{};
            try db.save(t.app, arena, .{ .collection = superusers }, &failure);
        }
        // The default durations are compared with the time of the stubs.
        try stub(&t, testNow());
        var deleted: proxy_test.Deleted = .{};
        _ = try t.app.hooks().on_record_after_delete_success.bind(deleted.handler());
        try deleteExpired(t.app, arena, testNow());
        try deleted.expect(if (mock) &.{ "user1_0", "superuser2_1", "superuser2_2", "superuser2_4", "superuser3_1" } else &.{ "user1_0", "superuser2_1", "superuser2_4" });
    }
}
