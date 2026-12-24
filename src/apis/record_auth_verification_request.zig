// Ported from: apis/record_auth_verification_request.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const auth = @import("record_auth.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const base = @import("base.zig");
const records = @import("../core/record_query.zig");
const emailErrors = @import("record_auth_otp_request.zig").emailErrors;
const Bytes = []const u8;

const Form = struct { email: Bytes = "" };

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    if (std.mem.eql(u8, collection.name, "_superusers")) return e.badRequestError("All superusers are verified by default.", .none);

    var form: Form = .{};
    try auth.readForm(e, &form);
    try auth.checkForm(e, emailErrors(e.arena, form.email) catch |err| return auth.failed(e, err));

    // The same 204 for an unknown address and for a repeated request.
    const record = records.findAuthRecordByEmail(a.app, e.arena, collection, form.email) catch |err| {
        try base.noContent(e);
        return e.badRequestError("Failed to fetch the record by its email.", .{ .cause = err });
    };
    const key = auth.resendKey(e.arena, "Verification", record) catch |err| return auth.failed(e, err);
    if (!record.verified() and auth.wasSent(a, key)) {
        try base.noContent(e);
        return e.badRequestError("Try again later - you've already requested a verification email.", .none);
    }

    var request: events.Subject = .{ .api = a, .collection = collection, .record = record };
    try hooks.trigger("on_record_request_verification_request", &request, &auth.tags(collection), finish);
}

fn finish(request: *events.Subject) Event.Error!void {
    if (!request.record.verified()) auth.sendLater(request.api, request.record, .verification);
    try base.noContent(request.api.event);
}
