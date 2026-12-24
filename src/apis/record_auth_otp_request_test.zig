// Ported from: apis/record_auth_otp_request_test.go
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

/// Ten codes of the user, the ones from `first_expired` on three years old.
fn ten(comptime first_expired: usize) *const fn (Fixture) anyerror!void {
    return struct {
        fn setup(f: Fixture) anyerror!void {
            const user = try userOf(f, "users");
            for (0..10) |i| {
                const id = try f.db.arena.allocator().print("otp_{d}", .{i});
                try addOtp(f, user, id, "123456", "", if (i >= first_expired) years else 0);
                // The newest is told apart by its millisecond.
                try f.db.app.io().sleep(.fromMilliseconds(2), .awake);
            }
        }
    }.setup;
}

fn mails(comptime count: usize, comptime sent_to: ?usize) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            const mail = f.mail orelse return error.MissingMailer;
            try testing.expectEqual(count, mail.count);
            const want = sent_to orelse return;
            const user = try userOf(f, "users");
            var found: usize = 0;
            for (try otps.findAllByRecord(f.db.app, e.arena, user)) |otp| {
                if (std.mem.eql(u8, try otp.sentTo(), "test@example.com")) found += 1;
            }
            try testing.expectEqual(want, found);
        }
    }.check;
}

fn disabled(f: Fixture) anyerror!void {
    const c = try @import("../core/collections.zig").findByNameOrId(f.db.app, f.db.arena.allocator(), "users");
    c.auth.otp.enabled = false;
    var failure: core_events.Failure = .{};
    try db.save(f.db.app, f.db.arena.allocator(), .{ .collection = c }, &failure);
}

fn intercept(f: Fixture) anyerror!void {
    _ = try f.db.app.hooks().on_mailer_record_otp_send.bind(.{ .tags = &.{"users"}, .call = struct {
        fn stop(_: ?*anyopaque, _: *core_events.MailerRecordEvent, _: *core_events.MailerRecordHook.Chain) anyerror!void {}
    }.stop });
}

test "TestRecordRequestOTP" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "not an auth collection",
            .method = "POST",
            .url = "/api/collections/demo1/request-otp",
            .body = "{\"email\":\"test@example.com\"}",
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "auth collection with disabled otp",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email\":\"test@example.com\"}",
            .before = disabled,
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "empty body",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{\"email\":{\"code\":\"validation_required\",\"message\":\"Cannot be blank.\"}}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "invalid body",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "invalid request data",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email\":\"invalid\"}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"email\":{\"code\":\"validation_is_email" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "missing auth record",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email\":\"missing@example.com\"}",
            .after = mails(0, null),
            .delay_ms = 100,
            .expected_status = 200,
            .expected_content = &.{ "\"otpId\":\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordRequestOTPRequest", .count = 1 },
            },
        },
        .{
            .name = "existing auth record (with < 9 non-expired)",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email\":\"test@example.com\"}",
            .before = ten(8),
            .after = mails(1, 1),
            .delay_ms = 100,
            .expected_status = 200,
            .expected_content = &.{ "\"otpId\":\"" },
            .not_expected_content = &.{ "\"otpId\":\"otp_" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordRequestOTPRequest", .count = 1 }, .{ .name = "OnMailerSend", .count = 1 },
                .{ .name = "OnMailerRecordOTPSend", .count = 1 }, .{ .name = "OnModelCreate", .count = 1 }, .{ .name = "OnModelCreateExecute", .count = 1 },
                .{ .name = "OnModelAfterCreateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 2 }, .{ .name = "OnRecordCreate", .count = 1 },
                .{ .name = "OnRecordCreateExecute", .count = 1 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 1 }, .{ .name = "OnRecordValidate", .count = 2 },
                .{ .name = "OnModelUpdate", .count = 1 }, .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 },
                .{ .name = "OnRecordUpdate", .count = 1 }, .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 },
            },
        },
        .{
            .name = "existing auth record with intercepted email (with < 9 non-expired)",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email\":\"test@example.com\"}",
            .before = intercept,
            .after = mails(0, 0),
            .delay_ms = 100,
            .expected_status = 200,
            .expected_content = &.{ "\"otpId\":\"" },
            .not_expected_content = &.{ "\"otpId\":\"otp_" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordRequestOTPRequest", .count = 1 }, .{ .name = "OnMailerRecordOTPSend", .count = 1 },
                .{ .name = "OnModelCreate", .count = 1 }, .{ .name = "OnModelCreateExecute", .count = 1 }, .{ .name = "OnModelAfterCreateSuccess", .count = 1 },
                .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnRecordCreate", .count = 1 }, .{ .name = "OnRecordCreateExecute", .count = 1 },
                .{ .name = "OnRecordAfterCreateSuccess", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 },
            },
        },
        .{
            .name = "existing auth record (with > 9 non-expired)",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email\":\"test@example.com\"}",
            .before = ten(10),
            .after = mails(0, null),
            .delay_ms = 100,
            .expected_status = 200,
            .expected_content = &.{ "\"otpId\":\"otp_9\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordRequestOTPRequest", .count = 1 },
            },
        },
        .{
            .name = "OnRecordRequestOTPRequest tx body write check",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email\":\"test@example.com\"}",
            .before = scenario.rollback("on_record_request_otp_request"),
            .delay_ms = 100,
            .expected_status = 400,
            .expected_content = &.{ "TX_ERROR" },
            .expected_events = &.{
                .{ .name = "OnRecordRequestOTPRequest", .count = 1 },
            },
        },
        .{
            .name = "RateLimit rule - users:requestOTP",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email\":\"test@example.com\"}",
            .before = scenario.rate(&.{ .{ .max_requests = 100, .label = "abc" }, .{ .max_requests = 100, .label = "*:requestOTP" }, .{ .max_requests = 0, .label = "users:requestOTP" } }),
            .expected_status = 429,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "RateLimit rule - *:requestOTP",
            .method = "POST",
            .url = "/api/collections/users/request-otp",
            .body = "{\"email\":\"test@example.com\"}",
            .before = scenario.rate(&.{ .{ .max_requests = 100, .label = "abc" }, .{ .max_requests = 0, .label = "*:requestOTP" } }),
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
