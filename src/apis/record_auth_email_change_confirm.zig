// Ported from: apis/record_auth_email_change_confirm.go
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
const Record = @import("../core/Record.zig");
const Bytes = []const u8;

const Form = struct { token: Bytes = "", password: Bytes = "" };

const Parsed = union(enum) {
    ok: struct { record: *Record, new_email: Bytes },
    invalid: validation.Error,
};

fn parse(a: *ApiEvent, collection: *const Collection, token: Bytes) !Parsed {
    const arena = a.event.arena;
    var claims: json.Object = .empty;
    _ = jwt.parseUnverified(arena, token, auth.now(a).unix(), &claims) catch |err| {
        if (err == error.OutOfMemory) return err;
    };
    const claim = claims.get("newEmail") orelse json.Value.null;
    const new_email = if (claim == .string) claim.string else "";
    if (new_email.len == 0) return .{ .invalid = validation.newError("validation_invalid_token_payload", "Invalid token payload - newEmail must be set.") };

    const found = records.findAuthRecordByToken(a.app, arena, a.collections, token, &.{tokens.type_email_change}, auth.now(a).unix());
    const record = found catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .invalid = validation.newError("validation_invalid_token", "Invalid or expired token.") };
    };
    if (!std.mem.eql(u8, record.collection.id, collection.id))
        return .{ .invalid = validation.newError("validation_token_collection_mismatch", "The provided token is for different auth collection.") };
    if (records.findAuthRecordByEmail(a.app, arena, collection, new_email)) |_| {
        return .{ .invalid = validation.newError("validation_invalid_token_email", "The new email address is invalid.") };
    } else |err| if (err == error.OutOfMemory) return err;
    return .{ .ok = .{ .record = record, .new_email = new_email } };
}

fn check(a: *ApiEvent, form: *const Form, parsed: Parsed) !validation.Errors {
    const arena = a.event.arena;
    var errors: validation.Errors = .{};
    try errors.field(arena, "token", validation.required(form.token.len == 0) orelse switch (parsed) {
        .invalid => |found| found,
        .ok => null,
    });
    var password = validation.required(form.password.len == 0) orelse try validation.length(arena, form.password.len, 1, 100);
    if (password == null) {
        const valid = switch (parsed) {
            .ok => |found| try auth.validPassword(a, found.record, form.password),
            .invalid => false,
        };
        if (!valid) password = validation.newError("validation_invalid_password", "Missing or invalid auth record password.");
    }
    try errors.field(arena, "password", password);
    return errors;
}

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    if (std.mem.eql(u8, collection.name, "_superusers")) return e.badRequestError("All superusers can change their emails directly.", .none);

    var form: Form = .{};
    try auth.readForm(e, &form);
    const parsed = parse(a, collection, form.token) catch |err| return auth.failed(e, err);
    try auth.checkForm(e, check(a, &form, parsed) catch |err| return auth.failed(e, err));

    const found = switch (parsed) {
        .ok => |ok| ok,
        .invalid => return e.badRequestError("Invalid or expired token.", .none),
    };
    var request: events.EmailChange = .{ .api = a, .collection = collection, .record = found.record, .new_email = found.new_email };
    try hooks.trigger("on_record_confirm_email_change_request", &request, &auth.tags(collection), finish);
}

fn finish(request: *events.EmailChange) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record;
    record.setEmail(request.new_email) catch |err| return auth.failed(e, err);
    record.setVerified(true) catch |err| return auth.failed(e, err);
    var failure: core_events.Failure = .{};
    db.save(a.app, e.arena, .{ .record = record }, &failure) catch |err|
        return e.badRequestError("Failed to confirm email change.", if (failure.errors.filter() != null) .{ .fields = failure.errors } else .{ .cause = err });
    try base.noContent(e);
}
