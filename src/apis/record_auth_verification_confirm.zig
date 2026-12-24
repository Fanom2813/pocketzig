// Ported from: apis/record_auth_verification_confirm.go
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

const Form = struct { token: Bytes = "" };

fn checkToken(a: *ApiEvent, collection: *const Collection, token: Bytes) !?validation.Error {
    var claims: json.Object = .empty;
    _ = jwt.parseUnverified(a.event.arena, token, auth.now(a).unix(), &claims) catch |err| {
        if (err == error.OutOfMemory) return err;
    };
    const claim = claims.get("email") orelse json.Value.null;
    const email = if (claim == .string) claim.string else "";
    if (email.len == 0) return validation.newError("validation_invalid_token_claims", "Missing email token claim.");

    const found = records.findAuthRecordByToken(a.app, a.event.arena, a.collections, token, &.{tokens.type_verification}, auth.now(a).unix());
    const record = found catch |err| {
        if (err == error.OutOfMemory) return err;
        return validation.newError("validation_invalid_token", "Invalid or expired token.");
    };
    if (!std.mem.eql(u8, record.collection.id, collection.id))
        return validation.newError("validation_token_collection_mismatch", "The provided token is for different auth collection.");
    if (!std.mem.eql(u8, try record.email(), email))
        return validation.newError("validation_token_email_mismatch", "The record email doesn't match with the requested token claims.");
    return null;
}

fn check(a: *ApiEvent, collection: *const Collection, token: Bytes) !validation.Errors {
    var errors: validation.Errors = .{};
    try errors.field(a.event.arena, "token", validation.required(token.len == 0) orelse try checkToken(a, collection, token));
    return errors;
}

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    if (std.mem.eql(u8, collection.name, "_superusers")) return e.badRequestError("All superusers are verified by default.", .none);

    var form: Form = .{};
    try auth.readForm(e, &form);
    try auth.checkForm(e, check(a, collection, form.token) catch |err| return auth.failed(e, err));

    const record = records.findAuthRecordByToken(a.app, e.arena, a.collections, form.token, &.{tokens.type_verification}, auth.now(a).unix()) catch |err|
        return e.badRequestError("Invalid or expired verification token.", .{ .cause = err });

    var request: events.Subject = .{ .api = a, .collection = collection, .record = record };
    try hooks.trigger("on_record_confirm_verification_request", &request, &auth.tags(collection), finish);
}

fn finish(request: *events.Subject) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record;
    // As stored, whatever a handler did to the record.
    const original = record.original() catch |err| return auth.failed(e, err);
    if (!original.verified()) {
        const message = "An error occurred while saving the verified state.";
        record.setVerified(true) catch |err| return auth.failed(e, err);
        // Whoever made the account before may know the password, should passwords be allowed later.
        if (!record.collection.auth.password_auth.enabled) auth.setRandomPassword(a, record) catch |err| return auth.failed(e, err);
        var failure: core_events.Failure = .{};
        db.save(a.app, e.arena, .{ .record = record }, &failure) catch |err|
            return e.badRequestError(message, if (failure.errors.filter() != null) .{ .fields = failure.errors } else .{ .cause = err });
    }
    const key = auth.resendKey(e.arena, "Verification", record) catch |err| return auth.failed(e, err);
    a.app.shared.marks.remove(a.app.shared.gpa, a.app.io(), key);
    try base.noContent(e);
}
