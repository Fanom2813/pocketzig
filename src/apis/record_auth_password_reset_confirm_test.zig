// Partial port of: apis/record_auth_password_reset_confirm_test.go (6 of 12 table scenarios; missing: those with a setup or a body of Go code)
const scenario = @import("testing.zig");

test "TestRecordConfirmPasswordReset" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "empty data",
            .method = "POST",
            .url = "/api/collections/users/confirm-password-reset",
            .body = "",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"password\":{\"code\":\"validation_required\"", "\"passwordConfirm\":{\"code\":\"validation_required\"", "\"token\":{\"code\":\"validation_required\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "invalid data format",
            .method = "POST",
            .url = "/api/collections/users/confirm-password-reset",
            .body = "{\"password",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "expired token and invalid password",
            .method = "POST",
            .url = "/api/collections/users/confirm-password-reset",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImV4cCI6MTY0MDk5MTY2MSwidHlwZSI6InBhc3N3b3JkUmVzZXQiLCJjb2xsZWN0aW9uSWQiOiJfcGJfdXNlcnNfYXV0aF8iLCJlbWFpbCI6InRlc3RAZXhhbXBsZS5jb20ifQ.5Tm6_6amQqOlX3urAnXlEdmxwG5qQJfiTg6U0hHR1hk\",\n\t\t\t\t\"password\":\"1234567\",\n\t\t\t\t\"passwordConfirm\":\"7654321\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"token\":{\"code\":\"validation_invalid_token\"", "\"password\":{\"code\":\"validation_length_out_of_range\"", "\"passwordConfirm\":{\"code\":\"validation_values_mismatch\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non-password reset token",
            .method = "POST",
            .url = "/api/collections/users/confirm-password-reset",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6InZlcmlmaWNhdGlvbiIsImNvbGxlY3Rpb25JZCI6Il9wYl91c2Vyc19hdXRoXyIsImVtYWlsIjoidGVzdEBleGFtcGxlLmNvbSJ9.SetHpu2H-x-q4TIUz-xiQjwi7MNwLCLvSs4O0hUSp0E\",\n\t\t\t\t\"password\":\"1234567!\",\n\t\t\t\t\"passwordConfirm\":\"1234567!\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"token\":{\"code\":\"validation_invalid_token\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non auth collection",
            .method = "POST",
            .url = "/api/collections/demo1/confirm-password-reset?expand=rel,missing",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6InBhc3N3b3JkUmVzZXQiLCJjb2xsZWN0aW9uSWQiOiJfcGJfdXNlcnNfYXV0aF8iLCJlbWFpbCI6InRlc3RAZXhhbXBsZS5jb20ifQ.xR-xq1oHDy0D8Q4NDOAEyYKGHWd_swzoiSoL8FLFBHY\",\n\t\t\t\t\"password\":\"1234567!\",\n\t\t\t\t\"passwordConfirm\":\"1234567!\"\n\t\t\t}",
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "different auth collection",
            .method = "POST",
            .url = "/api/collections/clients/confirm-password-reset?expand=rel,missing",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6InBhc3N3b3JkUmVzZXQiLCJjb2xsZWN0aW9uSWQiOiJfcGJfdXNlcnNfYXV0aF8iLCJlbWFpbCI6InRlc3RAZXhhbXBsZS5jb20ifQ.xR-xq1oHDy0D8Q4NDOAEyYKGHWd_swzoiSoL8FLFBHY\",\n\t\t\t\t\"password\":\"1234567!\",\n\t\t\t\t\"passwordConfirm\":\"1234567!\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{\"token\":{\"code\":\"validation_token_collection_mismatch\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |case| try case.run();
}
