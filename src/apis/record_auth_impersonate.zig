// Ported from: apis/record_auth_impersonate.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const auth = @import("record_auth.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const base = @import("base.zig");
const records = @import("../core/record_query.zig");
const tokens = @import("../core/record_tokens.zig");
const validation = @import("../tools/validation/validation.zig");
const Bytes = []const u8;

const Form = struct {
    /// Seconds; 0 for the duration of the collection.
    duration: i64 = 0,
};

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    if (!a.hasSuperuserAuth()) return e.forbiddenError("", .none);
    const collection = try auth.findAuthCollection(a);
    const record = records.findRecordById(a.app, e.arena, collection, try e.pathValue("id")) catch |err|
        return e.notFoundError("", .{ .cause = err });

    var form: Form = .{};
    try auth.readForm(e, &form);
    var errors: validation.Errors = .{};
    try errors.field(e.arena, "duration", try validation.threshold(e.arena, form.duration, .min, 0));
    try auth.checkForm(e, errors);

    const duration = std.math.mul(i64, form.duration, std.time.ns_per_s) catch std.math.maxInt(i64);
    const token = tokens.newStaticAuthToken(record, auth.nowNanos(a), duration) catch |err|
        return e.internalServerError("Failed to generate static auth token", .{ .cause = err });
    try auth.respondWithToken(a, record, token, "", .null);
}
