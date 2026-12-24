// Ported from: apis/health_test.go
const scenario = @import("testing.zig");

test "TestHealthAPI" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "GET health status (guest)",
            .method = "GET",
            .url = "/api/health",
            .expected_status = 200,
            .expected_content = &.{ "\"code\":200", "\"data\":{}" },
            .not_expected_content = &.{ "canBackup", "realIP", "possibleProxyHeader" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "GET health status (regular user)",
            .method = "GET",
            .url = "/api/health",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 200,
            .expected_content = &.{ "\"code\":200", "\"data\":{}" },
            .not_expected_content = &.{ "canBackup", "realIP", "possibleProxyHeader" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "GET health status (superuser)",
            .method = "GET",
            .url = "/api/health",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 200,
            .expected_content = &.{ "\"code\":200", "\"data\":{", "\"canBackup\":true", "\"realIP\"", "\"possibleProxyHeader\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |item| try item.run();
}
