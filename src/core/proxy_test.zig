// Ported from: the shared cases of core/auth_origin_model_test.go, external_auth_model_test.go,
// mfa_model_test.go and otp_model_test.go
const std = @import("std");
const DateTime = @import("../tools/types/DateTime.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const record_query = @import("record_query.zig");
const Record = @import("Record.zig");
const TestApp = @import("test_app.zig").TestApp;
const testing = std.testing;
const Bytes = []const u8;

/// The record with this id, or with this email when it has an "@".
pub fn find(t: *TestApp, collection_name: Bytes, id: Bytes) !*Record {
    const arena = t.arena.allocator();
    const collection = try t.collection(collection_name);
    if (std.mem.findScalar(u8, id, '@') != null) return record_query.findAuthRecordByEmail(t.app, arena, collection, id);
    return record_query.findRecordById(t.app, arena, collection, id);
}

pub fn expectIds(expected: []const Bytes, result: anytype) !void {
    try testing.expectEqual(expected.len, result.len);
    for (expected, result) |id, item| try testing.expectEqualStrings(id, item.record.id);
}

/// The ids that a delete hook saw, in any order.
pub const Deleted = struct {
    ids: [16][32]u8 = undefined,
    lengths: [16]usize = undefined,
    count: usize = 0,

    pub fn handler(d: *Deleted) events.RecordHook.Handler {
        return .{ .ctx = d, .call = call };
    }

    fn call(context: ?*anyopaque, e: *events.RecordEvent, chain: *events.RecordHook.Chain) anyerror!void {
        const d: *Deleted = @ptrCast(@alignCast(context));
        const id = e.record.id;
        @memcpy(d.ids[d.count][0..id.len], id);
        d.lengths[d.count] = id.len;
        d.count += 1;
        return chain.next();
    }

    pub fn expect(d: *const Deleted, expected: []const Bytes) !void {
        try testing.expectEqual(expected.len, d.count);
        for (expected) |id| {
            for (0..d.count) |i| {
                if (std.mem.eql(u8, id, d.ids[i][0..d.lengths[i]])) break;
            } else return error.TestExpectedDeletedId;
        }
    }
};

pub fn accessors(comptime T: type, collection_name: Bytes, comptime list: anytype) !void {
    var t = try TestApp.init();
    defer t.deinit();
    const m = try T.init(t.app, t.arena.allocator());
    try testing.expectEqualStrings(collection_name, m.record.collection.name);
    inline for (list) |item| {
        for ([_]Bytes{ "test_1", "test2", "" }) |value| {
            try item[2](m, value);
            try testing.expectEqualStrings(value, try item[1](m));
            try testing.expectEqualStrings(value, try m.record.getString(item[0]));
        }
    }
    const now: DateTime = .parse("2026-01-02 12:00:00.000Z");
    inline for (.{ "created", "updated" }) |name| {
        const get = @field(T, name);
        try testing.expect((try get(m)).isZero());
        try m.record.setRaw(name, .{ .date = now });
        try testing.expectEqual(0, now.sub(try get(m)));
    }
}

fn refs(m: anytype, collection_id: Bytes, record_id: Bytes, comptime fill: anytype) !void {
    try m.setCollectionRef(collection_id);
    try m.setRecordRef(record_id);
    try fill(m);
}

pub fn preValidation(comptime T: type, collection_name: Bytes, comptime fill: anytype) !void {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const user = try find(&t, "users", "test@example.com");
    for ([_]Bytes{ "demo1", collection_name }) |name| {
        const m: T = .{ .record = try Record.init(arena, t.app.io(), try t.collection(name)) };
        var failure: events.Failure = .{};
        if (std.mem.eql(u8, name, collection_name)) {
            try refs(m, user.collection.id, user.id, fill);
            try m.validate(t.app, arena, &failure);
        } else {
            try testing.expectError(error.InvalidProxyRecord, m.validate(t.app, arena, &failure));
        }
    }
}

/// The empty, non auth, missing record and valid cases; `third` is the other required field.
pub fn refValidation(comptime T: type, third: Bytes, comptime fill: anytype) !void {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const user = try find(&t, "users", "test@example.com");
    const demo = try find(&t, "demo1", "84nmscqy84lsi1t");

    const empty = try T.init(t.app, arena);
    var failure: events.Failure = .{};
    try testing.expectError(error.Validation, empty.validate(t.app, arena, &failure));
    const external = std.mem.eql(u8, third, "provider");
    try expectFields(failure, if (external)
        &.{ "collectionRef", "recordRef", "provider", "providerId" }
    else
        &.{ "collectionRef", "recordRef", third });

    const cases = [_]struct { Bytes, Bytes, ?Bytes }{
        .{ demo.collection.id, demo.id, "collectionRef" },
        .{ user.collection.id, "missing", "recordRef" },
        .{ user.collection.id, user.id, null },
    };
    for (cases) |case| {
        const m = try T.init(t.app, arena);
        try refs(m, case[0], case[1], fill);
        var result: events.Failure = .{};
        if (case[2]) |name| {
            try testing.expectError(error.Validation, m.validate(t.app, arena, &result));
            try expectFields(result, &.{name});
        } else try m.validate(t.app, arena, &result);
    }
}

fn expectFields(failure: events.Failure, expected: []const Bytes) !void {
    try testing.expectEqual(expected.len, failure.errors.entries.items.len);
    for (expected) |name| {
        for (failure.errors.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) break;
        } else return error.TestExpectedField;
    }
}

pub fn expiry(comptime T: type) !void {
    var t = try TestApp.init();
    defer t.deinit();
    const m = try T.init(t.app, t.arena.allocator());
    const now: DateTime = .parse("2026-01-02 12:00:00.000Z");
    const minute = std.time.ns_per_min;
    try m.record.setRaw("created", .{ .date = now.add(-5 * minute) });
    // Go reads the clock again for each check, a moment after the date was set.
    const later = now.add(std.time.ns_per_ms);
    for ([_]struct { i64, bool }{ .{ 0, true }, .{ 3, true }, .{ 5, true }, .{ 6, false } }) |case| {
        try testing.expectEqual(case[1], try m.hasExpired(later, case[0] * minute));
    }
}

/// Three of one user and two of another: saving a user unchanged keeps them, `change` removes them.
pub fn clearOnChange(comptime T: type, comptime findAll: anytype, comptime fill: anytype, comptime change: anytype) !void {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const users = [_]*Record{ try find(&t, "users", "test@example.com"), try find(&t, "users", "test2@example.com") };
    var failure: events.Failure = .{};
    for (users, [_]usize{ 3, 2 }) |user, total| {
        for (0..total) |i| {
            const m = try T.init(t.app, arena);
            try m.setCollectionRef(user.collection.id);
            try m.setRecordRef(user.id);
            try fill(m, i);
            try m.save(t.app, arena, &failure);
        }
    }
    try db.save(t.app, arena, .{ .record = users[0] }, &failure);
    try change(users[1]);
    try db.save(t.app, arena, .{ .record = users[1] }, &failure);
    for (users, [_]usize{ 3, 0 }) |user, expected| {
        try testing.expectEqual(expected, (try findAll(t.app, arena, user)).len);
    }
}
