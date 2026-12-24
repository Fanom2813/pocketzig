// Ported from: apis/record_crud_otp_test.go
const scenario = @import("testing.zig");

test "TestRecordCrudOTPList" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "GET",
            .url = "/api/collections/_otps/records",
            .expected_status = 200,
            .expected_content = &.{ "\"page\":1", "\"perPage\":30", "\"totalItems\":0", "\"totalPages\":0", "\"items\":[]" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordsListRequest", .count = 1 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "regular auth with otps",
            .method = "GET",
            .url = "/api/collections/_otps/records",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 200,
            .expected_content = &.{ "\"page\":1", "\"perPage\":30", "\"totalItems\":1", "\"totalPages\":1", "\"id\":\"user1_0\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordsListRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "regular auth without otps",
            .method = "GET",
            .url = "/api/collections/_otps/records",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImdrMzkwcWVnczR5NDd3biIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoidjg1MXE0cjc5MHJoa25sIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.0ONnm_BsvPRZyDNT31GN1CKUB6uQRxvVvQ-Wc9AZfG0" } },
            .expected_status = 200,
            .expected_content = &.{ "\"page\":1", "\"perPage\":30", "\"totalItems\":0", "\"totalPages\":0", "\"items\":[]" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordsListRequest", .count = 1 } },
            .before = scenario.stubOtps,
        },
    };
    for (cases) |case| try case.run();
}

test "TestRecordCrudOTPView" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "GET",
            .url = "/api/collections/_otps/records/user1_0",
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "non-owner",
            .method = "GET",
            .url = "/api/collections/_otps/records/user1_0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImdrMzkwcWVnczR5NDd3biIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoidjg1MXE0cjc5MHJoa25sIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.0ONnm_BsvPRZyDNT31GN1CKUB6uQRxvVvQ-Wc9AZfG0" } },
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "owner",
            .method = "GET",
            .url = "/api/collections/_otps/records/user1_0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 200,
            .expected_content = &.{ "\"id\":\"user1_0\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordViewRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 } },
            .before = scenario.stubOtps,
        },
    };
    for (cases) |case| try case.run();
}

test "TestRecordCrudOTPDelete" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "DELETE",
            .url = "/api/collections/_otps/records/user1_0",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "non-owner auth",
            .method = "DELETE",
            .url = "/api/collections/_otps/records/user1_0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImdrMzkwcWVnczR5NDd3biIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoidjg1MXE0cjc5MHJoa25sIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.0ONnm_BsvPRZyDNT31GN1CKUB6uQRxvVvQ-Wc9AZfG0" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "owner regular auth",
            .method = "DELETE",
            .url = "/api/collections/_otps/records/user1_0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "superusers auth",
            .method = "DELETE",
            .url = "/api/collections/_otps/records/user1_0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 204,
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordDeleteRequest", .count = 1 }, .{ .name = "OnModelDelete", .count = 1 }, .{ .name = "OnModelDeleteExecute", .count = 1 }, .{ .name = "OnModelAfterDeleteSuccess", .count = 1 }, .{ .name = "OnRecordDelete", .count = 1 }, .{ .name = "OnRecordDeleteExecute", .count = 1 }, .{ .name = "OnRecordAfterDeleteSuccess", .count = 1 } },
            .before = scenario.stubOtps,
        },
    };
    for (cases) |case| try case.run();
}

test "TestRecordCrudOTPCreate" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "POST",
            .url = "/api/collections/_otps/records",
            .body = "{\n\t\t\t\"recordRef\":     \"4q1xlclmfloku33\",\n\t\t\t\"collectionRef\": \"_pb_users_auth_\",\n\t\t\t\"password\":      \"abc\"\n\t\t}",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "owner regular auth",
            .method = "POST",
            .url = "/api/collections/_otps/records",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .body = "{\n\t\t\t\"recordRef\":     \"4q1xlclmfloku33\",\n\t\t\t\"collectionRef\": \"_pb_users_auth_\",\n\t\t\t\"password\":      \"abc\"\n\t\t}",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "superusers auth",
            .method = "POST",
            .url = "/api/collections/_otps/records",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .body = "{\n\t\t\t\"recordRef\":     \"4q1xlclmfloku33\",\n\t\t\t\"collectionRef\": \"_pb_users_auth_\",\n\t\t\t\"password\":      \"abc\"\n\t\t}",
            .expected_status = 200,
            .expected_content = &.{ "\"recordRef\":\"4q1xlclmfloku33\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelCreate", .count = 1 }, .{ .name = "OnModelCreateExecute", .count = 1 }, .{ .name = "OnModelAfterCreateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnRecordCreate", .count = 1 }, .{ .name = "OnRecordCreateExecute", .count = 1 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 } },
            .before = scenario.stubOtps,
        },
    };
    for (cases) |case| try case.run();
}

test "TestRecordCrudOTPUpdate" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "PATCH",
            .url = "/api/collections/_otps/records/user1_0",
            .body = "{\n\t\t\t\"password\":\"abc\"\n\t\t}",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "owner regular auth",
            .method = "PATCH",
            .url = "/api/collections/_otps/records/user1_0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .body = "{\n\t\t\t\"password\":\"abc\"\n\t\t}",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .before = scenario.stubOtps,
        },
        .{
            .name = "superusers auth",
            .method = "PATCH",
            .url = "/api/collections/_otps/records/user1_0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .body = "{\n\t\t\t\"password\":\"abc\"\n\t\t}",
            .expected_status = 200,
            .expected_content = &.{ "\"id\":\"user1_0\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordUpdateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelUpdate", .count = 1 }, .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 }, .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 } },
            .before = scenario.stubOtps,
        },
    };
    for (cases) |case| try case.run();
}
