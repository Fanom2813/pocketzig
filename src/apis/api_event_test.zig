// Partial port of: core/event_request_test.go (missing: RequestInfo.Clone in core)
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const ApiEvent = @import("ApiEvent.zig");
const TestApp = @import("../core/test_app.zig").TestApp;
const Record = @import("../core/Record.zig");
const Bytes = []const u8;

test "TestEventRequestRealIP" {
    var t = try TestApp.init();
    defer t.deinit();
    var e: Event = .{ .arena = t.arena.allocator(), .remote = "127.0.0.1", .incoming = &.{
        .{ .key = "CF-Connecting-IP", .value = "1.2.3.4" }, .{ .key = "CF-Connecting-IP", .value = "1.1.1.1" },
        .{ .key = "Fly-Client-IP", .value = "1.2.3.4" }, .{ .key = "Fly-Client-IP", .value = "1.1.1.2" },
        .{ .key = "X-Real-IP", .value = "1.2.3.4" }, .{ .key = "X-Real-IP", .value = "1.1.1.3,1.1.1.4" },
        .{ .key = "X-Forwarded-For", .value = "1.2.3.4" }, .{ .key = "X-Forwarded-For", .value = "invalid,1.1.1.5,1.1.1.6,invalid" },
    } };
    defer e.deinit();
    for ([_]struct { []const Bytes, bool, Bytes }{
        .{ &.{}, false, "127.0.0.1" }, .{ &.{ "header1", "header2" }, false, "127.0.0.1" },
        .{ &.{ "header1", "x-real-ip", "x-forwarded-for" }, false, "1.1.1.4" },
        .{ &.{ "header1", "x-real-ip", "x-forwarded-for" }, true, "1.1.1.3" },
        .{ &.{ "header1", "x-forwarded-for" }, false, "1.1.1.6" },
        .{ &.{ "header1", "x-forwarded-for" }, true, "1.1.1.5" },
    }) |row| {
        var settings = try @import("../core/settings_query.zig").cloneCurrent(t.app, e.arena);
        settings.trusted_proxy = .{ .headers = row[0], .use_leftmost_ip = row[1] };
        const snapshot = try @import("../core/settings_model.zig").Snapshot.create(std.testing.allocator, &settings);
        t.app.shared.settings.publish(t.app.io(), snapshot);
        var a: ApiEvent = undefined;
        try a.init(&e, t.app);
        defer a.deinit();
        try std.testing.expectEqualStrings(row[2], try a.realIP());
    }
}

test "TestEventRequestHasSuperUserAuth and TestRequestInfoHasSuperuserAuth" {
    var t = try TestApp.init();
    defer t.deinit();
    var e: Event = .{ .arena = t.arena.allocator() };
    defer e.deinit();
    var a: ApiEvent = undefined;
    try a.init(&e, t.app);
    defer a.deinit();
    for ([_]struct { ?Bytes, bool }{ .{ null, false }, .{ "users", false }, .{ "_superusers", true } }) |row| {
        a.auth = if (row[0]) |name| try @import("../core/record_query.zig").findAuthRecordByEmail(t.app, e.arena, try t.collection(name), "test@example.com") else null;
        try std.testing.expect(a.hasSuperuserAuth() == row[1]);
        try std.testing.expect((try a.requestInfo()).hasSuperuserAuth() == row[1]);
    }
}

test "TestRequestEventRequestInfo" {
    var t = try TestApp.init();
    defer t.deinit();
    var e: Event = .{
        .arena = t.arena.allocator(), .method = "POST", .path = "/test", .query_string = "q1=123&q2=456",
        .incoming = &.{ .{ .key = "content-type", .value = "application/json" }, .{ .key = "x-test", .value = "test" } },
        .body = "{\"a\":123,\"b\":\"test\"}",
    };
    defer e.deinit();
    var a: ApiEvent = undefined;
    try a.init(&e, t.app);
    defer a.deinit();
    const c = try t.collection("users");
    for ([_]struct { Bytes, Bytes, Bytes }{ .{ "user1", "test1@example.com", "test" }, .{ "user2", "test2@example.com", "test2" } }) |row| {
        const user = try Record.init(e.arena, t.app.io(), c);
        try user.set("id", .{ .text = row[0] });
        try user.setEmail(row[1]);
        a.auth = user;
        try e.set("infoContext", .{ .string = row[2] });
        const info = try a.requestInfo();
        try std.testing.expect(info == try a.requestInfo());
        try std.testing.expectEqualStrings("123", info.queryValue("q1") orelse return error.Missing);
        try std.testing.expectEqualStrings("456", info.queryValue("q2") orelse return error.Missing);
        try std.testing.expectEqualStrings("application/json", (try info.header(e.arena, "content_type")) orelse return error.Missing);
        try std.testing.expectEqualStrings("test", (try info.header(e.arena, "x_test")) orelse return error.Missing);
        try std.testing.expectEqualStrings("POST", info.method);
        try std.testing.expectEqualStrings(row[2], info.context);
        var out: std.Io.Writer.Allocating = .init(e.arena);
        const body: @import("../tools/json.zig").Value = .{ .object = info.body };
        try body.write(e.arena, &out.writer);
        try std.testing.expectEqualStrings(e.body orelse return error.Missing, out.written());
        var auth: std.Io.Writer.Allocating = .init(e.arena);
        try (info.auth orelse return error.Missing).writeJson(&auth.writer);
        try std.testing.expectEqualStrings(try e.arena.print("{{\"avatar\":\"\",\"collectionId\":\"_pb_users_auth_\",\"collectionName\":\"users\",\"created\":\"\",\"emailVisibility\":false,\"file\":[],\"id\":\"{s}\",\"name\":\"\",\"rel\":\"\",\"updated\":\"\",\"username\":\"\",\"verified\":false}}", .{row[0]}), auth.written());
    }
}
