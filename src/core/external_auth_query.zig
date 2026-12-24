// Ported from: core/external_auth_query.go
const std = @import("std");
const expression = @import("../db/expression.zig");
const App = @import("App.zig");
const Record = @import("Record.zig");
const common = @import("auth_origin_query.zig");
const model = @import("external_auth_model.zig");
const ExternalAuth = model.ExternalAuth;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn findAllByRecord(app: App, arena: Allocator, auth_record: *const Record) ![]const ExternalAuth {
    return common.find(ExternalAuth, app, arena, model.collection_name, &.{try common.ownedBy(arena, auth_record)}, -1);
}

pub fn findAllByCollection(app: App, arena: Allocator, collection_id: Bytes) ![]const ExternalAuth {
    return common.find(ExternalAuth, app, arena, model.collection_name, &.{try common.equals(arena, "collectionRef", collection_id)}, -1);
}

/// The newest with a provider id that matches `where`.
pub fn findFirstByExpr(app: App, arena: Allocator, where: expression.Expression) !ExternalAuth {
    return common.first(ExternalAuth, app, arena, model.collection_name, &.{
        .{ .raw = .{ .sql = "NOT [[providerId]] = ''" } }, where,
    });
}

pub fn deleteAllByRecord(app: App, arena: Allocator, auth_record: *const Record) !void {
    return common.deleteAll(app, arena, try findAllByRecord(app, arena, auth_record));
}

// Ported from: core/external_auth_query_test.go
const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;
const proxy_test = @import("proxy_test.zig");

test "TestFindAllExternalAuthsByRecord" {
    var t = try TestApp.init();
    defer t.deinit();
    const cases = [_]struct { Bytes, Bytes, []const Bytes }{
        .{ "demo1", "84nmscqy84lsi1t", &.{} },
        .{ "_superusers", "test@example.com", &.{} },
        .{ "clients", "test@example.com", &.{"f1z5b3843pzc964"} },
        .{ "users", "test@example.com", &.{ "clmflokuq1xl341", "dlmflokuq1xl342" } },
        .{ "users", "test2@example.com", &.{} },
        .{ "users", "test3@example.com", &.{"5eto7nmys833164"} },
    };
    for (cases) |case| {
        const record = try proxy_test.find(&t, case[0], case[1]);
        try proxy_test.expectIds(case[2], try findAllByRecord(t.app, t.arena.allocator(), record));
    }
}

test "TestFindAllExternalAuthsByCollection" {
    var t = try TestApp.init();
    defer t.deinit();
    const cases = [_]struct { Bytes, []const Bytes }{
        .{ "demo1", &.{} },
        .{ "_superusers", &.{} },
        .{ "clients", &.{"f1z5b3843pzc964"} },
        .{ "users", &.{ "5eto7nmys833164", "clmflokuq1xl341", "dlmflokuq1xl342" } },
    };
    for (cases) |case| {
        const collection = try t.collection(case[0]);
        try proxy_test.expectIds(case[1], try findAllByCollection(t.app, t.arena.allocator(), collection.id));
    }
}

test "TestFindFirstExternalAuthByExpr" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const users = expression.field("collectionRef", "_pb_users_auth_");
    const cases = [_]struct { []const expression.Field, Bytes }{
        .{ &.{expression.field("collectionRef", "invalid")}, "" },
        .{ &.{users}, "5eto7nmys833164" },
        .{ &.{ users, expression.field("provider", "gitlab") }, "dlmflokuq1xl342" },
    };
    for (cases) |case| {
        const result = findFirstByExpr(t.app, arena, .{ .hash = case[0] });
        if (case[1].len == 0) {
            try testing.expectError(error.NoRows, result);
        } else try testing.expectEqualStrings(case[1], (try result).record.id);
    }
}

test "TestDeleteAllExternalAuthsByRecord" {
    const cases = [_]struct { Bytes, Bytes, []const Bytes }{
        .{ "demo1", "84nmscqy84lsi1t", &.{} },
        .{ "users", "test@example.com", &.{ "dlmflokuq1xl342", "clmflokuq1xl341" } },
        .{ "clients", "test@example.com", &.{"f1z5b3843pzc964"} },
        .{ "clients", "test2@example.com", &.{} },
    };
    for (cases) |case| {
        var t = try TestApp.init();
        defer t.deinit();
        const record = try proxy_test.find(&t, case[0], case[1]);
        var deleted: proxy_test.Deleted = .{};
        _ = try t.app.hooks().on_record_delete.bind(deleted.handler());
        try deleteAllByRecord(t.app, t.arena.allocator(), record);
        try deleted.expect(case[2]);
    }
}
