// Partial port of: apis/middlewares_test.go (missing: Go panic)
// Go panic at Go lines 16, 29
const scenario = @import("testing.zig");
const m = @import("middlewares.zig");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");

fn reply(e: *Event) Event.Error!void {
    try e.string(200, "test123");
}

fn route(comptime path: []const u8, comptime middleware: ?Router.Middleware, comptime ips: ?[]const []const u8) *const fn (scenario.Fixture) anyerror!void {
    return struct {
        fn setup(f: scenario.Fixture) anyerror!void {
            if (ips) |values| {
                const app = f.db.app;
                const arena = f.db.arena.allocator();
                var settings = try @import("../core/settings_query.zig").cloneCurrent(app, arena);
                settings.trusted_proxy.headers = &.{"x-test-ip"};
                settings.superuser_ips = values;
                var failure: @import("../core/events.zig").Failure = .{};
                try @import("../core/settings_query.zig").save(app, arena, &settings, &failure);
            }
            const r = try f.router.get(path, reply);
            if (middleware) |h| try r.bind(h);
        }
    }.setup;
}

test "TestPanicRecover" {
    const cases = [_]scenario.ApiScenario{
    };
    for (cases) |item| try item.run();
}

test "TestRejectUnknownToken" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "no auth token",
            .method = "GET",
            .url = "/my/test",
            .before = route("/my/test", null, null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid auth token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test", null, null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "invalid/expired auth token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoxNjQwOTkxNjYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.2D3tmqPn3vc5LoqqCz8V-iCDVXo9soYiH0d32G7FQT4" } },
            .before = route("/my/test", null, null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "unknown token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "Bearer abc" } },
            .before = route("/my/test", null, null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |item| try item.run();
}

test "TestRequireGuestOnly" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "valid regular user token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test", m.requireGuestOnly, null),
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid superuser auth token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = route("/my/test", m.requireGuestOnly, null),
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "expired/invalid token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoxNjQwOTkxNjYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.2D3tmqPn3vc5LoqqCz8V-iCDVXo9soYiH0d32G7FQT4" } },
            .before = route("/my/test", m.requireGuestOnly, null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "guest",
            .method = "GET",
            .url = "/my/test",
            .before = route("/my/test", m.requireGuestOnly, null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |item| try item.run();
}

test "TestRequireAuth" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "GET",
            .url = "/my/test",
            .before = route("/my/test", m.requireAuth(&.{}), null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "expired token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoxNjQwOTkxNjYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.2D3tmqPn3vc5LoqqCz8V-iCDVXo9soYiH0d32G7FQT4" } },
            .before = route("/my/test", m.requireAuth(&.{}), null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "invalid token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6ImZpbGUiLCJjb2xsZWN0aW9uSWQiOiJwYmNfMzE0MjYzNTgyMyJ9.Lupz541xRvrktwkrl55p5pPCF77T69ZRsohsIcb2dxc" } },
            .before = route("/my/test", m.requireAuth(&.{}), null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid record auth token with no collection restrictions",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test", m.requireAuth(&.{}), null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
        },
        .{
            .name = "valid record static auth token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6ZmFsc2V9.4IsO6YMsR19crhwl_YWzvRH8pfq2Ri4Gv2dzGyneLak" } },
            .before = route("/my/test", m.requireAuth(&.{}), null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
        },
        .{
            .name = "valid record auth token with collection not in the restricted list",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = route("/my/test", m.requireAuth(&.{"users", "demo1"}), null),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid record auth token with collection in the restricted list",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = route("/my/test", m.requireAuth(&.{"users", "_superusers"}), null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
        },
        .{
            .name = "valid record auth token with Bearer case-insensitive prefix",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "BeArEr eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test", m.requireAuth(&.{}), null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
        },
    };
    for (cases) |item| try item.run();
}

test "TestRequireSuperuserAuth" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "GET",
            .url = "/my/test",
            .before = route("/my/test", m.requireSuperuserAuth, null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "expired/invalid token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjE2NDA5OTE2NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.0pDcBPGDpL2Khh76ivlRi7ugiLBSYvasct3qpHV3rfs" } },
            .before = route("/my/test", m.requireSuperuserAuth, null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid regular user auth token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test", m.requireSuperuserAuth, null),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid superuser auth token",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = route("/my/test", m.requireSuperuserAuth, null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
        },
    };
    for (cases) |item| try item.run();
}

test "TestRequireSuperuserOrOwnerAuth" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "GET",
            .url = "/my/test/4q1xlclmfloku33",
            .before = route("/my/test/{id}", m.requireSuperuserOrOwnerAuth(""), null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "expired/invalid token",
            .method = "GET",
            .url = "/my/test/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjE2NDA5OTE2NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.0pDcBPGDpL2Khh76ivlRi7ugiLBSYvasct3qpHV3rfs" } },
            .before = route("/my/test/{id}", m.requireSuperuserOrOwnerAuth(""), null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid record auth token (different user)",
            .method = "GET",
            .url = "/my/test/oap640cot4yru2s",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test/{id}", m.requireSuperuserOrOwnerAuth(""), null),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid record auth token (owner)",
            .method = "GET",
            .url = "/my/test/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test/{id}", m.requireSuperuserOrOwnerAuth(""), null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
        },
        .{
            .name = "valid record auth token (owner + non-matching custom owner param)",
            .method = "GET",
            .url = "/my/test/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test/{id}", m.requireSuperuserOrOwnerAuth("test"), null),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid record auth token (owner + matching custom owner param)",
            .method = "GET",
            .url = "/my/test/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test/{test}", m.requireSuperuserOrOwnerAuth("test"), null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
        },
        .{
            .name = "valid superuser auth token",
            .method = "GET",
            .url = "/my/test/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = route("/my/test/{id}", m.requireSuperuserOrOwnerAuth(""), null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
        },
    };
    for (cases) |item| try item.run();
}

test "TestRequireSameCollectionContextAuth" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "GET",
            .url = "/my/test/_pb_users_auth_",
            .before = route("/my/test/{collection}", m.requireSameCollectionContextAuth(""), null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "expired/invalid token",
            .method = "GET",
            .url = "/my/test/_pb_users_auth_",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoxNjQwOTkxNjYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.2D3tmqPn3vc5LoqqCz8V-iCDVXo9soYiH0d32G7FQT4" } },
            .before = route("/my/test/{collection}", m.requireSameCollectionContextAuth(""), null),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid record auth token (different collection)",
            .method = "GET",
            .url = "/my/test/clients",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test/{collection}", m.requireSameCollectionContextAuth(""), null),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid record auth token (same collection)",
            .method = "GET",
            .url = "/my/test/_pb_users_auth_",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test/{collection}", m.requireSameCollectionContextAuth(""), null),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
        },
        .{
            .name = "valid record auth token (non-matching/missing collection param)",
            .method = "GET",
            .url = "/my/test/_pb_users_auth_",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test/{id}", m.requireSuperuserOrOwnerAuth(""), null),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid record auth token (matching custom collection param)",
            .method = "GET",
            .url = "/my/test/_pb_users_auth_",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test/{test}", m.requireSuperuserOrOwnerAuth("test"), null),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superuser no exception check",
            .method = "GET",
            .url = "/my/test/_pb_users_auth_",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = route("/my/test/{collection}", m.requireSameCollectionContextAuth(""), null),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |item| try item.run();
}

test "TestSuperuserIPsWhitelist" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest with non-matching IP",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "x-test-ip", .value = "127.0.0.1" } },
            .before = route("/my/test", null, &.{"0.0.0.0"}),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "regular user with non-matching IP",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "x-test-ip", .value = "127.0.0.1" }, .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = route("/my/test", null, &.{"0.0.0.0"}),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superuser with non-matching IP",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "x-test-ip", .value = "127.0.0.1" }, .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = route("/my/test", null, &.{"0.0.0.0"}),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superuser with matching IP",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "x-test-ip", .value = "127.0.0.1" }, .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = route("/my/test", null, &.{"0.0.0.0", "127.0.0.1"}),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superuser with no whitelisted IPs",
            .method = "GET",
            .url = "/my/test",
            .headers = &.{ .{ .key = "x-test-ip", .value = "127.0.0.1" }, .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = route("/my/test", null, &.{}),
            .expected_status = 200,
            .expected_content = &.{ "test123" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |item| try item.run();
}
