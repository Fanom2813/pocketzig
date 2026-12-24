// Partial port of: apis/record_auth_methods_test.go (4 of 6 table scenarios; missing: those with a setup or a body of Go code)
const scenario = @import("testing.zig");

test "TestRecordAuthMethodsList" {
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "missing collection",
            .method = "GET",
            .url = "/api/collections/missing/auth-methods",
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "non auth collection",
            .method = "GET",
            .url = "/api/collections/demo1/auth-methods",
            .expected_status = 404,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "auth collection with none auth methods allowed",
            .method = "GET",
            .url = "/api/collections/nologin/auth-methods",
            .expected_status = 200,
            .expected_content = &.{ "\"password\":{\"identityFields\":[],\"enabled\":false}", "\"oauth2\":{\"providers\":[],\"enabled\":false}", "\"mfa\":{\"enabled\":false,\"duration\":0}", "\"otp\":{\"enabled\":false,\"duration\":0}" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
        .{
            .name = "auth collection with all auth methods allowed",
            .method = "GET",
            .url = "/api/collections/users/auth-methods",
            .expected_status = 200,
            .expected_content = &.{ "\"password\":{\"identityFields\":[\"email\",\"username\"],\"enabled\":true}", "\"mfa\":{\"enabled\":true,\"duration\":1800}", "\"otp\":{\"enabled\":true,\"duration\":300}", "\"oauth2\":{", "\"providers\":[{", "\"name\":\"google\"", "\"name\":\"gitlab\"", "\"logo\":\"<svg", "\"logo\":\"\"", "\"state\":", "\"displayName\":", "\"codeVerifier\":", "\"codeChallenge\":", "\"codeChallengeMethod\":", "\"authURL\":", "redirect_uri=\"" },
            .expected_events = &.{ .{ .name = "*", .count = 0 } },
        },
    };
    for (cases) |case| try case.run();
}
