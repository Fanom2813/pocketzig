// Partial port of: core/collection_model_auth_options.go (only the validation; the types are in Collection.zig.
// Missing: EmailTemplate.Resolve, which goes with the mails, and InitProvider, which needs tools/auth)
//! What the options of an auth collection must satisfy.
const std = @import("std");
const validation = @import("../tools/validation/validation.zig");
const Collection = @import("Collection.zig");
const Validator = @import("collection_validate.zig").Validator;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Errors = validation.Errors;
const newError = validation.newError;

/// The names of Go's auth.Providers.
pub const provider_names = [_]Bytes{
    "apple",     "bitbucket", "box",    "discord",  "facebook",   "gitea",          "gitee",   "github",  "gitlab",
    "google",    "instagram2", "kakao", "lark",     "linear",     "livechat",       "mailcow", "microsoft", "monday",
    "notion",    "oidc",      "oidc2",  "oidc3",    "patreon",    "planningcenter", "spotify", "strava",  "trakt",
    "twitch",    "twitter",   "vk",     "wakatime", "yandex",
};

pub fn validate(v: *Validator, errors: *Errors) !void {
    const arena = v.arena;
    const options = &v.new.auth;
    const old = &v.original.auth;
    var own: Errors = .{};

    try own.field(arena, "authRule", try v.checkRule(options.auth_rule orelse "") orelse
        v.ensureNoSystemRuleChange(options.auth_rule, old.auth_rule));
    const blank_manage_rule: ?bool = if (options.manage_rule) |rule| rule.len == 0 else null;
    try own.field(arena, "manageRule", validation.nilOrNotEmpty(blank_manage_rule) orelse
        try v.checkRule(options.manage_rule orelse "") orelse
        v.ensureNoSystemRuleChange(options.manage_rule, old.manage_rule));
    try nest(arena, &own, "authAlert", try authAlert(arena, options.auth_alert));
    try nest(arena, &own, "passwordAuth", try passwordAuth(arena, options.password_auth));
    try nest(arena, &own, "oauth2", try oauth2(arena, options.oauth2));
    try nest(arena, &own, "otp", try otp(arena, options.otp));
    try nest(arena, &own, "mfa", try mfa(arena, options.mfa));
    inline for (.{
        .{ "authToken", "auth_token" },                 .{ "passwordResetToken", "password_reset_token" },
        .{ "emailChangeToken", "email_change_token" }, .{ "verificationToken", "verification_token" },
        .{ "fileToken", "file_token" },
    }) |item| try nest(arena, &own, item[0], try token(arena, @field(options, item[1])));
    inline for (.{
        .{ "verificationTemplate", "verification_template" },
        .{ "resetPasswordTemplate", "reset_password_template" },
        .{ "confirmEmailChangeTemplate", "confirm_email_change_template" },
    }) |item| try nest(arena, &own, item[0], try emailTemplate(arena, @field(options, item[1])));

    // The checks across options only run when each option is fine.
    if (own.entries.items.len == 0) try across(v, &own);
    for (own.entries.items) |entry| try errors.put(arena, entry.name, entry.failure);
}

fn across(v: *Validator, errors: *Errors) !void {
    const arena = v.arena;
    const options = &v.new.auth;
    if (options.mfa.enabled) {
        var enabled: u32 = 0;
        for ([_]bool{ options.password_auth.enabled, options.oauth2.enabled, options.otp.enabled }) |on| enabled += @intFromBool(on);
        if (enabled < 2) return under(arena, errors, "mfa", "enabled", newError("validation_mfa_not_enough_auths", "MFA requires at least 2 auth methods to be enabled."));
        if (options.mfa.rule.len > 0) {
            const issue = try v.checkRule(options.mfa.rule) orelse
                v.ensureNoSystemRuleChange(options.mfa.rule, v.original.auth.mfa.rule);
            if (issue) |found| return under(arena, errors, "mfa", "rule", found);
        }
    }
    if (options.password_auth.enabled) {
        if (try v.checkFieldsForUniqueIndex(options.password_auth.identity_fields)) |issue| {
            return under(arena, errors, "passwordAuth", "identityFields", issue);
        }
    }
}

fn under(arena: Allocator, errors: *Errors, name: Bytes, key: Bytes, issue: validation.Error) !void {
    var nested: Errors = .{};
    try nested.field(arena, key, issue);
    try errors.put(arena, name, .{ .nested = nested });
}

fn nest(arena: Allocator, errors: *Errors, name: Bytes, nested: Errors) !void {
    if (nested.filter()) |failure| try errors.put(arena, name, failure);
}

pub fn emailTemplate(arena: Allocator, t: Collection.EmailTemplate) !Errors {
    var errors: Errors = .{};
    try errors.field(arena, "subject", validation.required(t.subject.len == 0));
    try errors.field(arena, "body", validation.required(t.body.len == 0));
    return errors;
}

fn bounded(arena: Allocator, value: i64, min: i64, max: ?i64) !?validation.Error {
    if (validation.required(value == 0)) |issue| return issue;
    if (try validation.threshold(arena, value, .min, min)) |issue| return issue;
    return if (max) |limit| validation.threshold(arena, value, .max, limit) else null;
}

pub fn token(arena: Allocator, c: Collection.TokenConfig) !Errors {
    var errors: Errors = .{};
    try errors.field(arena, "secret", validation.required(c.secret.len == 0) orelse
        try validation.length(arena, c.secret.len, 30, 255));
    try errors.field(arena, "duration", try bounded(arena, c.duration, 10, 94670856)); // about 3 years
    return errors;
}

pub fn authAlert(arena: Allocator, c: Collection.AuthAlertConfig) !Errors {
    var errors: Errors = .{};
    try nest(arena, &errors, "emailTemplate", try emailTemplate(arena, c.email_template));
    return errors;
}

pub fn otp(arena: Allocator, c: Collection.OtpConfig) !Errors {
    var errors: Errors = .{};
    if (c.enabled) {
        try errors.field(arena, "duration", try bounded(arena, c.duration, 10, 86400));
        try errors.field(arena, "length", try bounded(arena, c.length, 4, null));
    }
    try nest(arena, &errors, "emailTemplate", try emailTemplate(arena, c.email_template));
    return errors;
}

pub fn mfa(arena: Allocator, c: Collection.MfaConfig) !Errors {
    var errors: Errors = .{};
    if (c.enabled) try errors.field(arena, "duration", try bounded(arena, c.duration, 10, 86400));
    return errors;
}

pub fn passwordAuth(arena: Allocator, c: Collection.PasswordAuthConfig) !Errors {
    var errors: Errors = .{};
    if (!c.enabled) return errors;
    const any = for (c.identity_fields) |name| {
        if (name.len > 0) break true;
    } else false;
    try errors.field(arena, "identityFields", validation.required(!any));
    return errors;
}

pub fn oauth2(arena: Allocator, c: Collection.OAuth2Config) !Errors {
    var errors: Errors = .{};
    if (!c.enabled) return errors;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var providers: Errors = .{};
    for (c.providers, 0..) |p, i| {
        if (p.name.len == 0 or !(try seen.getOrPut(arena, p.name)).found_existing) continue;
        const issue = try newError("validation_duplicated_provider", "The provider {{.name}} is already registered.")
            .withParam(arena, .{ .name = "name", .value = .{ .string = p.name } });
        var name: Errors = .{};
        try name.field(arena, "name", issue);
        try providers.put(arena, try arena.print("{d}", .{i}), .{ .nested = name });
        break;
    } else for (c.providers, 0..) |p, i| {
        try nest(arena, &providers, try arena.print("{d}", .{i}), try provider(arena, p));
    }
    try nest(arena, &errors, "providers", providers);
    return errors;
}

pub fn isProvider(name: Bytes) bool {
    for (provider_names) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    // The mock provider of the tests of the API.
    if (@import("builtin").is_test) {
        if (@import("../tools/auth/auth.zig").mock.provider) |mock| return std.mem.eql(u8, mock.name, name);
    }
    return false;
}

pub fn provider(arena: Allocator, c: Collection.OAuth2ProviderConfig) !Errors {
    var errors: Errors = .{};
    if (c.name.len == 0) {
        try errors.field(arena, "name", validation.err_required);
    } else if (!isProvider(c.name)) {
        try errors.field(arena, "name", try newError("validation_missing_provider", "Invalid or missing provider with name {{.name}}.")
            .withParam(arena, .{ .name = "name", .value = .{ .string = c.name } }));
    }
    try errors.field(arena, "clientId", validation.required(c.client_id.len == 0));
    try errors.field(arena, "clientSecret", validation.required(c.client_secret.len == 0));
    inline for (.{ .{ "authURL", "auth_url" }, .{ "tokenURL", "token_url" }, .{ "userInfoURL", "user_info_url" } }) |item| {
        const address: Bytes = @field(c, item[1]);
        if (address.len > 0 and !try validation.is.urlWith(arena, address)) {
            try errors.field(arena, item[0], newError("validation_is_url", "must be a valid URL"));
        }
    }
    return errors;
}
