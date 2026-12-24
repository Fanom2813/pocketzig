// Partial port of: apis/record_auth_email_change_confirm_test.go (7 of 11 table scenarios; missing: those with a setup or a body of Go code)
const scenario = @import("testing.zig");

test "TestRecordConfirmEmailChange" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "not an auth collection",
            .method = "POST",
            .url = "/api/collections/demo1/confirm-email-change",
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "empty data",
            .method = "POST",
            .url = "/api/collections/users/confirm-email-change",
            .body = "",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":", "\"token\":{\"code\":\"validation_required\"", "\"password\":{\"code\":\"validation_required\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "invalid data",
            .method = "POST",
            .url = "/api/collections/users/confirm-email-change",
            .body = "{\"token",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "expired token and correct password",
            .method = "POST",
            .url = "/api/collections/users/confirm-email-change",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImNvbGxlY3Rpb25JZCI6Il9wYl91c2Vyc19hdXRoXyIsInR5cGUiOiJlbWFpbENoYW5nZSIsImVtYWlsIjoidGVzdEBleGFtcGxlLmNvbSIsIm5ld0VtYWlsIjoiY2hhbmdlQGV4YW1wbGUuY29tIiwiZXhwIjoxNjQwOTkxNjYxfQ.dff842MO0mgRTHY8dktp0dqG9-7LGQOgRuiAbQpYBls\",\n\t\t\t\t\"password\":\"1234567890\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"token\":{", "\"code\":\"validation_invalid_token\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non-email change token",
            .method = "POST",
            .url = "/api/collections/users/confirm-email-change",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo\",\n\t\t\t\t\"password\":\"1234567890\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"token\":{", "\"code\":\"validation_invalid_token_payload\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid token and incorrect password",
            .method = "POST",
            .url = "/api/collections/users/confirm-email-change",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImNvbGxlY3Rpb25JZCI6Il9wYl91c2Vyc19hdXRoXyIsInR5cGUiOiJlbWFpbENoYW5nZSIsImVtYWlsIjoidGVzdEBleGFtcGxlLmNvbSIsIm5ld0VtYWlsIjoiY2hhbmdlQGV4YW1wbGUuY29tIiwiZXhwIjoyNTI0NjA0NDYxfQ.Y7mVlaEPhJiNPoIvIqbIosZU4c4lEhwysOrRR8c95iU\",\n\t\t\t\t\"password\":\"1234567891\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"password\":{", "\"code\":\"validation_invalid_password\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid token in different auth collection",
            .method = "POST",
            .url = "/api/collections/clients/confirm-email-change",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImNvbGxlY3Rpb25JZCI6Il9wYl91c2Vyc19hdXRoXyIsInR5cGUiOiJlbWFpbENoYW5nZSIsImVtYWlsIjoidGVzdEBleGFtcGxlLmNvbSIsIm5ld0VtYWlsIjoiY2hhbmdlQGV4YW1wbGUuY29tIiwiZXhwIjoyNTI0NjA0NDYxfQ.Y7mVlaEPhJiNPoIvIqbIosZU4c4lEhwysOrRR8c95iU\",\n\t\t\t\t\"password\":\"1234567890\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"token\":{\"code\":\"validation_token_collection_mismatch\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |case| try case.run();
}
