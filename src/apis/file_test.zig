// Ported from: apis/file_test.go (and core/settings tests of what a scenario sets there)
const std = @import("std");
const testing = std.testing;
const file = @import("file.zig");
const hooks = @import("request_hooks.zig");
const scenarios = @import("testing.zig");
const Scenario = scenarios.ApiScenario;
const Fixture = scenarios.Fixture;
const Snapshot = @import("../core/settings_model.zig").Snapshot;
const Settings = @import("../core/settings_model.zig").Settings;
const collections = @import("../core/collections.zig");
const db = @import("../core/db.zig");
const events = @import("../core/events.zig");
const Bytes = []const u8;

const storage_source = ".reference/pocketbase/tests/data/storage";

const regular = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo";
const superuser = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY";
const superuser_expired_file = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsImV4cCI6MTY0MDk5MTY2MSwidHlwZSI6ImZpbGUiLCJjb2xsZWN0aW9uSWQiOiJwYmNfMzE0MjYzNTgyMyJ9.nqqtqpPhxU0045F4XP_ruAkzAidYBc5oPy9ErN3XBq0";
const superuser_file = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6ImZpbGUiLCJjb2xsZWN0aW9uSWQiOiJwYmNfMzE0MjYzNTgyMyJ9.Lupz541xRvrktwkrl55p5pPCF77T69ZRsohsIcb2dxc";
const user_file = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6ImZpbGUiLCJjb2xsZWN0aW9uSWQiOiJfcGJfdXNlcnNfYXV0aF8ifQ.nSTLuCPcGpWn2K2l-BFkC3Vlzc-ZTDPByYq8dN1oPSo";

/// The routes of this file on the router of the app, and the files of the test data beside its database.
fn setUp(f: Fixture) anyerror!void {
    try file.bind(try f.router.group("/api"));
    try copyStorage(f.db);
}

fn copyStorage(t: *@import("../core/test_app.zig").TestApp) !void {
    const io = testing.io;
    var source = try std.Io.Dir.cwd().openDir(io, storage_source, .{ .iterate = true });
    defer source.close(io);
    var walker = try source.walk(testing.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const target = try t.arena.allocator().print("storage/{s}", .{entry.path});
        try t.tmp.dir.createDirPath(io, std.fs.path.dirname(target).?); // It has "storage/" before it.
        try std.Io.Dir.copyFile(source, entry.path, t.tmp.dir, target, io, .{});
    }
}

fn publish(f: Fixture, change: *const fn (*Settings, std.mem.Allocator) anyerror!void) !void {
    const app = f.db.app;
    var copy = blk: {
        const snapshot = app.settings();
        defer snapshot.release();
        break :blk try @import("../core/settings_query.zig").cloneCurrent(app, f.db.arena.allocator());
    };
    try change(&copy, f.db.arena.allocator());
    app.shared.settings.publish(testing.io, try Snapshot.create(app.shared.gpa, &copy));
}

test "TestFileToken" {
    const overwrite = struct {
        fn before(f: Fixture) anyerror!void {
            try setUp(f);
            _ = try f.hooks.on_file_token_request.bind(.{ .call = struct {
                fn call(_: ?*anyopaque, event: *hooks.FileToken, chain: *@import("../tools/hook.zig").Hook(hooks.FileToken).Chain) anyerror!void {
                    event.token = "test";
                    try chain.next();
                }
            }.call });
        }
    }.before;
    for ([_]Scenario{
        .{
            .name = "unauthorized",
            .method = "POST",
            .url = "/api/files/token",
            .expected_status = 401,
            .expected_content = &.{"\"data\":{}"},
            .expected_events = &.{.{ .name = "*", .count = 0 }},
            .before = setUp,
        },
        .{
            .name = "regular user",
            .method = "POST",
            .url = "/api/files/token",
            .headers = &.{.{ .key = "Authorization", .value = regular }},
            .expected_status = 200,
            .expected_content = &.{"\"token\":\""},
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnFileTokenRequest", .count = 1 } },
            .before = setUp,
        },
        .{
            .name = "superuser",
            .method = "POST",
            .url = "/api/files/token",
            .headers = &.{.{ .key = "Authorization", .value = superuser }},
            .expected_status = 200,
            .expected_content = &.{"\"token\":\""},
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnFileTokenRequest", .count = 1 } },
            .before = setUp,
        },
        .{
            .name = "hook token overwrite",
            .method = "POST",
            .url = "/api/files/token",
            .headers = &.{.{ .key = "Authorization", .value = superuser }},
            .expected_status = 200,
            .expected_content = &.{"\"token\":\"test\""},
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnFileTokenRequest", .count = 1 } },
            .before = overwrite,
        },
    }) |scenario| try scenario.run();
}

/// Each scenario as it is and as HEAD without a body.
fn both(scenario: Scenario) !void {
    var head = scenario;
    head.method = "HEAD";
    head.expected_content = &.{};
    try head.run();
    try scenario.run();
}

fn downloaded(name: Bytes, url: Bytes, content: []const Bytes, before: *const fn (Fixture) anyerror!void) Scenario {
    return .{
        .name = name,
        .method = "GET",
        .url = url,
        .expected_status = 200,
        .expected_content = content,
        .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnFileDownloadRequest", .count = 1 } },
        .before = before,
    };
}

fn refused(name: Bytes, url: Bytes, status: u10, before: *const fn (Fixture) anyerror!void) Scenario {
    return .{
        .name = name,
        .method = "GET",
        .url = url,
        .expected_status = status,
        .expected_content = &.{"\"data\":{}"},
        .expected_events = &.{.{ .name = "*", .count = 0 }},
        .before = before,
    };
}

/// A download hook that fails unless the thumb error is as `wanted`.
fn expectThumbError(comptime wanted: bool) *const fn (Fixture) anyerror!void {
    return struct {
        fn before(f: Fixture) anyerror!void {
            try setUp(f);
            _ = try f.hooks.on_file_download_request.bind(.{ .call = struct {
                fn call(_: ?*anyopaque, event: *hooks.FileDownload, chain: *@import("../tools/hook.zig").Hook(hooks.FileDownload).Chain) anyerror!void {
                    if ((event.thumb_error != null) != wanted) return error.UnexpectedThumbError;
                    try chain.next();
                }
            }.call });
        }
    }.before;
}

const image = "/api/files/_pb_users_auth_/4q1xlclmfloku33/300_1SEi6Q6U72.png";
const protected = "/api/files/demo1/al1h9ijdeojtsjy/300_Jsjq7RdBgA.png";

test "TestFileDownload" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const read = struct {
        fn call(gpa: std.mem.Allocator, path: Bytes) !Bytes {
            return std.Io.Dir.cwd().readFileAlloc(testing.io, try std.mem.concat(gpa, u8, &.{ storage_source, "/", path }), gpa, .unlimited);
        }
    }.call;
    const original = try read(a, "_pb_users_auth_/4q1xlclmfloku33/300_1SEi6Q6U72.png");
    const text = try read(a, "_pb_users_auth_/oap640cot4yru2s/test_kfd2wYLxkz.txt");

    try both(refused("missing collection", "/api/files/missing/4q1xlclmfloku33/300_1SEi6Q6U72.png", 404, setUp));
    try both(refused("missing record", "/api/files/_pb_users_auth_/missing/300_1SEi6Q6U72.png", 404, setUp));
    try both(refused("missing file", "/api/files/_pb_users_auth_/4q1xlclmfloku33/missing.png", 404, setUp));
    try both(downloaded("existing image", image, &.{original}, setUp));
    try both(downloaded("missing thumb, the original", image ++ "?thumb=999x999", &.{original}, expectThumbError(true)));
    for ([_]Bytes{ "70x50", "70x50t", "70x50b", "70x50f", "0x50", "70x0" }) |size| {
        const thumb = try read(a, try a.print("_pb_users_auth_/4q1xlclmfloku33/thumbs_300_1SEi6Q6U72.png/{s}_300_1SEi6Q6U72.png", .{size}));
        try both(downloaded(size, try a.print("{s}?thumb={s}", .{ image, size }), try a.dupe(Bytes, &.{thumb}), expectThumbError(false)));
    }
    try both(downloaded("not an image", "/api/files/_pb_users_auth_/oap640cot4yru2s/test_kfd2wYLxkz.txt?thumb=100x100", &.{text}, expectThumbError(true)));

    // protected files
    try both(refused("superuser with expired file token", protected ++ "?token=" ++ superuser_expired_file, 404, setUp));
    try both(downloaded("superuser with valid file token", protected ++ "?token=" ++ superuser_file, &.{"PNG"}, setUp));
    inline for (.{ .{ "0.0.0.0", false }, .{ "127.0.0.1", true } }) |case| {
        const before = struct {
            fn change(s: *Settings, _: std.mem.Allocator) anyerror!void {
                s.trusted_proxy.headers = &.{"x-test-ip"};
                s.superuser_ips = &.{case[0]};
            }
            fn before(f: Fixture) anyerror!void {
                try setUp(f);
                try publish(f, change);
            }
        }.before;
        var scenario = if (case[1])
            downloaded("superuser with whitelisted IP", protected ++ "?token=" ++ superuser_file, &.{"PNG"}, before)
        else
            refused("superuser with other IP", protected ++ "?token=" ++ superuser_file, 404, before);
        scenario.headers = &.{.{ .key = "x-test-ip", .value = "127.0.0.1" }};
        try both(scenario);
    }
    try both(refused("guest without view access", protected, 404, setUp));
    try both(downloaded("guest with view access", protected, &.{"PNG"}, viewRule("")));
    try both(refused("auth record without view access", protected ++ "?token=" ++ user_file, 404, viewRule("@request.auth.verified = true")));
    try both(downloaded("auth record with view access", protected ++ "?token=" ++ user_file, &.{"PNG"}, viewRule("@request.auth.verified = false")));
    try both(refused("file in a view, rule fails", "/api/files/view1/al1h9ijdeojtsjy/300_Jsjq7RdBgA.png?token=" ++ user_file, 404, setUp));
    try both(downloaded("file in a view, rule holds", "/api/files/view1/84nmscqy84lsi1t/test_d61b33QdDU.txt?token=" ++ user_file, &.{"test"}, setUp));

    try both(refused("RateLimit rule - users:file", image, 429, limits(&.{ .{ "abc", 100 }, .{ "*:file", 100 }, .{ "users:file", 0 } })));
    try both(refused("RateLimit rule - *:file", image, 429, limits(&.{ .{ "abc", 100 }, .{ "*:file", 0 } })));
}

fn viewRule(comptime rule: Bytes) *const fn (Fixture) anyerror!void {
    return struct {
        fn before(f: Fixture) anyerror!void {
            try setUp(f);
            const arena = f.db.arena.allocator();
            const demo1 = try collections.findByNameOrId(f.db.app, arena, "demo1");
            demo1.view_rule = rule;
            var failure: events.Failure = .{};
            try db.save(f.db.app, arena, .{ .collection = demo1 }, &failure);
        }
    }.before;
}

fn limits(comptime rules: []const struct { Bytes, u32 }) *const fn (Fixture) anyerror!void {
    return struct {
        fn change(s: *Settings, arena: std.mem.Allocator) anyerror!void {
            const list = try arena.alloc(std.meta.Child(@TypeOf(s.rate_limits.rules)), rules.len);
            for (list, rules) |*to, from| to.* = .{ .label = from[0], .max_requests = from[1], .duration = 1 };
            s.rate_limits = .{ .enabled = true, .rules = list };
        }
        fn before(f: Fixture) anyerror!void {
            try setUp(f);
            try publish(f, change);
        }
    }.before;
}

test "TestConcurrentThumbsGeneration" {
    var t = try @import("../core/test_app.zig").TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try @import("../core/settings_query.zig").reload(t.app, arena);
    var request_hooks = hooks.Hooks.init(testing.allocator, testing.io);
    defer request_hooks.deinit();
    const router = try @import("base.zig").newRouter(arena);
    try copyStorage(&t);

    const demo1 = try collections.findByNameOrId(t.app, arena, "demo1");
    const field = &demo1.fields.getByName("file_one").?.file;
    field.protected = false;
    field.max_select = 1;
    field.max_size = 999999;
    field.thumbs = &.{ "111x111", "111x222", "111x333" };
    var failure: events.Failure = .{};
    try db.save(t.app, arena, .{ .collection = demo1 }, &failure);

    var timing: [64]@import("middlewares/rate_limit.zig").Slot = @splat(.{});
    const handler: @import("base.zig").Handler = .{ .app = t.app, .hooks = &request_hooks, .mux = try router.buildMux(), .timing = &timing };
    const Request = struct {
        fn run(h: *const @import("base.zig").Handler, size: Bytes) anyerror!u10 {
            var request_arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer request_arena.deinit();
            var e: @import("../tools/router/Event.zig") = .{
                .arena = request_arena.allocator(),
                .io = testing.io,
                .method = "GET",
                .remote = "192.0.2.1",
                .path = "/api/files/wsmn24bux7wo113/al1h9ijdeojtsjy/300_Jsjq7RdBgA.png",
                .query_string = try request_arena.allocator().print("thumb={s}", .{size}),
            };
            defer e.deinit();
            try h.serve(&e, null);
            return e.code;
        }
    };
    const sizes = [_]Bytes{ "111x111", "111x111", "111x222", "111x333" };
    var tasks: [sizes.len]std.Io.Future(anyerror!u10) = undefined; // Filled below.
    for (&tasks, sizes) |*task, size| task.* = try testing.io.concurrent(Request.run, .{ &handler, size });
    for (&tasks) |*task| try testing.expectEqual(200, try task.await(testing.io));
    for (sizes) |size| {
        const key = try arena.print("storage/wsmn24bux7wo113/al1h9ijdeojtsjy/thumbs_300_Jsjq7RdBgA.png/{s}_300_Jsjq7RdBgA.png", .{size});
        try t.tmp.dir.access(testing.io, key, .{});
    }
}
