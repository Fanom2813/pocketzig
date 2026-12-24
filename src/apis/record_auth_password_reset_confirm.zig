// Ported from: apis/record_auth_password_reset_confirm.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const auth = @import("record_auth.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const base = @import("base.zig");
const ApiEvent = @import("ApiEvent.zig");
const Collection = @import("../core/Collection.zig");
const records = @import("../core/record_query.zig");
const tokens = @import("../core/record_tokens.zig");
const db = @import("../core/db.zig");
const core_events = @import("../core/events.zig");
const validation = @import("../tools/validation/validation.zig");
const jwt = @import("../tools/security/jwt.zig");
const json = @import("../tools/json.zig");
const Bytes = []const u8;

const Form = struct {
    token: Bytes = "",
    password: Bytes = "",
    password_confirm: Bytes = "",

    pub const form_names = .{ .password_confirm = "passwordConfirm" };
    pub const json_names = .{ .password_confirm = "passwordConfirm" };
};

fn checkToken(a: *ApiEvent, collection: *const Collection, token: Bytes) !?validation.Error {
    const found = records.findAuthRecordByToken(a.app, a.event.arena, a.collections, token, &.{tokens.type_password_reset}, auth.now(a).unix());
    const record = found catch |err| {
        if (err == error.OutOfMemory) return err;
        return validation.newError("validation_invalid_token", "Invalid or expired token.");
    };
    if (std.mem.eql(u8, record.collection.id, collection.id)) return null;
    return validation.newError("validation_token_collection_mismatch", "The provided token is for different auth collection.");
}

fn check(a: *ApiEvent, collection: *const Collection, form: *const Form) !validation.Errors {
    const arena = a.event.arena;
    var errors: validation.Errors = .{};
    var min: usize = 1;
    if (collection.field("password")) |field| {
        if (field.* == .password and field.password.min > 0) min = std.math.cast(usize, field.password.min) orelse return error.TooLarge;
    }
    try errors.field(arena, "token", validation.required(form.token.len == 0) orelse try checkToken(a, collection, form.token));
    // The field checks its own limits when it is saved.
    try errors.field(arena, "password", validation.required(form.password.len == 0) orelse try validation.length(arena, form.password.len, min, 255));
    const mismatch: ?validation.Error = if (std.mem.eql(u8, form.password, form.password_confirm)) null else validation.newError("validation_values_mismatch", "Values don't match.");
    try errors.field(arena, "passwordConfirm", validation.required(form.password_confirm.len == 0) orelse mismatch);
    return errors;
}

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    var form: Form = .{};
    try auth.readForm(e, &form);
    try auth.checkForm(e, check(a, collection, &form) catch |err| return auth.failed(e, err));

    const record = records.findAuthRecordByToken(a.app, e.arena, a.collections, form.token, &.{tokens.type_password_reset}, auth.now(a).unix()) catch |err|
        return e.badRequestError("Invalid or expired password reset token.", .{ .cause = err });
    var request: events.PasswordReset = .{ .api = a, .collection = collection, .record = record, .token = form.token, .password = form.password };
    try hooks.trigger("on_record_confirm_password_reset_request", &request, &auth.tags(collection), finish);
}

fn finish(request: *events.PasswordReset) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record;
    const message = "Failed to set new password.";
    apply(a, record, request.token, request.password) catch |err| return auth.failed(e, err);
    var failure: core_events.Failure = .{};
    db.save(a.app, e.arena, .{ .record = record }, &failure) catch |err|
        return e.badRequestError(message, if (failure.errors.filter() != null) .{ .fields = failure.errors } else .{ .cause = err });
    const key = auth.resendKey(e.arena, "PasswordReset", record) catch |err| return auth.failed(e, err);
    a.app.shared.marks.remove(a.app.shared.gpa, a.app.io(), key);
    try base.noContent(e);
}

fn apply(a: *ApiEvent, record: *@import("../core/Record.zig"), token: Bytes, password: Bytes) !void {
    try record.setPassword(password);
    if (record.verified()) return;
    var claims: json.Object = .empty;
    _ = try jwt.parseUnverified(a.event.arena, token, auth.now(a).unix(), &claims);
    const claim = claims.get("email") orelse return;
    // The token came to this address, and it is still the record's.
    if (claim == .string and std.mem.eql(u8, claim.string, try record.email())) try record.setVerified(true);
}
