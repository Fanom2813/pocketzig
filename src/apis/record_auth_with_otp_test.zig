// Ported from: apis/record_auth_with_otp_test.go
const std = @import("std");
const scenario = @import("testing.zig");
const Event = @import("../tools/router/Event.zig");
const Record = @import("../core/Record.zig");
const records = @import("../core/record_query.zig");
const Otp = @import("../core/otp_model.zig").Otp;
const otps = @import("../core/otp_query.zig");
const core_events = @import("../core/events.zig");
const db = @import("../core/db.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const Bytes = []const u8;
const testing = std.testing;
const Fixture = scenario.Fixture;

fn userOf(f: Fixture, collection: Bytes) !*Record {
    return records.findAuthRecordByEmail(f.db.app, f.db.arena.allocator(), try f.db.collection(collection), "test@example.com");
}

/// Stores a code of `owner` without validation; `age` moves it into the past.
fn addOtp(f: Fixture, owner: *Record, id: Bytes, password: Bytes, sent_to: Bytes, age: i64) !void {
    const app = f.db.app;
    const arena = f.db.arena.allocator();
    const otp = try Otp.init(app, arena);
    try otp.record.set("id", .{ .text = id });
    try otp.setCollectionRef(owner.collection.id);
    try otp.setRecordRef(owner.id);
    try otp.setPassword(password);
    if (sent_to.len != 0) try otp.record.set("sentTo", .{ .text = sent_to });
    if (age != 0) {
        const then = DateTime.now(app.io()).add(-age);
        try otp.record.setRaw("created", .{ .date = then });
        try otp.record.setRaw("updated", .{ .date = then });
    }
    var failure: core_events.Failure = .{};
    try db.saveNoValidate(app, arena, .{ .record = otp.record }, &failure);
}

const years = 3 * 365 * 24 * std.time.ns_per_hour;

const external_auths = @import("../core/external_auth_query.zig");
const collections = @import("../core/collections.zig");
const sign_in = @import("record_auth_events.zig");
const Hooks = @import("request_hooks.zig").Hooks;
const Slot = @import("middlewares/rate_limit.zig").Slot;

const code_a = "aaaaaaaaaaaaaaa";
const code_b = "bbbbbbbbbbbbbbb";

fn code(comptime owner: Bytes, comptime password: Bytes, comptime age: i64) *const fn (Fixture) anyerror!void {
    return struct {
        fn setup(f: Fixture) anyerror!void {
            try addOtp(f, try userOf(f, owner), code_a, password, "", age);
        }
    }.setup;
}

fn disabled(f: Fixture) anyerror!void {
    const c = try collections.findByNameOrId(f.db.app, f.db.arena.allocator(), "users");
    c.auth.otp.enabled = false;
    var failure: core_events.Failure = .{};
    try db.save(f.db.app, f.db.arena.allocator(), .{ .collection = c }, &failure);
}

fn withoutMfa(f: Fixture) anyerror!void {
    const c = try collections.findByNameOrId(f.db.app, f.db.arena.allocator(), "users");
    c.auth.mfa.enabled = false;
    var failure: core_events.Failure = .{};
    try db.save(f.db.app, f.db.arena.allocator(), .{ .collection = c }, &failure);
}

fn requestContext(_: ?*anyopaque, request: *sign_in.Auth, chain: *@FieldType(Hooks, "on_record_auth_request").Chain) anyerror!void {
    const context = request.api.event.get("infoContext") orelse return error.MissingContext;
    try testing.expectEqualStrings("otp", context.string);
    try chain.next();
}

fn emptySentTo(f: Fixture) anyerror!void {
    try withoutMfa(f);
    try addOtp(f, try userOf(f, "users"), code_a, "123456", "", 0);
    _ = try f.hooks.on_record_auth_request.bind(.{ .call = requestContext });
}

fn linkCount(f: Fixture, arena: std.mem.Allocator) !usize {
    return (try external_auths.findAllByRecord(f.db.app, arena, try userOf(f, "users"))).len;
}

fn stillUnverified(f: Fixture, e: *Event) anyerror!void {
    try testing.expect(!(try userOf(f, "users")).verified());
    try testing.expectEqual(2, try linkCount(f, e.arena));
}

fn sentToEmail(f: Fixture) anyerror!void {
    try withoutMfa(f);
    const user = try userOf(f, "users");
    try addOtp(f, user, code_a, "123456", try user.email(), 0);
    try testing.expect(try linkCount(f, f.db.arena.allocator()) != 0);
}

fn nowVerified(f: Fixture, e: *Event) anyerror!void {
    const user = try userOf(f, "users");
    try testing.expect(user.verified());
    try testing.expectEqual(0, (try otps.findAllByRecord(f.db.app, e.arena, user)).len);
    try testing.expectEqual(0, try linkCount(f, e.arena));
}

fn txCheck(f: Fixture) anyerror!void {
    try withoutMfa(f);
    try addOtp(f, try userOf(f, "users"), code_a, "123456", "", 0);
    try scenario.rollback("on_record_auth_with_otp_request")(f);
}

fn twoCodes(f: Fixture) anyerror!void {
    try withoutMfa(f);
    const user = try userOf(f, "users");
    try addOtp(f, user, code_a, "123456", "", 0);
    try addOtp(f, user, code_b, "123456", "", 0);
}

test "TestRecordAuthWithOTPManualRateLimiterCheck" {
    // Shared by the requests, as Go carries its store over.
    var limits: [64]Slot = @splat(.{});
    const steps = [_]struct { Bytes, Bytes, u10 }{
        .{ code_a, "12345", 400 },  .{ code_a, "12345", 400 },  .{ code_b, "12345", 400 },
        .{ code_b, "12345", 400 },  .{ code_b, "12345", 400 },  .{ code_a, "12345", 429 },
        .{ code_a, "123456", 429 }, .{ code_a, "123456", 429 }, .{ code_b, "123456", 429 },
    };
    for (steps) |step| {
        var buffer: [128]u8 = undefined;
        const case: scenario.ApiScenario = .{
            .name = "manual rate limiter",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = try std.fmt.bufPrint(&buffer, "{{\"otpId\":\"{s}\",\"password\":\"{s}\"}}", .{ step[0], step[1] }),
            .before = twoCodes,
            .limits = &limits,
            .expected_status = step[2],
            .expected_content = &.{"\""},
        };
        try case.run();
    }
}

test "TestRecordAuthWithOTP" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "not an auth collection",
            .method = "POST",
            .url = "/api/collections/demo1/auth-with-otp",
            .body = "{\"otpId\":\"test\",\"password\":\"123456\"}",
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "auth collection with disabled otp",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\"otpId\":\"test\",\"password\":\"123456\"}",
            .before = disabled,
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "invalid body",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\"email",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "empty body",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"otpId\":{\"code\":\"validation_required\"", "\"password\":{\"code\":\"validation_required\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "invalid request data",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\n\t\t\t\t\"otpId\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\n\t\t\t\t\"password\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"otpId\":{\"code\":\"validation_length_out_of_range\"", "\"password\":{\"code\":\"validation_length_out_of_range\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "missing otp",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\n\t\t\t\t\"otpId\":\"missing\",\n\t\t\t\t\"password\":\"123456\"\n\t\t\t}",
            .before = code("users", "123456", 0),
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "otp for different collection",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\n\t\t\t\t\"otpId\":\"aaaaaaaaaaaaaaa\",\n\t\t\t\t\"password\":\"123456\"\n\t\t\t}",
            .before = code("clients", "123456", 0),
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "otp with wrong password",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\n\t\t\t\t\"otpId\":\"aaaaaaaaaaaaaaa\",\n\t\t\t\t\"password\":\"123456\"\n\t\t\t}",
            .before = code("users", "1234567890", 0),
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "expired otp with valid password",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\n\t\t\t\t\"otpId\":\"aaaaaaaaaaaaaaa\",\n\t\t\t\t\"password\":\"123456\"\n\t\t\t}",
            .before = code("users", "123456", years),
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "valid otp with valid password (enabled MFA)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\n\t\t\t\t\"otpId\":\"aaaaaaaaaaaaaaa\",\n\t\t\t\t\"password\":\"123456\"\n\t\t\t}",
            .before = code("users", "123456", 0),
            .expected_status = 401,
            .expected_content = &.{ "\"mfaId\":\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOTPRequest", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnModelCreate", .count = 1 }, .{ .name = "OnModelCreateExecute", .count = 1 },
                .{ .name = "OnModelAfterCreateSuccess", .count = 1 }, .{ .name = "OnModelDelete", .count = 1 }, .{ .name = "OnModelDeleteExecute", .count = 1 },
                .{ .name = "OnModelAfterDeleteSuccess", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 }, .{ .name = "OnRecordCreate", .count = 1 },
                .{ .name = "OnRecordCreateExecute", .count = 1 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 1 }, .{ .name = "OnRecordDelete", .count = 1 },
                .{ .name = "OnRecordDeleteExecute", .count = 1 }, .{ .name = "OnRecordAfterDeleteSuccess", .count = 1 },
            },
        },
        .{
            .name = "valid otp with valid password and empty sentTo (disabled MFA)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\n\t\t\t\t\"otpId\":\"aaaaaaaaaaaaaaa\",\n\t\t\t\t\"password\":\"123456\"\n\t\t\t}",
            .before = emptySentTo,
            .after = stillUnverified,
            .expected_status = 200,
            .expected_content = &.{ "\"token\":\"", "\"record\":{", "\"email\":\"test@example.com\"" },
            .not_expected_content = &.{ "\"meta\":", "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOTPRequest", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnModelCreate", .count = 1 },
                .{ .name = "OnModelCreateExecute", .count = 1 }, .{ .name = "OnModelAfterCreateSuccess", .count = 1 }, .{ .name = "OnModelDelete", .count = 1 },
                .{ .name = "OnModelDeleteExecute", .count = 1 }, .{ .name = "OnModelAfterDeleteSuccess", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 },
                .{ .name = "OnRecordCreate", .count = 1 }, .{ .name = "OnRecordCreateExecute", .count = 1 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 1 },
                .{ .name = "OnRecordDelete", .count = 1 }, .{ .name = "OnRecordDeleteExecute", .count = 1 }, .{ .name = "OnRecordAfterDeleteSuccess", .count = 1 },
            },
        },
        .{
            .name = "valid otp with valid password and nonempty sentTo=email (disabled MFA)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\n\t\t\t\t\"otpId\":\"aaaaaaaaaaaaaaa\",\n\t\t\t\t\"password\":\"123456\"\n\t\t\t}",
            .before = sentToEmail,
            .after = nowVerified,
            .expected_status = 200,
            .expected_content = &.{ "\"token\":\"", "\"record\":{", "\"email\":\"test@example.com\"" },
            .not_expected_content = &.{ "\"meta\":", "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOTPRequest", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelValidate", .count = 2 }, .{ .name = "OnModelCreate", .count = 1 },
                .{ .name = "OnModelCreateExecute", .count = 1 }, .{ .name = "OnModelAfterCreateSuccess", .count = 1 }, .{ .name = "OnModelDelete", .count = 3 },
                .{ .name = "OnModelDeleteExecute", .count = 3 }, .{ .name = "OnModelAfterDeleteSuccess", .count = 3 }, .{ .name = "OnModelUpdate", .count = 1 },
                .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordValidate", .count = 2 },
                .{ .name = "OnRecordCreate", .count = 1 }, .{ .name = "OnRecordCreateExecute", .count = 1 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 1 },
                .{ .name = "OnRecordDelete", .count = 3 }, .{ .name = "OnRecordDeleteExecute", .count = 3 }, .{ .name = "OnRecordAfterDeleteSuccess", .count = 3 },
                .{ .name = "OnRecordUpdate", .count = 1 }, .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 },
            },
        },
        .{
            .name = "OnRecordAuthWithOTPRequest tx body write check",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .body = "{\n\t\t\t\t\"otpId\":\"aaaaaaaaaaaaaaa\",\n\t\t\t\t\"password\":\"123456\"\n\t\t\t}",
            .before = txCheck,
            .expected_status = 400,
            .expected_content = &.{ "TX_ERROR" },
            .expected_events = &.{
                .{ .name = "OnRecordAuthWithOTPRequest", .count = 1 },
            },
        },
        .{
            .name = "RateLimit rule - users:authWithOTP",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .before = scenario.rate(&.{ .{ .max_requests = 100, .label = "abc" }, .{ .max_requests = 100, .label = "*:authWithOTP" }, .{ .max_requests = 100, .label = "users:auth" }, .{ .max_requests = 0, .label = "users:authWithOTP" } }),
            .expected_status = 429,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "RateLimit rule - *:authWithOTP",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .before = scenario.rate(&.{ .{ .max_requests = 100, .label = "abc" }, .{ .max_requests = 100, .label = "*:auth" }, .{ .max_requests = 0, .label = "*:authWithOTP" } }),
            .expected_status = 429,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "RateLimit rule - users:auth",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .before = scenario.rate(&.{ .{ .max_requests = 100, .label = "abc" }, .{ .max_requests = 100, .label = "*:authWithOTP" }, .{ .max_requests = 0, .label = "users:auth" } }),
            .expected_status = 429,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "RateLimit rule - *:auth",
            .method = "POST",
            .url = "/api/collections/users/auth-with-otp",
            .before = scenario.rate(&.{ .{ .max_requests = 100, .label = "abc" }, .{ .max_requests = 0, .label = "*:auth" } }),
            .expected_status = 429,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
    };
    var failures: usize = 0;
    for (cases) |case| case.run() catch {
        failures += 1;
    };
    try testing.expectEqual(0, failures);
}
