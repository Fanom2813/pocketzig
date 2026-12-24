// Partial port of: apis/record_auth_refresh_test.go (8 of 11 table scenarios; missing: those with a setup or a body of Go code)
const scenario = @import("testing.zig");

test "TestRecordAuthRefresh" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "unauthorized",
            .method = "POST",
            .url = "/api/collections/users/auth-refresh",
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superuser trying to refresh the auth of another auth collection",
            .method = "POST",
            .url = "/api/collections/users/auth-refresh",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "auth record + not an auth collection",
            .method = "POST",
            .url = "/api/collections/demo1/auth-refresh",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "auth record + different auth collection",
            .method = "POST",
            .url = "/api/collections/clients/auth-refresh?expand=rel,missing",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "auth record + same auth collection as the token",
            .method = "POST",
            .url = "/api/collections/users/auth-refresh?expand=rel,missing",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 200,
            .expected_content = &.{ "\"token\":", "\"record\":", "\"id\":\"4q1xlclmfloku33\"", "\"emailVisibility\":false", "\"email\":\"test@example.com\"", "\"expand\":", "\"rel\":", "\"id\":\"llvuca81nly1qls\"" },
            .not_expected_content = &.{ "\"missing\":", "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthRefreshRequest", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 } },
        },
        .{
            .name = "auth record + same auth collection as the token but static/unrefreshable",
            .method = "POST",
            .url = "/api/collections/users/auth-refresh",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6ZmFsc2V9.4IsO6YMsR19crhwl_YWzvRH8pfq2Ri4Gv2dzGyneLak" } },
            .expected_status = 200,
            .expected_content = &.{ "\"token\":\"eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6ZmFsc2V9.4IsO6YMsR19crhwl_YWzvRH8pfq2Ri4Gv2dzGyneLak\"", "\"record\":", "\"id\":\"4q1xlclmfloku33\"", "\"emailVisibility\":false", "\"email\":\"test@example.com\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthRefreshRequest", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 } },
        },
        .{
            .name = "unverified auth record in onlyVerified collection",
            .method = "POST",
            .url = "/api/collections/clients/auth-refresh",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6Im8xeTBkZDBzcGQ3ODZtZCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoidjg1MXE0cjc5MHJoa25sIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.Zi0yXE-CNmnbTdVaQEzYZVuECqRdn3LgEM6pmB3XWBE" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthRefreshRequest", .count = 1 } },
        },
        .{
            .name = "verified auth record in onlyVerified collection",
            .method = "POST",
            .url = "/api/collections/clients/auth-refresh",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImdrMzkwcWVnczR5NDd3biIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoidjg1MXE0cjc5MHJoa25sIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.0ONnm_BsvPRZyDNT31GN1CKUB6uQRxvVvQ-Wc9AZfG0" } },
            .expected_status = 200,
            .expected_content = &.{ "\"token\":", "\"record\":", "\"id\":\"gk390qegs4y47wn\"", "\"verified\":true", "\"email\":\"test@example.com\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthRefreshRequest", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 } },
        },
    };
    for (cases) |case| try case.run();
}
