// Partial port of: mails/record.go, mails/base.go, core/collection_model_auth_options.go (EmailTemplate.Resolve) (missing: making the tokens, the App settings, the OnMailerRecord... hooks and the sending, and storing where an OTP was sent; the caller does them)
//! The mails about an auth record. Each function gives the message; the caller triggers its
//! hook and sends it.
const std = @import("std");
const mailer = @import("../tools/mailer/mailer.zig");
const templates = @import("templates.zig");
const Collection = @import("../core/Collection.zig");
const Record = @import("../core/Record.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// What the mails take from the settings of the app.
pub const Meta = struct {
    app_name: Bytes,
    app_url: Bytes,
    sender_name: Bytes,
    sender_address: Bytes,
};

const Placeholder = struct { key: Bytes, value: Bytes };

/// Go's `html.EscapeString`.
fn escapeHtml(arena: Allocator, text: Bytes) Allocator.Error!Bytes {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    for (text) |b| switch (b) {
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '&' => try out.appendSlice(arena, "&amp;"),
        '\'' => try out.appendSlice(arena, "&#39;"),
        '"' => try out.appendSlice(arena, "&#34;"),
        else => try out.append(arena, b),
    };
    return out.items;
}

/// Replaces the placeholders in one pass, so that a value is never taken for a placeholder
/// (Go replaces one key after another in no set order).
fn replace(arena: Allocator, text: Bytes, placeholders: []const Placeholder) Allocator.Error!Bytes {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    next: while (std.mem.findScalarPos(u8, text, i, '{')) |open| {
        try out.appendSlice(arena, text[i..open]);
        for (placeholders) |p| {
            if (std.mem.startsWith(u8, text[open..], p.key)) {
                try out.appendSlice(arena, p.value);
                i = open + p.key.len;
                continue :next;
            }
        }
        try out.append(arena, '{');
        i = open + 1;
    }
    try out.appendSlice(arena, text[i..]);
    return out.items;
}

fn message(
    arena: Allocator,
    meta: Meta,
    record: *const Record,
    to: Bytes,
    template: Collection.EmailTemplate,
    own: []const Placeholder,
) !mailer.Message {
    var placeholders: std.ArrayList(Placeholder) = .empty;
    try placeholders.appendSlice(arena, own);
    try placeholders.append(arena, .{ .key = "{APP_NAME}", .value = meta.app_name });
    try placeholders.append(arena, .{ .key = "{APP_URL}", .value = meta.app_url });
    for (record.collection.fields.items()) |*field| {
        if (field.hidden()) continue;
        var value = try record.getString(field.name());
        // Not strictly needed, but for a mail that someone stores and shows as plain HTML.
        switch (field.*) {
            .autodate, .date, .bool, .number => {},
            else => value = try escapeHtml(arena, value),
        }
        try placeholders.append(arena, .{ .key = try std.mem.concat(arena, u8, &.{ "{RECORD:", field.name(), "}" }), .value = value });
    }
    const recipients = try arena.alloc(mailer.Address, 1);
    recipients[0] = .{ .address = to };
    return .{
        .from = .{ .name = meta.sender_name, .address = meta.sender_address },
        .to = recipients,
        .subject = try replace(arena, template.subject, placeholders.items),
        .html = try std.mem.concat(arena, u8, &.{ templates.layout_start, try replace(arena, template.body, placeholders.items), templates.layout_end }),
    };
}

/// SendRecordAuthAlert: a login from a new device. `info` is plain text.
pub fn authAlert(arena: Allocator, meta: Meta, record: *const Record, info: Bytes) !mailer.Message {
    return message(arena, meta, record, try record.email(), record.collection.auth.auth_alert.email_template, &.{
        .{ .key = "{ALERT_INFO}", .value = try escapeHtml(arena, info) },
    });
}

/// SendRecordOTP
pub fn otp(arena: Allocator, meta: Meta, record: *const Record, otp_id: Bytes, password: Bytes) !mailer.Message {
    return message(arena, meta, record, try record.email(), record.collection.auth.otp.email_template, &.{
        .{ .key = "{OTP_ID}", .value = otp_id },
        .{ .key = "{OTP}", .value = password },
    });
}

/// SendRecordPasswordReset
pub fn passwordReset(arena: Allocator, meta: Meta, record: *const Record, token: Bytes) !mailer.Message {
    return message(arena, meta, record, try record.email(), record.collection.auth.reset_password_template, &.{.{ .key = "{TOKEN}", .value = token }});
}

/// SendRecordVerification
pub fn verification(arena: Allocator, meta: Meta, record: *const Record, token: Bytes) !mailer.Message {
    return message(arena, meta, record, try record.email(), record.collection.auth.verification_template, &.{.{ .key = "{TOKEN}", .value = token }});
}

/// SendRecordChangeEmail: goes to the new address.
pub fn changeEmail(arena: Allocator, meta: Meta, record: *const Record, new_email: Bytes, token: Bytes) !mailer.Message {
    return message(arena, meta, record, new_email, record.collection.auth.confirm_email_change_template, &.{.{ .key = "{TOKEN}", .value = token }});
}
