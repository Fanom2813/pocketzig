// Ported from: apis/record_auth_with_oauth2_redirect_test.go
const std = @import("std");
const scenario = @import("testing.zig");
const redirect = @import("record_auth_with_oauth2_redirect.zig");
const realtime = @import("realtime.zig");
const Client = @import("../tools/subscriptions/Client.zig");
const Event = @import("../tools/router/Event.zig");
const Bytes = []const u8;
const testing = std.testing;

/// The clients c1 to c5 of one scenario, with fixed ids so that the addresses can name them.
var clients: [5]*Client = undefined;

fn id(comptime n: u8) *const [40]u8 {
    return comptime &(std.fmt.comptimePrint("c{d}", .{n}).* ++ @as([38]u8, @splat('0')));
}
const c3 = id(3);
const c4 = id(4);
const c5 = id(5);

/// As in a program without the Admin UI.
fn registerWithoutUi(f: scenario.Fixture) anyerror!void {
    try register(f);
    f.db.app.shared.ui_stylesheet = "";
}

fn register(f: scenario.Fixture) anyerror!void {
    const app = f.db.app;
    app.shared.ui_stylesheet = "assets/index-test.css";
    const topics = [5][]const Bytes{ &.{}, &.{"@oauth2"}, &.{ "test1", "@oauth2" }, &.{ "test1", "test2" }, &.{"@oauth2"} };
    for (&clients, topics, [_]*const [40]u8{ id(1), id(2), c3, c4, c5 }) |*client, list, name| {
        client.* = try Client.create(testing.allocator, app.io());
        client.*.id_bytes = name.*;
        if (list.len != 0) try client.*.subscribe(list);
        // The broker's reference keeps it until the scenario ends, even a failing one.
        defer client.*.release();
        try app.shared.subscriptions.register(client.*);
    }
    clients[4].discard();
}

/// Only c3 gets a message, and only when `expected` says what it holds.
fn drain(expected: []const Bytes) !void {
    for (clients, 0..) |client, i| {
        var count: usize = 0;
        while (true) {
            const message = (client.receive(.{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => break,
                else => return err,
            }) orelse break;
            defer message.release();
            count += 1;
            try testing.expectEqualStrings("@oauth2", message.name);
            for (expected) |text| try testing.expect(std.mem.find(u8, message.data, text) != null);
        }
        try testing.expectEqual(@as(usize, if (i == 2 and expected.len != 0) 1 else 0), count);
    }
}

fn received(comptime expected: []const Bytes, comptime subscribed: ?bool) *const fn (scenario.Fixture, *Event) anyerror!void {
    return struct {
        fn check(_: scenario.Fixture, _: *Event) anyerror!void {
            if (subscribed) |want| try testing.expect(clients[2].hasSubscription("@oauth2") == want);
            try drain(expected);
        }
    }.check;
}

fn differentIp(f: scenario.Fixture) anyerror!void {
    const app = f.db.app;
    var current = try @import("../core/settings_query.zig").cloneCurrent(app, f.db.arena.allocator());
    current.trusted_proxy.headers = &.{"x-test-ip"};
    const next = try @import("../core/settings_model.zig").Snapshot.create(testing.allocator, &current);
    app.shared.settings.publish(app.io(), next);
    try register(f);
    const value = try Client.Value.box(testing.allocator, realtime.Ip, .{ .text = try testing.allocator.dupe(u8, "127.0.0.1") });
    defer value.release();
    try clients[2].set(realtime.ip_key, value);
}

fn confirmation(_: scenario.Fixture, e: *Event) anyerror!void {
    try testing.expect(clients[2].hasSubscription("@oauth2"));
    const before = "name=\"key\" value=\"";
    const start = (std.mem.find(u8, e.output, before) orelse return error.MissingKey) + before.len;
    const end = std.mem.findScalarPos(u8, e.output, start, '"') orelse return error.MissingKey;
    const value = clients[2].get(e.output[start..end]) orelse return error.MissingData;
    defer value.release();
    const data = (value.cast(redirect.Held) orelse return error.MissingData).data();
    try testing.expectEqualStrings(c3, data.state);
    try testing.expectEqualStrings("123", data.code);
    try drain(&.{});
}

fn stored(f: scenario.Fixture) anyerror!void {
    try register(f);
    try redirect.hold(clients[2], "abc", .{ .code = "test" });
}

fn appleName(comptime code_len: usize, comptime expected: ?Bytes) *const fn (scenario.Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: scenario.Fixture, e: *Event) anyerror!void {
            const app = f.db.app;
            const code: [code_len]u8 = @splat('a');
            const key = try e.arena.print("@redirect_name_{s}", .{&code});
            const now = std.Io.Timestamp.now(app.io(), .real).toNanoseconds();
            const name = try app.shared.marks.get(app.io(), e.arena, key, now);
            if (expected) |want| try testing.expectEqualStrings(want, name orelse return error.MissingName) else try testing.expect(name == null);
            try testing.expect(!clients[2].hasSubscription("@oauth2"));
            try drain(&.{ "\"state\":\"" ++ c3, "\"code\":\"" ++ &code ++ "\"" });
        }
    }.check;
}

fn appleBody(comptime code_len: usize) Bytes {
    return comptime "code=" ++ &@as([code_len]u8, @splat('a')) ++ "&state=" ++ c3 ++
        "&user=%7B%22name%22%3A%7B%22firstName%22%3A%22aaa%22%2C%22lastName%22%3A%22" ++
        &@as([200]u8, @splat('b')) ++ "%22%7D%7D";
}

const failed = &.{ "Authentication failed", "<script>window.close()</script>" };
const completed = &.{ "Authentication completed", "<script>window.close()</script>" };
const form = &.{Event.Pair{ .key = "content-type", .value = "application/x-www-form-urlencoded" }};

const confirm_url = "/api/oauth2-redirect/confirm";

test "TestRecordAuthWithOAuth2Redirect" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "no state query param",
            .method = "GET",
            .url = "/api/oauth2-redirect?code=123",
            .before = registerWithoutUi,
            .expected_status = 400,
            .expected_content = failed,
            .not_expected_content = &.{"<link"},
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{}, null),
        },
        .{
            .name = "invalid or missing client",
            .method = "GET",
            .url = "/api/oauth2-redirect?code=123&state=missing",
            .before = register,
            .expected_status = 400,
            .expected_content = &.{ "Authentication failed", "<script>window.close()</script>", "<link rel=\"stylesheet\" type=\"text/css\" href=\"/_/assets/index-" },
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{}, null),
        },
        .{
            .name = "no code query param",
            .method = "GET",
            .url = "/api/oauth2-redirect?state=" ++ c3,
            .before = register,
            .expected_status = 400,
            .expected_content = failed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{ "\"state\":\"" ++ c3, "\"code\":\"\"" }, false),
        },
        .{
            .name = "error query param",
            .method = "GET",
            .url = "/api/oauth2-redirect?error=example&code=123&state=" ++ c3,
            .before = register,
            .expected_status = 400,
            .expected_content = failed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{ "\"state\":\"" ++ c3, "\"code\":\"123\"", "\"error\":\"example\"" }, false),
        },
        .{
            .name = "discarded client with @oauth2 subscription",
            .method = "GET",
            .url = "/api/oauth2-redirect?code=123&state=" ++ c5,
            .before = register,
            .expected_status = 400,
            .expected_content = failed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{}, null),
        },
        .{
            .name = "client without @oauth2 subscription",
            .method = "GET",
            .url = "/api/oauth2-redirect?code=123&state=" ++ c4,
            .before = register,
            .expected_status = 400,
            .expected_content = failed,
            .after = received(&.{}, null),
        },
        .{
            .name = "client with @oauth2 subscription",
            .method = "GET",
            .url = "/api/oauth2-redirect?code=123&state=" ++ c3,
            .before = register,
            .expected_status = 200,
            .expected_content = completed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{ "\"state\":\"" ++ c3, "\"code\":\"123\"" }, false),
        },
        .{
            .name = "(POST) client with @oauth2 subscription",
            .method = "POST",
            .url = "/api/oauth2-redirect",
            .body = "code=123&state=" ++ c3,
            .headers = form,
            .before = register,
            .expected_status = 200,
            .expected_content = completed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{ "\"state\":\"" ++ c3, "\"code\":\"123\"" }, false),
        },
        .{
            .name = "(POST) Apple user's name json (nameKey error)",
            .method = "POST",
            .url = "/api/oauth2-redirect",
            .body = appleBody(986),
            .headers = form,
            .before = register,
            .expected_status = 200,
            .expected_content = completed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = appleName(986, null),
        },
        .{
            .name = "(POST) Apple user's name json",
            .method = "POST",
            .url = "/api/oauth2-redirect",
            .body = appleBody(985),
            .headers = form,
            .before = register,
            .expected_status = 200,
            .expected_content = completed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = appleName(985, "aaa " ++ &@as([146]u8, @splat('b'))),
        },
        .{
            .name = "redirect confirmation - client with different IP",
            .method = "GET",
            .url = "/api/oauth2-redirect?code=123&state=" ++ c3,
            .headers = &.{.{ .key = "x-test-ip", .value = "127.0.0.2" }},
            .before = differentIp,
            .expected_status = 200,
            .expected_content = &.{
                "Confirm authentication",
                "<form action=\"/api/oauth2-redirect/confirm\" method=\"POST\"",
                "<input type=\"hidden\" name=\"state\" value=\"" ++ c3 ++ "\">",
                "<button type=\"submit\" class=\"btn lg block transparent danger\">Cancel authentication</button>",
                "<button type=\"submit\" name=\"key\" value=\"",
                ">Confirm authentication</button>",
            },
            .not_expected_content = &.{"<script>window.close()</script>"},
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = confirmation,
        },
        .{
            .name = "redirect confirmation - confirm",
            .method = "POST",
            .url = confirm_url,
            .body = "{\"state\":\"" ++ c3 ++ "\",\"key\":\"abc\"}",
            .before = stored,
            .expected_status = 200,
            .expected_content = completed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{"\"code\":\"test\""}, false),
        },
        .{
            .name = "redirect confirmation - cancel",
            .method = "POST",
            .url = confirm_url,
            .body = "{\"state\":\"" ++ c3 ++ "\"}",
            .before = stored,
            .expected_status = 400,
            .expected_content = failed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{ "\"state\":\"" ++ c3 ++ "\"", "\"error\":\"Cancelled authentication." }, false),
        },
        .{
            .name = "redirect confirmation - client with discarded @oauth2 subscription",
            .method = "POST",
            .url = confirm_url,
            .body = "{\"state\":\"" ++ c5 ++ "\"}",
            .before = register,
            .expected_status = 400,
            .expected_content = failed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{}, null),
        },
        .{
            .name = "redirect confirmation - missing client",
            .method = "POST",
            .url = confirm_url,
            .body = "{\"state\":\"missing\"}",
            .before = register,
            .expected_status = 400,
            .expected_content = failed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{}, null),
        },
        .{
            .name = "redirect confirmation - confirm (different key)",
            .method = "POST",
            .url = confirm_url,
            .body = "{\"state\":\"" ++ c3 ++ "\",\"key\":\"invalid\"}",
            .before = stored,
            .expected_status = 400,
            .expected_content = failed,
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .after = received(&.{ "\"state\":\"" ++ c3 ++ "\"", "\"error\":\"Missing or invalid OAuth2 client data.\"" }, false),
        },
    };
    var failures: usize = 0;
    for (cases) |case| case.run() catch {
        failures += 1;
    };
    try testing.expectEqual(0, failures);
}

test "the attempts for a state are not counted with the other limits" {
    var limits: [64]@import("middlewares/rate_limit.zig").Slot = @splat(.{});
    const case: scenario.ApiScenario = .{
        .name = "own table",
        .method = "POST",
        .url = confirm_url,
        .body = "{\"state\":\"" ++ c3 ++ "\",\"key\":\"abc\"}",
        .before = stored,
        .limits = &limits,
        .expected_status = 200,
        .expected_content = completed,
        .after = received(&.{"\"code\":\"test\""}, false),
    };
    try case.run();
    for (&limits) |*slot| try testing.expectEqual(0, slot.window.load(.monotonic));
}
