// Ported from: apis/record_auth_impersonate_test.go
const scenario = @import("testing.zig");

test "TestRecordAuthImpersonate" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "unauthorized",
            .method = "POST",
            .url = "/api/collections/users/impersonate/4q1xlclmfloku33",
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as different user",
            .method = "POST",
            .url = "/api/collections/users/impersonate/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6Im9hcDY0MGNvdDR5cnUycyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.GfJo6EHIobgas_AXt-M-tj5IoQendPnrkMSe9ExuSEY" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as the same user",
            .method = "POST",
            .url = "/api/collections/users/impersonate/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as superuser",
            .method = "POST",
            .url = "/api/collections/users/impersonate/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 200,
            .expected_content = &.{ "\"token\":\"", "\"id\":\"4q1xlclmfloku33\"", "\"record\":{" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 } },
        },
        .{
            .name = "authorized as superuser with custom invalid duration",
            .method = "POST",
            .url = "/api/collections/users/impersonate/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .body = "{\"duration\":-1}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"duration\":{" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as superuser with custom valid duration",
            .method = "POST",
            .url = "/api/collections/users/impersonate/4q1xlclmfloku33",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .body = "{\"duration\":100}",
            .expected_status = 200,
            .expected_content = &.{ "\"token\":\"", "\"id\":\"4q1xlclmfloku33\"", "\"record\":{" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 } },
        },
    };
    for (cases) |case| try case.run();
}
