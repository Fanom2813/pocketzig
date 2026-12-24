// Ported from: apis/record_auth_otp_request.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const auth = @import("record_auth.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const base = @import("base.zig");
const ApiEvent = @import("ApiEvent.zig");
const Record = @import("../core/Record.zig");
const Collection = @import("../core/Collection.zig");
const records = @import("../core/record_query.zig");
const Otp = @import("../core/otp_model.zig").Otp;
const otps = @import("../core/otp_query.zig");
const core_events = @import("../core/events.zig");
const random = @import("../tools/security/random.zig");
const validation = @import("../tools/validation/validation.zig");
const is = @import("../tools/validation/is.zig");
const json = @import("../tools/json.zig");
const log = std.log.scoped(.apis);
const Bytes = []const u8;

const Form = struct { email: Bytes = "" };

/// Past this many unexpired codes the last one is named again.
const recent_limit = 9;

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    if (!collection.auth.otp.enabled) return e.forbiddenError("The collection is not configured to allow OTP authentication.", .none);

    var form: Form = .{};
    try auth.readForm(e, &form);
    try auth.checkForm(e, emailErrors(e.arena, form.email) catch |err| return auth.failed(e, err));

    const record: ?*Record = records.findAuthRecordByEmail(a.app, e.arena, collection, form.email) catch |err| switch (err) {
        error.NoRows => null,
        else => return e.internalServerError("", .{ .cause = err }),
    };
    const length = std.math.cast(usize, collection.auth.otp.length) orelse return error.Internal;
    const password = try e.arena.alloc(u8, length);
    random.randomString(a.app.io(), password, "1234567890") catch |err| return auth.failed(e, err);

    var request: events.OtpRequest = .{ .api = a, .collection = collection, .record = record, .password = password };
    try hooks.trigger("on_record_request_otp_request", &request, &auth.tags(collection), finish);
}

/// Required, 1 to 255 bytes, an email.
pub fn emailErrors(arena: std.mem.Allocator, email: Bytes) !validation.Errors {
    var errors: validation.Errors = .{};
    const format: ?validation.Error = if (is.emailFormat(email)) null else validation.newError("validation_is_email", "must be a valid email address");
    try errors.field(arena, "email", validation.required(email.len == 0) orelse try validation.length(arena, email.len, 1, 255) orelse format);
    return errors;
}

fn answer(e: *Event, id: Bytes) Event.Error!void {
    var out: std.Io.Writer.Allocating = .init(e.arena);
    out.writer.writeAll("{\"otpId\":") catch return error.OutOfMemory;
    json.writeString(&out.writer, id) catch return error.OutOfMemory;
    out.writer.writeByte('}') catch return error.OutOfMemory;
    try base.respond(e, out.written());
}

fn finish(request: *events.OtpRequest) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record orelse {
        // A made up id, so that the answer does not tell whether the account exists.
        var id: [15]u8 = undefined;
        random.randomString(a.app.io(), &id, "abcdefghijklmnopqrstuvwxyz0123456789") catch |err| return auth.failed(e, err);
        try answer(e, try e.arena.dupe(u8, &id));
        return e.badRequestError("Missing or invalid OTP auth record.", .none);
    };
    if (!a.app.shared.dev) {
        const reused = recent(a, request.collection, record) catch |err|
            return e.internalServerError("Failed to fetch previous record OTPs.", .{ .cause = err });
        if (reused) |id| return answer(e, id);
    }
    const id = create(a, record, request.password) catch |err| return auth.failed(e, err);
    // In the background, so that the time of the answer does not tell either.
    auth.sendLater(a, record, .{ .otp = .{ .id = id, .password = request.password } });
    try answer(e, id);
}

fn recent(a: *ApiEvent, collection: *const Collection, record: *Record) !?Bytes {
    const all = try otps.findAllByRecord(a.app, a.event.arena, record);
    const max_age = @as(i128, collection.auth.otp.duration) * std.time.ns_per_s;
    var count: usize = 0;
    for (all) |otp| {
        if (!try otp.hasExpired(auth.now(a), max_age)) count += 1;
        if (count > recent_limit) {
            log.warn("too many OTP requests, reusing the last one of record {s}", .{record.id});
            // The newest first.
            return all[0].record.id;
        }
    }
    return null;
}

fn create(a: *ApiEvent, record: *Record, password: Bytes) !Bytes {
    const otp = try Otp.init(a.app, a.event.arena);
    try otp.setCollectionRef(record.collection.id);
    try otp.setRecordRef(record.id);
    try otp.setPassword(password);
    var failure: core_events.Failure = .{};
    try otp.save(a.app, a.event.arena, &failure);
    return otp.record.id;
}
