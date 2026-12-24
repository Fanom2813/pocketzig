// Ported from: core/collection_model_auth_options_test.go (without EmailTemplate.Resolve, InitProvider and the
// DurationTime helpers, which are not ported; the merge of providers is tested in Collection.zig)
const std = @import("std");
const testing = std.testing;
const options = @import("collection_model_auth_options.zig");
const checks = @import("collection_validate_test.zig");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Change = fn (Allocator, *Collection) anyerror!void;
const Make = *const fn (App, Allocator) anyerror!*Collection;

fn auth(comptime change: Change) Make {
    return struct {
        fn make(app: App, a: Allocator) anyerror!*Collection {
            const c = try checks.new(app, a, "auth", "new_auth");
            try change(a, c);
            return c;
        }
    }.make;
}

fn rule(comptime member: Bytes, comptime value: ?Bytes) Change {
    return struct {
        fn f(_: Allocator, c: *Collection) anyerror!void {
            @field(c.auth, member) = value;
        }
    }.f;
}

fn identities(comptime names: []const Bytes, comptime unique_test_index: bool) Change {
    return struct {
        fn f(a: Allocator, c: *Collection) anyerror!void {
            try c.fields.add(a, .{ .text = .{ .name = "test" } });
            if (unique_test_index) try c.addIndex(a, "auth_test_idx", true, "test", "");
            c.auth.password_auth = .{ .enabled = true, .identity_fields = names };
        }
    }.f;
}

fn mfa(comptime otp: bool, comptime enabled: bool, comptime text: Bytes) Change {
    return struct {
        fn f(_: Allocator, c: *Collection) anyerror!void {
            c.auth.password_auth.enabled = true;
            c.auth.otp.enabled = otp;
            c.auth.oauth2.enabled = false;
            c.auth.mfa.enabled = enabled;
            c.auth.mfa.rule = text;
        }
    }.f;
}

fn noSecret(comptime member: Bytes) Change {
    return struct {
        fn f(_: Allocator, c: *Collection) anyerror!void {
            @field(c.auth, member).secret = "";
        }
    }.f;
}

fn noBody(comptime member: Bytes) Change {
    return struct {
        fn f(_: Allocator, c: *Collection) anyerror!void {
            @field(c.auth, member).body = "";
        }
    }.f;
}

test "auth options of a collection" { // TestCollectionAuthOptionsValidate
    try checks.runCases(&.{
        .{ .name = "nil authRule", .make = auth(rule("auth_rule", null)) },
        .{ .name = "empty authRule", .make = auth(rule("auth_rule", "")) },
        .{ .name = "invalid authRule", .make = auth(rule("auth_rule", "missing != ''")), .keys = &.{"authRule"} },
        .{ .name = "valid authRule", .make = auth(rule("auth_rule", "id != ''")) },
        .{ .name = "nil manageRule", .make = auth(rule("manage_rule", null)) },
        .{ .name = "empty manageRule", .make = auth(rule("manage_rule", "")), .keys = &.{"manageRule"} },
        .{ .name = "invalid manageRule", .make = auth(rule("manage_rule", "missing != ''")), .keys = &.{"manageRule"} },
        .{ .name = "valid manageRule", .make = auth(rule("manage_rule", "id != ''")) },
        .{ .name = "passwordAuth without identity fields", .make = auth(struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.auth.password_auth = .{ .enabled = true };
            }
        }.f), .keys = &.{"passwordAuth"} },
        .{ .name = "non-unique identity fields", .make = auth(identities(&.{ "email", "test" }, false)), .keys = &.{"passwordAuth"} },
        .{ .name = "unique identity fields", .make = auth(identities(&.{ "email", "test" }, true)) },
        .{ .name = "oauth2", .make = auth(struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.auth.oauth2 = .{ .enabled = true, .providers = &.{.{ .name = "missing" }} };
            }
        }.f), .keys = &.{"oauth2"} },
        .{ .name = "otp", .make = auth(struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.auth.otp = .{ .enabled = true, .duration = -10 };
            }
        }.f), .keys = &.{"otp"} },
        .{ .name = "mfa", .make = auth(struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.auth.mfa = .{ .enabled = true, .duration = -10 };
            }
        }.f), .keys = &.{"mfa"} },
        .{ .name = "mfa with < 2 auth methods", .make = auth(mfa(false, true, "")), .keys = &.{"mfa"} },
        .{ .name = "mfa with >= 2 auth methods", .make = auth(mfa(true, true, "")) },
        .{ .name = "mfa disabled with invalid rule", .make = auth(mfa(true, false, "invalid")) },
        .{ .name = "mfa enabled with invalid rule", .make = auth(mfa(true, true, "invalid")), .keys = &.{"mfa"} },
        .{ .name = "mfa enabled with valid rule", .make = auth(mfa(true, true, "1=1")) },
        .{ .name = "authToken", .make = auth(noSecret("auth_token")), .keys = &.{"authToken"} },
        .{ .name = "passwordResetToken", .make = auth(noSecret("password_reset_token")), .keys = &.{"passwordResetToken"} },
        .{ .name = "emailChangeToken", .make = auth(noSecret("email_change_token")), .keys = &.{"emailChangeToken"} },
        .{ .name = "verificationToken", .make = auth(noSecret("verification_token")), .keys = &.{"verificationToken"} },
        .{ .name = "fileToken", .make = auth(noSecret("file_token")), .keys = &.{"fileToken"} },
        .{ .name = "verificationTemplate", .make = auth(noBody("verification_template")), .keys = &.{"verificationTemplate"} },
        .{ .name = "resetPasswordTemplate", .make = auth(noBody("reset_password_template")), .keys = &.{"resetPasswordTemplate"} },
        .{ .name = "confirmEmailChangeTemplate", .make = auth(noBody("confirm_email_change_template")), .keys = &.{"confirmEmailChangeTemplate"} },
    });
}

test "each option on its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t: Collection.EmailTemplate = .{ .subject = "a", .body = "b" };
    const expect = checks.expectKeys;

    // TestEmailTemplateValidate
    try expect(try options.emailTemplate(a, .{}), &.{ "subject", "body" });
    try expect(try options.emailTemplate(a, t), &.{});
    // TestTokenConfigValidate
    try expect(try options.token(a, .{}), &.{ "secret", "duration" });
    try expect(try options.token(a, .{ .secret = @as([29]u8, @splat('a'))[0..], .duration = 9 }), &.{ "secret", "duration" });
    try expect(try options.token(a, .{ .secret = @as([30]u8, @splat('a'))[0..], .duration = 10 }), &.{});
    // TestAuthAlertConfigValidate
    try expect(try options.authAlert(a, .{}), &.{"emailTemplate"});
    try expect(try options.authAlert(a, .{ .enabled = true }), &.{"emailTemplate"});
    try expect(try options.authAlert(a, .{ .email_template = .{ .subject = "b" } }), &.{"emailTemplate"});
    try expect(try options.authAlert(a, .{ .email_template = t }), &.{});
    // TestOTPConfigValidate
    try expect(try options.otp(a, .{}), &.{"emailTemplate"});
    try expect(try options.otp(a, .{ .enabled = true }), &.{ "duration", "length", "emailTemplate" });
    try expect(try options.otp(a, .{ .enabled = true, .email_template = t, .duration = 100, .length = 3 }), &.{"length"});
    try expect(try options.otp(a, .{ .enabled = true, .email_template = t, .duration = 9, .length = 100 }), &.{"duration"});
    try expect(try options.otp(a, .{ .enabled = true, .email_template = t, .duration = 86401, .length = 100 }), &.{"duration"});
    try expect(try options.otp(a, .{ .enabled = true, .email_template = .{ .subject = "b" }, .duration = 86400, .length = 4 }), &.{"emailTemplate"});
    try expect(try options.otp(a, .{ .enabled = true, .email_template = t, .duration = 86400, .length = 4 }), &.{});
    // TestMFAConfigValidate
    try expect(try options.mfa(a, .{}), &.{});
    try expect(try options.mfa(a, .{ .enabled = true }), &.{"duration"});
    try expect(try options.mfa(a, .{ .enabled = true, .duration = 9 }), &.{"duration"});
    try expect(try options.mfa(a, .{ .enabled = true, .duration = 86401 }), &.{"duration"});
    try expect(try options.mfa(a, .{ .enabled = true, .duration = 86400 }), &.{});
    // TestPasswordAuthConfigValidate
    try expect(try options.passwordAuth(a, .{}), &.{});
    try expect(try options.passwordAuth(a, .{ .enabled = true }), &.{"identityFields"});
    try expect(try options.passwordAuth(a, .{ .enabled = true, .identity_fields = &.{ "", "" } }), &.{"identityFields"});
    try expect(try options.passwordAuth(a, .{ .enabled = true, .identity_fields = &.{"abc"} }), &.{});
    // TestOAuth2ConfigGetProviderConfig
    const two: Collection.OAuth2Config = .{ .providers = &.{ .{ .name = "google" }, .{ .name = "github" } } };
    try testing.expect(two.getProviderConfig("gitlab") == null);
    try testing.expectEqualStrings("github", two.getProviderConfig("github").?.name);
    // TestOAuth2ConfigValidate
    try expect(try options.oauth2(a, .{}), &.{});
    try expect(try options.oauth2(a, .{ .enabled = true }), &.{});
    try expect(try options.oauth2(a, .{ .enabled = true, .providers = &.{.{ .name = "missing", .client_id = "abc", .client_secret = "456" }} }), &.{"providers"});
    try expect(try options.oauth2(a, .{ .enabled = true, .providers = &.{.{ .name = "gitlab", .client_id = "abc", .token_url = "!invalid!" }} }), &.{"providers"});
    try expect(try options.oauth2(a, .{ .enabled = true, .providers = &.{.{ .name = "gitlab", .client_id = "abc", .client_secret = "456", .token_url = "https://example.com" }} }), &.{});
    try expect(try options.oauth2(a, .{ .enabled = true, .providers = &.{
        .{ .name = "gitlab", .client_id = "abc1", .client_secret = "1" },
        .{ .name = "google", .client_id = "abc2", .client_secret = "2" },
        .{ .name = "gitlab", .client_id = "abc3", .client_secret = "3" },
    } }), &.{"providers"});
    // TestOAuth2ProviderConfigValidate
    try expect(try options.provider(a, .{}), &.{ "name", "clientId", "clientSecret" });
    try expect(try options.provider(a, .{ .name = "gitlab", .client_id = "abc", .client_secret = "456" }), &.{});
    try expect(try options.provider(a, .{ .name = "missing", .client_id = "abc", .client_secret = "456" }), &.{"name"});
    try expect(try options.provider(a, .{ .name = "gitlab", .client_id = "abc", .client_secret = "456", .auth_url = "!invalid!", .token_url = "!invalid!", .user_info_url = "!invalid!" }), &.{ "authURL", "tokenURL", "userInfoURL" });
    try expect(try options.provider(a, .{ .name = "gitlab", .client_id = "abc", .client_secret = "456", .auth_url = "https://example.com/a", .token_url = "https://example.com/b", .user_info_url = "https://example.com/c" }), &.{});
}
