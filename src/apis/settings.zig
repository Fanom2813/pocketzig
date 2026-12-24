// Partial port of: apis/settings.go (missing: exact transport error diagnostics)
const hooks = @import("request_hooks.zig");
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");

pub fn bind(api: *Router) !void {
    const group = try api.group("/settings");
    try group.bind(@import("middlewares.zig").requireSuperuserAuth);
    _ = try group.get("", list);
    _ = try group.patch("", update);
    _ = try group.post("/test/s3", testStorage);
    _ = try group.post("/test/email", testEmail);
    _ = try group.post("/apple/generate-client-secret", apple);
}

fn list(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var current = try a.settings.value.clone(e.arena);
    var request: hooks.Settings = .{ .api = a, .settings = &current };
    try hooks.trigger("on_settings_list_request", &request, &.{}, respond);
}

fn respond(request: *hooks.Settings) Event.Error!void {
    const e = request.api.event;
    var output: std.Io.Writer.Allocating = .init(e.arena);
    request.settings.write(e.arena, &output.writer) catch return error.Internal;
    try @import("base.zig").respond(e, output.written());
}

fn update(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var next = a.settings.value.clone(e.arena) catch return error.Internal;
    const invalid = "An error occurred while loading the submitted data.";
    const body = e.bindBody() catch |err| return e.badRequestError(invalid, .{ .cause = err });
    next.read(e.arena, body) catch |err| return e.badRequestError(invalid, .{ .cause = err });
    var request: hooks.Settings = .{ .api = a, .settings = &next };
    try hooks.trigger("on_settings_update_request", &request, &.{}, finish);
}

fn finish(request: *hooks.Settings) Event.Error!void {
    const a = request.api;
    const e = a.event;
    var failure: @import("../core/events.zig").Failure = .{};
    @import("../core/settings_query.zig").save(a.app, e.arena, request.settings, &failure) catch |err|
        return e.badRequestError("An error occurred while saving the new settings.", if (failure.errors.filter() != null) .{ .fields = failure.errors } else .{ .cause = err });
    const current = a.app.settings();
    defer current.release();
    var value = try current.value.clone(e.arena);
    var response: hooks.Settings = .{ .api = a, .settings = &value };
    try respond(&response);
}

const validation = @import("../tools/validation/validation.zig");
const Bytes = []const u8;
const loading = "An error occurred while loading the submitted data.";

fn testStorage(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var form: struct { filesystem: Bytes = "" } = .{};
    e.bindInto(&form) catch |err| return e.badRequestError(loading, .{ .cause = err });
    var errors: validation.Errors = .{};
    try errors.field(e.arena, "filesystem", validation.required(form.filesystem.len == 0) orelse validation.membership(form.filesystem, &.{ "storage", "backups" }, false));
    if (errors.filter() != null) return e.badRequestError("Failed to test the S3 filesystem.", .{ .fields = errors });
    const backups = std.mem.eql(u8, form.filesystem, "backups");
    const config = if (backups) a.settings.value.backups.s3 else a.settings.value.s3;
    const prefix = "Failed to test the S3 filesystem. Raw error: \n";
    if (!config.enabled) return e.badRequestError(prefix ++ "S3 storage filesystem is not enabled", .none);
    probe(a.app, e.arena, backups) catch |err| return e.badRequestError(try e.arena.print(prefix ++ "{s}", .{@errorName(err)}), .none);
    e.noContent(204);
}

pub fn probe(app: @import("../core/App.zig"), arena: std.mem.Allocator, backups: bool) !void {
    var fs = if (backups) try @import("../core/backup.zig").newFilesystem(app, arena) else try @import("../core/record_files.zig").newFilesystem(app, arena);
    defer fs.close();
    var suffix: [5]u8 = undefined;
    try @import("../tools/security/random.zig").randomString(app.io(), &suffix, "abcdefghijklmnopqrstuvwxyz0123456789");
    const prefix = try arena.print("pb_settings_test_{s}", .{suffix});
    try fs.upload("test", try arena.print("{s}/test.txt", .{prefix}));
    try fs.deletePrefix(arena, prefix);
}

pub const Mail = struct { email: Bytes = "", template: Bytes = "", collection: Bytes = "" };

fn testEmail(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var form: Mail = .{};
    e.bindInto(&form) catch |err| return e.badRequestError(loading, .{ .cause = err });
    var errors: validation.Errors = .{};
    const c = a.collections.find(if (form.collection.len == 0) "_superusers" else form.collection);
    try errors.field(e.arena, "collection", try validation.length(e.arena, form.collection.len, 1, 255) orelse
        if (c == null or !(c orelse return error.Internal).isAuth()) validation.newError("validation_invalid_auth_collection", "Must be a valid auth collection id or name.") else null);
    try errors.field(e.arena, "email", validation.required(form.email.len == 0) orelse try validation.length(e.arena, form.email.len, 1, 255) orelse
        if (!@import("../tools/validation/is.zig").emailFormat(form.email)) validation.newError("validation_is_email", "must be a valid email address") else null);
    try errors.field(e.arena, "template", validation.required(form.template.len == 0) orelse
        validation.membership(form.template, &.{ "verification", "password-reset", "email-change", "otp", "login-alert" }, false));
    if (errors.filter() != null) return e.badRequestError("Failed to send the test email.", .{ .fields = errors });
    send(a.app, e.arena, c orelse return error.Internal, form) catch |err|
        return e.badRequestError(try e.arena.print("Failed to send the test email. Raw error: \n{s}", .{@errorName(err)}), .none);
    e.noContent(204);
}

pub fn send(app: @import("../core/App.zig"), arena: std.mem.Allocator, c: *const @import("../core/Collection.zig"), form: Mail) !void {
    const record = try @import("../core/Record.zig").init(arena, app.io(), c);
    for (c.fields.items()) |*field| {
        if (!field.hidden()) try record.set(field.name(), .{ .text = try arena.print("__pb_test_{s}__", .{field.name()}) });
    }
    try record.refreshTokenKey();
    try record.setEmail(form.email);
    const mails = @import("../mails/send.zig");
    if (std.mem.eql(u8, form.template, "verification")) return mails.verification(app, arena, record);
    if (std.mem.eql(u8, form.template, "password-reset")) return mails.passwordReset(app, arena, record);
    if (std.mem.eql(u8, form.template, "email-change")) return mails.changeEmail(app, arena, record, form.email);
    if (std.mem.eql(u8, form.template, "login-alert")) {
        var buffer: [48]u8 = undefined;
        const now = @import("../tools/types/DateTime.zig").now(app.io());
        return mails.authAlert(app, arena, record, try arena.print("{s} - TEST_IP TEST_USER_AGENT", .{now.string(&buffer)}), mails.background_timeout);
    }
    return mails.otp(app, arena, record, "_PB_TEST_OTP_ID_", "123456");
}

fn apple(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var form: struct {
        client_id: Bytes = "",
        team_id: Bytes = "",
        key_id: Bytes = "",
        private_key: Bytes = "",
        duration: i64 = 0,
        pub const json_names = form_names;
        pub const form_names = .{ .client_id = "clientId", .team_id = "teamId", .key_id = "keyId", .private_key = "privateKey" };
    } = .{};
    e.bindInto(&form) catch |err| return e.badRequestError(loading, .{ .cause = err });
    var errors: validation.Errors = .{};
    try errors.field(e.arena, "clientId", validation.required(form.client_id.len == 0));
    try errors.field(e.arena, "teamId", validation.required(form.team_id.len == 0) orelse try validation.length(e.arena, form.team_id.len, 10, 10));
    try errors.field(e.arena, "keyId", validation.required(form.key_id.len == 0) orelse try validation.length(e.arena, form.key_id.len, 10, 10));
    const begin = "-----BEGIN PRIVATE KEY----";
    const valid = if (std.mem.find(u8, form.private_key, begin)) |i|
        (std.mem.find(u8, form.private_key[i + begin.len ..], "-----END PRIVATE KEY-----") orelse 0) > 0
    else false;
    try errors.field(e.arena, "privateKey", validation.required(form.private_key.len == 0) orelse
        if (!valid) validation.newError("validation_match_invalid", "must be in a valid format") else null);
    try errors.field(e.arena, "duration", validation.required(form.duration == 0) orelse
        try validation.threshold(e.arena, form.duration, .min, 1) orelse try validation.threshold(e.arena, form.duration, .max, 15777000));
    if (errors.filter() != null) return e.badRequestError("Invalid client secret data.", .{ .fields = errors });
    const secret = @import("../tools/auth/apple_secret.zig").create(e.arena, a.app.io(), .{
        .client_id = form.client_id, .team_id = form.team_id, .key_id = form.key_id, .private_key = form.private_key,
        .duration = form.duration, .now = std.Io.Timestamp.now(a.app.io(), .real).toSeconds(),
    }) catch |err| return e.badRequestError(try e.arena.print("Failed to generate client secret. Raw error: \n{s}", .{@errorName(err)}), .none);
    var result: @import("../tools/json.zig").Object = .empty;
    try result.put(e.arena, "secret", .{ .string = secret });
    try e.json(200, .{ .object = result });
}
