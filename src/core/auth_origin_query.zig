// Ported from: core/auth_origin_query.go
const std = @import("std");
const expression = @import("../db/expression.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const collections = @import("collections.zig");
const record_query = @import("record_query.zig");
const model = @import("auth_origin_model.zig");
const App = @import("App.zig");
const Record = @import("Record.zig");
const AuthOrigin = model.AuthOrigin;
const Expression = expression.Expression;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// The records of a system collection that match, the newest first, as proxies.
pub fn find(comptime T: type, app: App, arena: Allocator, name: Bytes, where: []const Expression, limit: i64) ![]const T {
    const collection = try collections.findByNameOrId(app, arena, name);
    var select = try record_query.recordQuery(arena, collection);
    for (where) |e| try select.andWhere(arena, e);
    try select.andOrderBy(arena, &.{"created DESC"});
    select.limit = limit;
    const records = try record_query.all(app, arena, collection, select);
    const result = try arena.alloc(T, records.len);
    for (result, records) |*to, record| to.* = .{ .record = record };
    return result;
}

pub fn first(comptime T: type, app: App, arena: Allocator, name: Bytes, where: []const Expression) !T {
    const found = try find(T, app, arena, name, where, 1);
    return if (found.len > 0) found[0] else error.NoRows;
}

/// Deletes each, and reports the first failure.
pub fn deleteAll(app: App, arena: Allocator, items: anytype) !void {
    var failed: ?anyerror = null;
    for (items) |item| {
        var failure: events.Failure = .{};
        db.delete(app, arena, .{ .record = item.record }, &failure) catch |err| {
            if (failed == null) failed = err;
        };
    }
    if (failed) |err| return err;
}

/// HashExp of the collection and record of `auth_record`.
pub fn ownedBy(arena: Allocator, auth_record: *const Record) !Expression {
    return .{ .hash = try arena.dupe(expression.Field, &.{
        expression.field("collectionRef", auth_record.collection.id),
        expression.field("recordRef", auth_record.id),
    }) };
}

pub fn equals(arena: Allocator, name: Bytes, value: Bytes) !Expression {
    return .{ .hash = try arena.dupe(expression.Field, &.{expression.field(name, value)}) };
}

pub fn findAllByRecord(app: App, arena: Allocator, auth_record: *const Record) ![]const AuthOrigin {
    return find(AuthOrigin, app, arena, model.collection_name, &.{try ownedBy(arena, auth_record)}, -1);
}

pub fn findAllByCollection(app: App, arena: Allocator, collection_id: Bytes) ![]const AuthOrigin {
    return find(AuthOrigin, app, arena, model.collection_name, &.{try equals(arena, "collectionRef", collection_id)}, -1);
}

pub fn findById(app: App, arena: Allocator, id: Bytes) !AuthOrigin {
    return first(AuthOrigin, app, arena, model.collection_name, &.{try equals(arena, "id", id)});
}

pub fn findByRecordAndFingerprint(app: App, arena: Allocator, auth_record: *const Record, fingerprint: Bytes) !AuthOrigin {
    return first(AuthOrigin, app, arena, model.collection_name, &.{
        try ownedBy(arena, auth_record), try equals(arena, "fingerprint", fingerprint),
    });
}

pub fn deleteAllByRecord(app: App, arena: Allocator, auth_record: *const Record) !void {
    return deleteAll(app, arena, try findAllByRecord(app, arena, auth_record));
}

// Ported from: core/auth_origin_query_test.go
const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;
const proxy_test = @import("proxy_test.zig");

const superuser_ids = [_]Bytes{ "5798yh833k6w6w0", "ic55o70g4f8pcl4", "dmy260k6ksjr4ib" };
const by_record = [_]struct { Bytes, Bytes, []const Bytes }{
    .{ "demo1", "84nmscqy84lsi1t", &.{} },
    .{ "_superusers", "test2@example.com", &superuser_ids },
    .{ "_superusers", "test4@example.com", &.{} },
    .{ "clients", "test@example.com", &.{"9r2j0m74260ur8i"} },
};

test "TestFindAllAuthOriginsByRecord" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    for (by_record) |case| {
        const record = try proxy_test.find(&t, case[0], case[1]);
        try proxy_test.expectIds(case[2], try findAllByRecord(t.app, arena, record));
    }
}

test "TestFindAllAuthOriginsByCollection" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const cases = [_]struct { Bytes, []const Bytes }{
        .{ "demo1", &.{} },
        .{ "_superusers", &.{ "5798yh833k6w6w0", "ic55o70g4f8pcl4", "dmy260k6ksjr4ib", "5f29jy38bf5zm3f" } },
        .{ "clients", &.{"9r2j0m74260ur8i"} },
    };
    for (cases) |case| {
        const collection = try t.collection(case[0]);
        try proxy_test.expectIds(case[1], try findAllByCollection(t.app, arena, collection.id));
    }
}

test "TestFindAuthOriginById" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    for ([_]Bytes{ "", "84nmscqy84lsi1t" }) |id| try testing.expectError(error.NoRows, findById(t.app, arena, id));
    const found = try findById(t.app, arena, "9r2j0m74260ur8i");
    try testing.expectEqualStrings("9r2j0m74260ur8i", found.record.id);
}

test "TestFindAuthOriginByRecordAndFingerprint" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const cases = [_]struct { Bytes, Bytes, Bytes, Bytes }{
        .{ "demo1", "84nmscqy84lsi1t", "6afbfe481c31c08c55a746cccb88ece0", "" },
        .{ "_superusers", "test2@example.com", "", "" },
        .{ "_superusers", "test2@example.com", "abc", "" },
        .{ "_superusers", "test2@example.com", "22bbbcbed36e25321f384ccf99f60057", "dmy260k6ksjr4ib" },
        .{ "_superusers", "test2@example.com", "6afbfe481c31c08c55a746cccb88ece0", "ic55o70g4f8pcl4" },
    };
    for (cases) |case| {
        const record = try proxy_test.find(&t, case[0], case[1]);
        const result = findByRecordAndFingerprint(t.app, arena, record, case[2]);
        if (case[3].len == 0) {
            try testing.expectError(error.NoRows, result);
        } else try testing.expectEqualStrings(case[3], (try result).record.id);
    }
}

test "TestDeleteAllAuthOriginsByRecord" {
    for (by_record) |case| {
        var t = try TestApp.init();
        defer t.deinit();
        const record = try proxy_test.find(&t, case[0], case[1]);
        var deleted: proxy_test.Deleted = .{};
        _ = try t.app.hooks().on_record_delete.bind(deleted.handler());
        try deleteAllByRecord(t.app, t.arena.allocator(), record);
        try deleted.expect(case[2]);
    }
}
