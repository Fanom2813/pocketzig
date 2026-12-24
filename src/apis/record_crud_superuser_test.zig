// Ported from: apis/record_crud_superuser_test.go
const scenario = @import("testing.zig");

test "TestRecordCrudSuperuserList" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "GET",
            .url = "/api/collections/_superusers/records",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non-superusers auth",
            .method = "GET",
            .url = "/api/collections/_superusers/records",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superusers auth",
            .method = "GET",
            .url = "/api/collections/_superusers/records",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 200,
            .expected_content = &.{ "\"page\":1", "\"perPage\":30", "\"totalPages\":1", "\"totalItems\":4", "\"items\":[{" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordsListRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 4 } },
        },
    };
    for (cases) |case| try case.run();
}

test "TestRecordCrudSuperuserView" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "GET",
            .url = "/api/collections/_superusers/records/sywbhecnh46rhm0",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non-superusers auth",
            .method = "GET",
            .url = "/api/collections/_superusers/records/sywbhecnh46rhm0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superusers auth",
            .method = "GET",
            .url = "/api/collections/_superusers/records/sywbhecnh46rhm0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 200,
            .expected_content = &.{ "\"id\":\"sywbhecnh46rhm0\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordViewRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 } },
        },
    };
    for (cases) |case| try case.run();
}

test "TestRecordCrudSuperuserDelete" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "DELETE",
            .url = "/api/collections/_superusers/records/sbmbsdb40jyxf7h",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non-superusers auth",
            .method = "DELETE",
            .url = "/api/collections/_superusers/records/sbmbsdb40jyxf7h",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superusers auth",
            .method = "DELETE",
            .url = "/api/collections/_superusers/records/sbmbsdb40jyxf7h",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 204,
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordDeleteRequest", .count = 1 }, .{ .name = "OnModelDelete", .count = 4 }, .{ .name = "OnModelDeleteExecute", .count = 4 }, .{ .name = "OnModelAfterDeleteSuccess", .count = 4 }, .{ .name = "OnRecordDelete", .count = 4 }, .{ .name = "OnRecordDeleteExecute", .count = 4 }, .{ .name = "OnRecordAfterDeleteSuccess", .count = 4 } },
        },
        .{
            .name = "delete the last superuser",
            .method = "DELETE",
            .url = "/api/collections/_superusers/records/sywbhecnh46rhm0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordDeleteRequest", .count = 1 }, .{ .name = "OnModelDelete", .count = 1 }, .{ .name = "OnModelAfterDeleteError", .count = 1 }, .{ .name = "OnRecordDelete", .count = 1 }, .{ .name = "OnRecordAfterDeleteError", .count = 1 } },
            .before = scenario.lastSuperuser,
        },
    };
    for (cases) |case| try case.run();
}

test "TestRecordCrudSuperuserCreate" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "POST",
            .url = "/api/collections/_superusers/records",
            .body = "{\n\t\t\t\"email\":           \"test_new@example.com\",\n\t\t\t\"password\":        \"1234567890\",\n\t\t\t\"passwordConfirm\": \"1234567890\",\n\t\t\t\"verified\":        false\n\t\t}",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non-superusers auth",
            .method = "POST",
            .url = "/api/collections/_superusers/records",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .body = "{\n\t\t\t\"email\":           \"test_new@example.com\",\n\t\t\t\"password\":        \"1234567890\",\n\t\t\t\"passwordConfirm\": \"1234567890\",\n\t\t\t\"verified\":        false\n\t\t}",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superusers auth",
            .method = "POST",
            .url = "/api/collections/_superusers/records",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .body = "{\n\t\t\t\"email\":           \"test_new@example.com\",\n\t\t\t\"password\":        \"1234567890\",\n\t\t\t\"passwordConfirm\": \"1234567890\",\n\t\t\t\"verified\":        false\n\t\t}",
            .expected_status = 200,
            .expected_content = &.{ "\"collectionName\":\"_superusers\"", "\"email\":\"test_new@example.com\"", "\"verified\":true" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelCreate", .count = 1 }, .{ .name = "OnModelCreateExecute", .count = 1 }, .{ .name = "OnModelAfterCreateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnRecordCreate", .count = 1 }, .{ .name = "OnRecordCreateExecute", .count = 1 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 } },
        },
    };
    for (cases) |case| try case.run();
}

test "TestRecordCrudSuperuserUpdate" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "guest",
            .method = "PATCH",
            .url = "/api/collections/_superusers/records/sywbhecnh46rhm0",
            .body = "{\n\t\t\t\"email\":    \"test_new@example.com\",\n\t\t\t\"verified\": true\n\t\t}",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non-superusers auth",
            .method = "PATCH",
            .url = "/api/collections/_superusers/records/sywbhecnh46rhm0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .body = "{\n\t\t\t\"email\":    \"test_new@example.com\",\n\t\t\t\"verified\": true\n\t\t}",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "superusers auth",
            .method = "PATCH",
            .url = "/api/collections/_superusers/records/sywbhecnh46rhm0",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .body = "{\n\t\t\t\"email\":    \"test_new@example.com\",\n\t\t\t\"verified\": true\n\t\t}",
            .expected_status = 200,
            .expected_content = &.{ "\"collectionName\":\"_superusers\"", "\"id\":\"sywbhecnh46rhm0\"", "\"email\":\"test_new@example.com\"", "\"verified\":true" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRecordUpdateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelUpdate", .count = 1 }, .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 }, .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 } },
        },
    };
    for (cases) |case| try case.run();
}
