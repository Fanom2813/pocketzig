// Partial port of: apis/record_auth_verification_request_test.go (3 of 10 table scenarios; missing: those with a setup or a body of Go code)
const scenario = @import("testing.zig");

test "TestRecordRequestVerification" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "not an auth collection",
            .method = "POST",
            .url = "/api/collections/demo1/request-verification",
            .body = "",
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "empty data",
            .method = "POST",
            .url = "/api/collections/users/request-verification",
            .body = "",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{\"email\":{\"code\":\"validation_required\",\"message\":\"Cannot be blank.\"}}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "invalid data",
            .method = "POST",
            .url = "/api/collections/users/request-verification",
            .body = "{\"email",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |case| try case.run();
}
