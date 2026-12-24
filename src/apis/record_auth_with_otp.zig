// Ported from: apis/record_auth_with_otp.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const auth = @import("record_auth.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const base = @import("base.zig");
const records = @import("../core/record_query.zig");
const otps = @import("../core/otp_query.zig");
const db = @import("../core/db.zig");
const core_events = @import("../core/events.zig");
const validation = @import("../tools/validation/validation.zig");
const log = std.log.scoped(.apis);
const Bytes = []const u8;

const Form = struct {
    otp_id: Bytes = "",
    password: Bytes = "",

    pub const form_names = .{ .otp_id = "otpId" };
    pub const json_names = .{ .otp_id = "otpId" };

    fn check(form: *const Form, arena: std.mem.Allocator) !validation.Errors {
        var errors: validation.Errors = .{};
        try errors.field(arena, "otpId", validation.required(form.otp_id.len == 0) orelse try validation.length(arena, form.otp_id.len, 1, 255));
        try errors.field(arena, "password", validation.required(form.password.len == 0) orelse try validation.length(arena, form.password.len, 1, 71));
        return errors;
    }
};

const invalid = "Invalid or expired OTP";

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    if (!collection.auth.otp.enabled) return e.forbiddenError("The collection is not configured to allow OTP authentication.", .none);

    var form: Form = .{};
    try auth.readForm(e, &form);
    try auth.checkForm(e, try form.check(e.arena));
    try e.set("infoContext", .{ .string = "otp" });

    // Every refusal reads the same, so that it does not tell which codes exist.
    const otp = otps.findById(a.app, e.arena, form.otp_id) catch |err| return e.badRequestError(invalid, .{ .cause = err });
    const owner = otp.collectionRef() catch |err| return auth.failed(e, err);
    if (!std.mem.eql(u8, owner, collection.id)) return e.badRequestError(invalid, .{ .text = "the OTP is for a different collection" });
    const max_age = @as(i128, collection.auth.otp.duration) * std.time.ns_per_s;
    if (otp.hasExpired(auth.now(a), max_age) catch true) return e.badRequestError(invalid, .{ .text = "the OTP is expired" });
    const record_id = otp.recordRef() catch |err| return auth.failed(e, err);
    const record = records.findRecordById(a.app, e.arena, collection, record_id) catch |err| return e.badRequestError(invalid, .{ .cause = err });

    // The codes are short numbers: an own limit against guessing.
    auth.consumeRate(a, a.limits, try e.arena.print("@pb_otp_{s}", .{record.id}), 5, 180) catch |err| {
        if (err != error.Api) return err;
        e.failure = null;
        return e.tooManyRequestsError("Too many attempts, please try again later with a new OTP.", .none);
    };
    const valid = auth.validPassword(a, otp.record, form.password) catch |err| return auth.failed(e, err);
    if (!valid) return e.badRequestError(invalid, .{ .text = "incorrect password" });

    var request: events.WithOtp = .{ .api = a, .collection = collection, .record = record, .otp = otp };
    try hooks.trigger("on_record_auth_with_otp_request", &request, &auth.tags(collection), finish);
}

fn finish(request: *events.WithOtp) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record;
    const otp_id = request.otp.record.id;
    const sent_to = request.otp.sentTo() catch |err| return auth.failed(e, err);

    // First, so that it is used once.
    var failure: core_events.Failure = .{};
    db.delete(a.app, e.arena, .{ .record = request.otp.record }, &failure) catch |err|
        log.err("failed to delete used OTP {s}: {t}", .{ otp_id, err });

    const email = record.email() catch |err| return auth.failed(e, err);
    // The code came to the address of the record, which therefore is its owner's.
    if (!record.verified() and sent_to.len != 0 and std.mem.eql(u8, email, sent_to)) {
        verify(a, record) catch |err| log.err("failed to update the verified state of record {s} after OTP: {t}", .{ record.id, err });
    }
    try auth.respond(a, record, "otp", .null);
}

fn verify(a: *@import("ApiEvent.zig"), record: *@import("../core/Record.zig")) !void {
    try record.setVerified(true);
    // Whoever made the account before may know the password.
    if (!record.collection.auth.mfa.enabled) try auth.setRandomPassword(a, record);
    var failure: core_events.Failure = .{};
    try db.save(a.app, a.event.arena, .{ .record = record }, &failure);
}
