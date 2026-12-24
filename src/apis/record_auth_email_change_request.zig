// Ported from: apis/record_auth_email_change_request.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const auth = @import("record_auth.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const base = @import("base.zig");
const ApiEvent = @import("ApiEvent.zig");
const Record = @import("../core/Record.zig");
const records = @import("../core/record_query.zig");
const mail_send = @import("../mails/send.zig");
const validation = @import("../tools/validation/validation.zig");
const is = @import("../tools/validation/is.zig");
const Bytes = []const u8;

const Form = struct {
    new_email: Bytes = "",

    pub const form_names = .{ .new_email = "newEmail" };
    pub const json_names = .{ .new_email = "newEmail" };
};

fn newEmailError(a: *ApiEvent, record: *Record, email: Bytes) !?validation.Error {
    const arena = a.event.arena;
    if (validation.required(email.len == 0)) |found| return found;
    if (try validation.length(arena, email.len, 1, 255)) |found| return found;
    if (!is.emailFormat(email)) return validation.newError("validation_is_email", "must be a valid email address");
    if (validation.membership(email, &.{try record.email()}, true)) |found| return found;
    const other = records.findAuthRecordByEmail(a.app, arena, record.collection, email) catch |err| {
        if (err == error.OutOfMemory) return err;
        return null;
    };
    if (std.mem.eql(u8, other.id, record.id)) return null;
    return validation.newError("validation_invalid_new_email", "Invalid new email address.");
}

fn check(a: *ApiEvent, record: *Record, email: Bytes) !validation.Errors {
    var errors: validation.Errors = .{};
    try errors.field(a.event.arena, "newEmail", try newEmailError(a, record, email));
    return errors;
}

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    if (std.mem.eql(u8, collection.name, "_superusers")) return e.badRequestError("All superusers can change their emails directly.", .none);
    const record = a.auth orelse return e.unauthorizedError("The request requires valid auth record.", .none);

    var form: Form = .{};
    try auth.readForm(e, &form);
    try auth.checkForm(e, check(a, record, form.new_email) catch |err| return auth.failed(e, err));

    var request: events.EmailChange = .{ .api = a, .collection = collection, .record = record, .new_email = form.new_email };
    try hooks.trigger("on_record_request_email_change_request", &request, &auth.tags(collection), finish);
}

fn finish(request: *events.EmailChange) Event.Error!void {
    const a = request.api;
    const e = a.event;
    mail_send.changeEmail(a.app, e.arena, request.record, request.new_email) catch |err|
        return e.badRequestError("Failed to request email change.", .{ .cause = err });
    try base.noContent(e);
}
