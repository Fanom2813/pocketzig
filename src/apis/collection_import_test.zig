// Ported from: apis/collection_import_test.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const scenario = @import("testing.zig");

/// The three new collections, and the index of the one that has one.
fn checkImported(f: scenario.Fixture, e: *Event) anyerror!void {
    try scenario.importCount(19)(f, e);
    var lease = try f.db.app.reader();
    defer lease.release();
    const sql = "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='import2' AND sql IS NOT NULL";
    const names = try @import("../db/query_run.zig").column([]const u8, e.arena, lease.connection, .{ .sql = sql });
    try std.testing.expectEqual(1, names.len);
    try std.testing.expectEqualStrings("idx_test", names[0]);
}

test "TestCollectionsImport" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "unauthorized",
            .method = "PUT",
            .url = "/api/collections/import",
            .expected_status = 401,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as regular user",
            .method = "PUT",
            .url = "/api/collections/import",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" } },
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "authorized as superuser + empty collections",
            .method = "PUT",
            .url = "/api/collections/import",
            .body = "{\"collections\":[]}",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"collections\":{\"code\":\"validation_required\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
            .after = scenario.importCount(16),
        },
        .{
            .name = "authorized as superuser + collections validator failure",
            .method = "PUT",
            .url = "/api/collections/import",
            .body = "{\n\t\t\t\t\"collections\":[\n\t\t\t\t\t{\"name\": \"import1\"},\n\t\t\t\t\t{\n\t\t\t\t\t\t\"name\": \"import2\",\n\t\t\t\t\t\t\"fields\": [\n\t\t\t\t\t\t\t{\n\t\t\t\t\t\t\t  \"id\": \"koih1lqx\",\n\t\t\t\t\t\t\t  \"name\": \"expand\",\n\t\t\t\t\t\t\t  \"type\": \"text\"\n\t\t\t\t\t\t\t}\n\t\t\t\t\t\t]\n\t\t\t\t\t}\n\t\t\t\t]\n\t\t\t}",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"collections\":{\"code\":\"validation_collections_import_failure\"", "import2", "fields" },
            .not_expected_content = &.{ "Raw error:" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnCollectionsImportRequest", .count = 1 }, .{ .name = "OnCollectionCreate", .count = 2 }, .{ .name = "OnCollectionCreateExecute", .count = 2 }, .{ .name = "OnCollectionAfterCreateError", .count = 2 }, .{ .name = "OnModelCreate", .count = 2 }, .{ .name = "OnModelCreateExecute", .count = 2 }, .{ .name = "OnModelAfterCreateError", .count = 2 } },
            .after = scenario.importCount(16),
        },
        .{
            .name = "authorized as superuser + non-validator failure",
            .method = "PUT",
            .url = "/api/collections/import",
            .body = "{\n\t\t\t\t\"collections\":[\n\t\t\t\t\t{\n\t\t\t\t\t\t\"name\": \"import1\",\n\t\t\t\t\t\t\"fields\": [\n\t\t\t\t\t\t\t{\n\t\t\t\t\t\t\t  \"id\": \"koih1lqx\",\n\t\t\t\t\t\t\t  \"name\": \"test\",\n\t\t\t\t\t\t\t  \"type\": \"text\"\n\t\t\t\t\t\t\t}\n\t\t\t\t\t\t]\n\t\t\t\t\t},\n\t\t\t\t\t{\n\t\t\t\t\t\t\"name\": \"import2\",\n\t\t\t\t\t\t\"fields\": [\n\t\t\t\t\t\t\t{\n\t\t\t\t\t\t\t  \"id\": \"koih1lqx\",\n\t\t\t\t\t\t\t  \"name\": \"test\",\n\t\t\t\t\t\t\t  \"type\": \"text\"\n\t\t\t\t\t\t\t}\n\t\t\t\t\t\t],\n\t\t\t\t\t\t\"indexes\": [\n\t\t\t\t\t\t\t\"create index idx_test on import2 (test)\"\n\t\t\t\t\t\t]\n\t\t\t\t\t}\n\t\t\t\t]\n\t\t\t}",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"collections\":{\"code\":\"validation_collections_import_failure\"", "Raw error:", "custom_error" },
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnCollectionsImportRequest", .count = 1 }, .{ .name = "OnCollectionCreate", .count = 1 }, .{ .name = "OnCollectionAfterCreateError", .count = 1 }, .{ .name = "OnModelCreate", .count = 1 }, .{ .name = "OnModelAfterCreateError", .count = 1 } },
            .before = scenario.rejectCollection,
            .after = scenario.importCount(16),
        },
        .{
            .name = "authorized as superuser + successful collections create",
            .method = "PUT",
            .url = "/api/collections/import",
            .body = "{\n\t\t\t\t\"collections\":[\n\t\t\t\t\t{\n\t\t\t\t\t\t\"name\": \"import1\",\n\t\t\t\t\t\t\"fields\": [\n\t\t\t\t\t\t\t{\n\t\t\t\t\t\t\t  \"id\": \"koih1lqx\",\n\t\t\t\t\t\t\t  \"name\": \"test\",\n\t\t\t\t\t\t\t  \"type\": \"text\"\n\t\t\t\t\t\t\t}\n\t\t\t\t\t\t]\n\t\t\t\t\t},\n\t\t\t\t\t{\n\t\t\t\t\t\t\"name\": \"import2\",\n\t\t\t\t\t\t\"fields\": [\n\t\t\t\t\t\t\t{\n\t\t\t\t\t\t\t  \"id\": \"koih1lqx\",\n\t\t\t\t\t\t\t  \"name\": \"test\",\n\t\t\t\t\t\t\t  \"type\": \"text\"\n\t\t\t\t\t\t\t}\n\t\t\t\t\t\t],\n\t\t\t\t\t\t\"indexes\": [\n\t\t\t\t\t\t\t\"create index idx_test on import2 (test)\"\n\t\t\t\t\t\t]\n\t\t\t\t\t},\n\t\t\t\t\t{\n\t\t\t\t\t\t\"name\": \"auth_without_fields\",\n\t\t\t\t\t\t\"type\": \"auth\"\n\t\t\t\t\t}\n\t\t\t\t]\n\t\t\t}",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 204,
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnCollectionsImportRequest", .count = 1 }, .{ .name = "OnCollectionCreate", .count = 3 }, .{ .name = "OnCollectionCreateExecute", .count = 3 }, .{ .name = "OnCollectionAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelCreate", .count = 3 }, .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 } },
            .after = checkImported,
        },
        .{
            .name = "authorized as superuser + create/update/delete",
            .method = "PUT",
            .url = "/api/collections/import",
            .body = "{\n\t\t\t\t\"deleteMissing\": true,\n\t\t\t\t\"collections\":[\n\t\t\t\t\t{\"name\": \"test123\"},\n\t\t\t\t\t{\n\t\t\t\t\t\t\"id\":\"wsmn24bux7wo113\",\n\t\t\t\t\t\t\"name\":\"demo1\",\n\t\t\t\t\t\t\"fields\":[\n\t\t\t\t\t\t\t{\n\t\t\t\t\t\t\t\t\"id\":\"_2hlxbmp\",\n\t\t\t\t\t\t\t\t\"name\":\"title\",\n\t\t\t\t\t\t\t\t\"type\":\"text\",\n\t\t\t\t\t\t\t\t\"required\":true\n\t\t\t\t\t\t\t}\n\t\t\t\t\t\t],\n\t\t\t\t\t\t\"indexes\": []\n\t\t\t\t\t}\n\t\t\t\t]\n\t\t\t}",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .expected_status = 204,
            .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnCollectionsImportRequest", .count = 1 }, .{ .name = "OnModelCreate", .count = 1 }, .{ .name = "OnModelCreateExecute", .count = 1 }, .{ .name = "OnModelAfterCreateSuccess", .count = 1 }, .{ .name = "OnCollectionCreate", .count = 1 }, .{ .name = "OnCollectionCreateExecute", .count = 1 }, .{ .name = "OnCollectionAfterCreateSuccess", .count = 1 }, .{ .name = "OnModelUpdate", .count = 1 }, .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnCollectionUpdate", .count = 1 }, .{ .name = "OnCollectionUpdateExecute", .count = 1 }, .{ .name = "OnCollectionAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelDelete", .count = 14 }, .{ .name = "OnModelAfterDeleteSuccess", .count = 14 }, .{ .name = "OnModelDeleteExecute", .count = 14 }, .{ .name = "OnCollectionDelete", .count = 9 }, .{ .name = "OnCollectionDeleteExecute", .count = 9 }, .{ .name = "OnCollectionAfterDeleteSuccess", .count = 9 }, .{ .name = "OnRecordAfterDeleteSuccess", .count = 5 }, .{ .name = "OnRecordDelete", .count = 5 }, .{ .name = "OnRecordDeleteExecute", .count = 5 } },
            .after = scenario.importCount(2),
        },
        .{
            .name = "OnCollectionsImportRequest tx body write check",
            .method = "PUT",
            .url = "/api/collections/import",
            .body = "{\n\t\t\t\t\"deleteMissing\": true,\n\t\t\t\t\"collections\":[\n\t\t\t\t\t{\"name\": \"test123\"},\n\t\t\t\t\t{\n\t\t\t\t\t\t\"id\":\"wsmn24bux7wo113\",\n\t\t\t\t\t\t\"name\":\"demo1\",\n\t\t\t\t\t\t\"fields\":[\n\t\t\t\t\t\t\t{\n\t\t\t\t\t\t\t\t\"id\":\"_2hlxbmp\",\n\t\t\t\t\t\t\t\t\"name\":\"title\",\n\t\t\t\t\t\t\t\t\"type\":\"text\",\n\t\t\t\t\t\t\t\t\"required\":true\n\t\t\t\t\t\t\t}\n\t\t\t\t\t\t],\n\t\t\t\t\t\t\"indexes\": []\n\t\t\t\t\t}\n\t\t\t\t]\n\t\t\t}",
            .headers = &.{ .{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY" } },
            .before = scenario.rollback("on_collections_import_request"),
            .expected_status = 400,
            .expected_events = &.{ .{ .name = "OnCollectionsImportRequest", .count = 1 } },
            .expected_content = &.{ "TX_ERROR" },
        },
    };
    for (cases) |item| try item.run();
}
