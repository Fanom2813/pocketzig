// Ported from: apis/cron_test.go
const scenario = @import("testing.zig");
fn clearCron(f: scenario.Fixture) anyerror!void {
    f.db.app.cron().removeAll();
}

test "TestCronsList" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "unauthorized",
            .method = "GET",
            .url = "/api/crons",
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as regular user",
            .method = "GET",
            .url = "/api/crons",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as superuser (empty list)",
            .method = "GET",
            .url = "/api/crons",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = clearCron,
            .expected_status = 200,
            .expected_content = &.{ "[]" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as superuser",
            .method = "GET",
            .url = "/api/crons",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 200,
            .expected_content = &.{ "{\"id\":\"__pbLogsCleanup__\",\"expression\":\"0 */6 * * *\"}", "{\"id\":\"__pbDBOptimize__\",\"expression\":\"0 */12 * * *\"}", "{\"id\":\"__pbMFACleanup__\",\"expression\":\"0 * * * *\"}", "{\"id\":\"__pbOTPCleanup__\",\"expression\":\"0 * * * *\"}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |item| try item.run();
}

test "TestCronsRun" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "unauthorized",
            .method = "POST",
            .url = "/api/crons/test",
            .before = scenario.setupCron,
            .after = scenario.cronCount(0),
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as regular user",
            .method = "POST",
            .url = "/api/crons/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .before = scenario.setupCron,
            .after = scenario.cronCount(0),
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as superuser (missing job)",
            .method = "POST",
            .url = "/api/crons/missing",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = scenario.setupCron,
            .after = scenario.cronCount(0),
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as superuser (existing job)",
            .method = "POST",
            .url = "/api/crons/test",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = scenario.setupCron,
            .after = scenario.cronCount(1),
            .expected_status = 204,
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |item| try item.run();
}
