// Ported from: core/record_tokens_test.go
const std = @import("std");
const json = @import("../tools/json.zig");
const jwt = @import("../tools/security/jwt.zig");
const Collection = @import("Collection.zig");
const Record = @import("Record.zig");
const Snapshot = @import("collections.zig").Snapshot;
const record_query = @import("record_query.zig");
const tokens = @import("record_tokens.zig");
const TestApp = @import("test_app.zig").TestApp;
const testing = std.testing;
const Bytes = []const u8;

const now: i64 = 1_800_000_000;
const now_ns: i96 = @as(i96, now) * std.time.ns_per_s;

const Fixture = struct {
    t: TestApp,
    snapshot: *Snapshot,
    fn init() !Fixture {
        var t: TestApp = try .init();
        errdefer t.deinit();
        const snapshot = try t.app.collections();
        return .{ .t = t, .snapshot = snapshot };
    }

    /// The record keeps the allocator of the arena, so the fixture must not move after this.
    fn user(f: *Fixture) !*Record {
        return record_query.findAuthRecordByEmail(f.t.app, f.t.arena.allocator(), f.snapshot.find("users").?, "test@example.com");
    }

    fn deinit(f: *Fixture) void {
        f.snapshot.release();
        f.t.deinit();
    }

    fn claims(f: *Fixture, token: Bytes) !json.Object {
        var out: json.Object = .empty;
        _ = try jwt.parseUnverified(f.t.arena.allocator(), token, now, &out);
        return out;
    }
};

fn check(token_type: Bytes, make: *const fn (*const Record) anyerror!Bytes, refreshable: ?bool) !void {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const user = try f.user();
    const demo1 = try record_query.findRecordById(f.t.app, a, f.snapshot.find("demo1").?, "84nmscqy84lsi1t");

    // a record that is not of an auth collection
    try testing.expectError(error.NotAuthRecord, make(demo1));

    const token = try make(user);
    const record = try record_query.findAuthRecordByToken(f.t.app, a, f.snapshot, token, &.{token_type}, now);
    try testing.expectEqualStrings(user.id, record.id);
    if (refreshable) |expected| try testing.expectEqual(expected, (try f.claims(token)).get("refreshable").?.bool);

    // an empty signing key
    try user.setTokenKey("");
    const empty = try a.create(Collection);
    empty.* = .{ .type = Collection.type_auth };
    user.collection = empty;
    user.values = &.{};
    try testing.expectError(error.MissingSigningKey, make(user));
}

test "NewStaticAuthToken" {
    try check(tokens.type_auth, struct {
        fn make(r: *const Record) anyerror!Bytes {
            return tokens.newStaticAuthToken(r, now_ns, 0);
        }
    }.make, false);
}

test "NewStaticAuthTokenWithCustomDuration" {
    var f: Fixture = try .init();
    defer f.deinit();
    const user = try f.user();
    for ([_]i64{ -100, 0, 100 }) |seconds| {
        const token = try tokens.newStaticAuthToken(user, now_ns, seconds * std.time.ns_per_s);
        const expected = now + if (seconds > 0) seconds else user.collection.auth.auth_token.duration;
        try testing.expectEqual(@as(f64, @floatFromInt(expected)), (try f.claims(token)).get("exp").?.number().?);
    }
}

test "NewAuthToken" {
    try check(tokens.type_auth, struct {
        fn make(r: *const Record) anyerror!Bytes {
            return tokens.newAuthToken(r, now_ns);
        }
    }.make, true);
}

test "NewVerificationToken" {
    try check(tokens.type_verification, struct {
        fn make(r: *const Record) anyerror!Bytes {
            return tokens.newVerificationToken(r, now_ns);
        }
    }.make, null);
}

test "NewPasswordResetToken" {
    try check(tokens.type_password_reset, struct {
        fn make(r: *const Record) anyerror!Bytes {
            return tokens.newPasswordResetToken(r, now_ns);
        }
    }.make, null);
}

test "NewEmailChangeToken" {
    try check(tokens.type_email_change, struct {
        fn make(r: *const Record) anyerror!Bytes {
            return tokens.newEmailChangeToken(r, now_ns, "new@example.com");
        }
    }.make, null);
}

test "NewFileToken" {
    try check(tokens.type_file, struct {
        fn make(r: *const Record) anyerror!Bytes {
            return tokens.newFileToken(r, now_ns);
        }
    }.make, null);
}
