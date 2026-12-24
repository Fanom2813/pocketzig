// Partial port of: apis/record_auth_verification_confirm_test.go (8 of 13 table scenarios; missing: those with a setup or a body of Go code)
const scenario = @import("testing.zig");

test "TestRecordConfirmVerification" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "empty data",
            .method = "POST",
            .url = "/api/collections/users/confirm-verification",
            .body = "",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"token\":{\"code\":\"validation_required\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "invalid data format",
            .method = "POST",
            .url = "/api/collections/users/confirm-verification",
            .body = "{\"password",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "expired token",
            .method = "POST",
            .url = "/api/collections/users/confirm-verification",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImV4cCI6MTY0MDk5MTY2MSwidHlwZSI6InZlcmlmaWNhdGlvbiIsImNvbGxlY3Rpb25JZCI6Il9wYl91c2Vyc19hdXRoXyIsImVtYWlsIjoidGVzdEBleGFtcGxlLmNvbSJ9.qqelNNL2Udl6K_TJ282sNHYCpASgA6SIuSVKGfBHMZU\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"token\":{\"code\":\"validation_invalid_token\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non-verification token",
            .method = "POST",
            .url = "/api/collections/users/confirm-verification",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6InBhc3N3b3JkUmVzZXQiLCJjb2xsZWN0aW9uSWQiOiJfcGJfdXNlcnNfYXV0aF8iLCJlbWFpbCI6InRlc3RAZXhhbXBsZS5jb20ifQ.xR-xq1oHDy0D8Q4NDOAEyYKGHWd_swzoiSoL8FLFBHY\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"token\":{\"code\":\"validation_invalid_token\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non auth collection",
            .method = "POST",
            .url = "/api/collections/demo1/confirm-verification?expand=rel,missing",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6InZlcmlmaWNhdGlvbiIsImNvbGxlY3Rpb25JZCI6Il9wYl91c2Vyc19hdXRoXyIsImVtYWlsIjoidGVzdEBleGFtcGxlLmNvbSJ9.SetHpu2H-x-q4TIUz-xiQjwi7MNwLCLvSs4O0hUSp0E\"\n\t\t\t}",
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "different auth collection",
            .method = "POST",
            .url = "/api/collections/clients/confirm-verification?expand=rel,missing",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6InZlcmlmaWNhdGlvbiIsImNvbGxlY3Rpb25JZCI6Il9wYl91c2Vyc19hdXRoXyIsImVtYWlsIjoidGVzdEBleGFtcGxlLmNvbSJ9.SetHpu2H-x-q4TIUz-xiQjwi7MNwLCLvSs4O0hUSp0E\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{\"token\":{\"code\":\"validation_token_collection_mismatch\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "valid token (already verified)",
            .method = "POST",
            .url = "/api/collections/users/confirm-verification",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6Im9hcDY0MGNvdDR5cnUycyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6InZlcmlmaWNhdGlvbiIsImNvbGxlY3Rpb25JZCI6Il9wYl91c2Vyc19hdXRoXyIsImVtYWlsIjoidGVzdDJAZXhhbXBsZS5jb20ifQ.QQmM3odNFVk6u4J4-5H8IBM3dfk9YCD7mPW-8PhBAI8\"\n\t\t\t}",
            .expected_status = 204,
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordConfirmVerificationRequest", .count = 1 } },
        },
        .{
            .name = "valid verification token from a collection without allowed login",
            .method = "POST",
            .url = "/api/collections/nologin/confirm-verification",
            .body = "{\n\t\t\t\t\"token\":\"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpZCI6ImRjNDlrNmpnZWpuNDBoMyIsImV4cCI6MjUyNDYwNDQ2MSwidHlwZSI6InZlcmlmaWNhdGlvbiIsImNvbGxlY3Rpb25JZCI6ImtwdjcwOXNrMmxxYnFrOCIsImVtYWlsIjoidGVzdEBleGFtcGxlLmNvbSJ9.5GmuZr4vmwk3Cb_3ZZWNxwbE75KZC-j71xxIPR9AsVw\"\n\t\t\t}",
            .expected_status = 204,
            .expected_content = &.{  },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordConfirmVerificationRequest", .count = 1 }, .{ .name = "OnModelUpdate", .count = 1 }, .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 }, .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 } },
        },
    };
    for (cases) |case| try case.run();
}
