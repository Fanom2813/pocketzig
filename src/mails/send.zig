// Ported from: mails/record.go (the sending), core/base.go (NewMailClient)
//! Sends the mails of `record.zig`: the hook of the mail, then `on_mailer_send`, then SMTP or sendmail.
//! A handler that does not call `next` stops the sending, which is also how a test reads a mail.
const std = @import("std");
const App = @import("../core/App.zig");
const Record = @import("../core/Record.zig");
const events = @import("../core/events.zig");
const record_tokens = @import("../core/record_tokens.zig");
const otps = @import("../core/otp_query.zig");
const mails = @import("record.zig");
const json = @import("../tools/json.zig");
const mailer = @import("../tools/mailer/mailer.zig");
const mime = @import("../tools/mailer/mime.zig");
const smtp = @import("../tools/mailer/smtp.zig");
const sendmail = @import("../tools/mailer/sendmail.zig");
const smtp_transport = @import("../tools/net/smtp_transport.zig");
const conn = @import("../tools/net/conn.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

const log = std.log.scoped(.mails);

/// The time limit of a sending that nobody waits for.
pub const background_timeout: Io.Duration = .fromSeconds(300);

/// What one mail is sent with.
const Send = struct {
    timeout: Io.Duration,
    /// Set for an OTP mail, whose record remembers where it went.
    otp_id: Bytes = "",
};

/// The SMTP server of the settings, or the sendmail of the system.
fn transport(app: App, arena: Allocator, mail: mailer.Message, timeout: Io.Duration) !void {
    const settings = app.settings();
    defer settings.release();
    const config = &settings.value.smtp;
    const io = app.io();
    var date: [40]u8 = undefined;
    const stamp: mime.Stamp = .random(io, mime.date(&date, Io.Timestamp.now(io, .real).toSeconds(), 0));
    if (!config.enabled) return sendmail.Sendmail.send(io, arena, mail, &stamp.id);
    const gpa = app.shared.gpa;
    var trust = try conn.systemTrust(gpa, io);
    defer trust.deinit();
    var diagnostic: smtp.Smtp.Diagnostic = .{};
    smtp_transport.send(gpa, io, arena, &trust, .{
        .host = config.host,
        .username = config.username,
        .password = config.password,
        .auth_method = if (std.mem.eql(u8, config.auth_method, "LOGIN")) .login else .plain,
        .local_name = config.local_name,
    }, .{
        .port = std.math.cast(u16, config.port) orelse return error.InvalidPort,
        .implicit_tls = config.tls,
        .timeout = timeout,
    }, mail, stamp, &diagnostic) catch |err| {
        if (err == error.Smtp) log.warn("the mail server refused a mail: {s}", .{diagnostic.message});
        return err;
    };
}

fn deliver(how: Send, e: *events.MailerEvent) anyerror!void {
    try transport(e.app, e.arena, e.message.*, how.timeout);
}

/// NewMailClient().Send, for a mail of the app that is about no auth record: `on_mailer_send`, then the
/// server.
pub fn message(app: App, arena: Allocator, mail: *mailer.Message, timeout: Io.Duration) !void {
    var event: events.MailerEvent = .{ .app = app, .arena = arena, .message = mail };
    try events.trigger(&app.hooks().on_mailer_send, arena, &event, &.{}, Send{ .timeout = timeout }, deliver);
}

fn through(how: Send, e: *events.MailerRecordEvent) anyerror!void {
    var send: events.MailerEvent = .{ .app = e.app, .arena = e.arena, .message = e.message };
    try events.trigger(&e.app.hooks().on_mailer_send, e.arena, &send, &.{}, how, deliver);
    if (how.otp_id.len == 0 or e.message.to.len == 0 or e.message.to[0].address.len == 0) return;
    const sent = otps.findById(e.app, e.arena, how.otp_id) catch |err| {
        log.warn("failed to find the OTP to set its sentTo (deleted already?): {t}", .{err});
        return;
    };
    if ((try sent.sentTo()).len != 0) return;
    try sent.setSentTo(e.message.to[0].address);
    var failure: events.Failure = .{};
    sent.save(e.app, e.arena, &failure) catch |err| log.err("failed to update the sentTo of an OTP: {t}", .{err});
}

fn settingsMeta(settings: anytype) mails.Meta {
    const meta = &settings.value.meta;
    return .{ .app_name = meta.app_name, .app_url = meta.app_url, .sender_name = meta.sender_name, .sender_address = meta.sender_address };
}

fn hooked(comptime hook: Bytes, app: App, arena: Allocator, record: *Record, mail: mailer.Message, meta: json.Object, how: Send) !void {
    var copy = mail;
    var event: events.MailerRecordEvent = .{ .app = app, .arena = arena, .message = &copy, .record = record, .meta = meta };
    const tags = [_]Bytes{ record.collection.id, record.collection.name };
    try events.trigger(&@field(app.hooks(), hook), arena, &event, &tags, how, through);
}

fn strings(arena: Allocator, pairs: []const [2]Bytes) !json.Object {
    var result: json.Object = .empty;
    for (pairs) |pair| try result.put(arena, pair[0], .{ .string = pair[1] });
    return result;
}

fn nowNanos(app: App) i96 {
    return Io.Timestamp.now(app.io(), .real).toNanoseconds();
}

/// SendRecordAuthAlert. `info` is plain text.
pub fn authAlert(app: App, arena: Allocator, record: *Record, info: Bytes, timeout: Io.Duration) !void {
    const settings = app.settings();
    defer settings.release();
    const mail = try mails.authAlert(arena, settingsMeta(settings), record, info);
    try hooked("on_mailer_record_auth_alert_send", app, arena, record, mail, try strings(arena, &.{.{ "info", info }}), .{ .timeout = timeout });
}

/// SendRecordOTP
pub fn otp(app: App, arena: Allocator, record: *Record, otp_id: Bytes, password: Bytes) !void {
    const settings = app.settings();
    defer settings.release();
    const mail = try mails.otp(arena, settingsMeta(settings), record, otp_id, password);
    const meta = try strings(arena, &.{ .{ "otpId", otp_id }, .{ "password", password } });
    try hooked("on_mailer_record_otp_send", app, arena, record, mail, meta, .{ .timeout = background_timeout, .otp_id = otp_id });
}

/// SendRecordPasswordReset
pub fn passwordReset(app: App, arena: Allocator, record: *Record) !void {
    const token = try record_tokens.newPasswordResetToken(record, nowNanos(app));
    const settings = app.settings();
    defer settings.release();
    const mail = try mails.passwordReset(arena, settingsMeta(settings), record, token);
    try hooked("on_mailer_record_password_reset_send", app, arena, record, mail, try strings(arena, &.{.{ "token", token }}), .{ .timeout = background_timeout });
}

/// SendRecordVerification
pub fn verification(app: App, arena: Allocator, record: *Record) !void {
    const token = try record_tokens.newVerificationToken(record, nowNanos(app));
    const settings = app.settings();
    defer settings.release();
    const mail = try mails.verification(arena, settingsMeta(settings), record, token);
    try hooked("on_mailer_record_verification_send", app, arena, record, mail, try strings(arena, &.{.{ "token", token }}), .{ .timeout = background_timeout });
}

/// SendRecordChangeEmail
pub fn changeEmail(app: App, arena: Allocator, record: *Record, new_email: Bytes) !void {
    const token = try record_tokens.newEmailChangeToken(record, nowNanos(app), new_email);
    const settings = app.settings();
    defer settings.release();
    const mail = try mails.changeEmail(arena, settingsMeta(settings), record, new_email, token);
    const meta = try strings(arena, &.{ .{ "token", token }, .{ "newEmail", new_email } });
    try hooked("on_mailer_record_email_change_send", app, arena, record, mail, meta, .{ .timeout = background_timeout });
}
