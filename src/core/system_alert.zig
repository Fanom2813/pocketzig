// Ported from: core/system_alert.go
//! The mails that tell the superusers about an error of the app.
const std = @import("std");
const collections = @import("collections.zig");
const record_query = @import("record_query.zig");
const Record = @import("Record.zig");
const mails = @import("../mails/send.zig");
const mailer = @import("../tools/mailer/mailer.zig");
const App = @import("App.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

const superusers_collection = "_superusers";

// The text of Go's template, around its two places.
const before_name =
    \\<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN" "http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd">
    \\<html xmlns="http://www.w3.org/1999/xhtml">
    \\<head>
    \\    <meta http-equiv="Content-Type" content="text/html; charset=UTF-8" />
    \\    <meta name="viewport" content="width=device-width,initial-scale=1" />
    \\    <style>
    \\        body, html {
    \\            padding: 0;
    \\            margin: 0;
    \\            border: 0;
    \\            color: #16161a;
    \\            background: #fff;
    \\            font-size: 14px;
    \\            line-height: 20px;
    \\            font-weight: normal;
    \\            font-family: Source Sans Pro, sans-serif, emoji;
    \\        }
    \\        body {
    \\            padding: 20px 30px;
    \\        }
    \\        p {
    \\            display: block;
    \\            margin: 10px 0;
    \\            font-family: inherit;
    \\        }
    \\        small {
    \\            font-size: 12px;
    \\            line-height: 16px;
    \\        }
    \\        strong {
    \\            font-weight: bold;
    \\        }
    \\        em, i {
    \\            font-style: italic;
    \\        }
    \\        a {
    \\            color: inherit;
    \\        }
    \\        .alert {
++ "\n        \tpadding: 15px;\n        \tbackground: #e4e8ec;\n        \tborder-radius: 5px;\n        \twhite-space: pre-wrap;\n" ++
    \\        }
    \\    </style>
    \\</head>
    \\<body>
++ "\n\t<p>";
const before_details = " system alert occurred:</p>\n\t<p class=\"alert\"><strong>";
const after_details = "</strong></p>\n\t<p>For more information you could explore the logs in the dashboard of your application.</p>\n</body>\n</html>";

/// What Go's html/template writes for text between tags, or with `plus` false its html.EscapeString.
fn escape(w: *Writer, text: Bytes, plus: bool) Writer.Error!void {
    for (text) |c| switch (c) {
        0 => try w.writeAll(if (plus) "\u{fffd}" else "\x00"),
        '"' => try w.writeAll("&#34;"),
        '&' => try w.writeAll("&amp;"),
        '\'' => try w.writeAll("&#39;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '+' => try w.writeAll(if (plus) "&#43;" else "+"),
        else => try w.writeByte(c),
    };
}

/// sendSystemAlertToAllSuperusers. Every superuser is tried; the first error is returned.
pub fn sendToAllSuperusers(app: App, arena: Allocator, subject: Bytes, details: Bytes) !void {
    const snapshot = try app.collections();
    defer snapshot.release();
    const collection = snapshot.find(superusers_collection) orelse return error.NoRows;
    const superusers = try record_query.findAllRecords(app, arena, collection, &.{});
    var failed: ?anyerror = null;
    for (superusers) |superuser| send(app, arena, superuser, subject, details) catch |err| {
        if (failed == null) failed = err;
    };
    if (failed) |err| return err;
}

/// sendSystemAlert
pub fn send(app: App, arena: Allocator, superuser: *Record, subject: Bytes, details: Bytes) !void {
    if (!std.mem.eql(u8, superuser.collection.name, superusers_collection)) return error.NotSuperuser;
    if (subject.len == 0 or details.len == 0) return error.MissingAlertContent;
    const settings = app.settings();
    defer settings.release();
    const meta = &settings.value.meta;

    var html: Writer.Allocating = .init(arena);
    try html.writer.writeAll(before_name);
    try escape(&html.writer, meta.app_name, true);
    try html.writer.writeAll(before_details);
    try escape(&html.writer, details, true);
    try html.writer.writeAll(after_details);
    var title: Writer.Allocating = .init(arena);
    try title.writer.print("[{s} system alert] ", .{meta.app_name});
    try escape(&title.writer, subject, false);

    var message: mailer.Message = .{
        .from = .{ .name = meta.sender_name, .address = meta.sender_address },
        .to = try arena.dupe(mailer.Address, &.{.{ .address = try superuser.email() }}),
        .subject = title.written(),
        .html = html.written(),
    };
    try mails.message(app, arena, &message, mails.background_timeout);
}

const testing = std.testing;
const events = @import("events.zig");
const TestApp = @import("test_app.zig").TestApp;

const Seen = struct {
    var count: usize = 0;
    var to: [64]u8 = undefined;
    var to_len: usize = 0;

    fn take(_: ?*anyopaque, e: *events.MailerEvent, _: *events.MailerHook.Chain) anyerror!void {
        count += 1;
        try testing.expect(std.mem.find(u8, e.message.subject, "test_subject") != null);
        try testing.expect(std.mem.find(u8, e.message.html, "test_details &lt;a&#43;b&gt;") != null);
        try testing.expectEqual(1, e.message.to.len);
        to_len = e.message.to[0].address.len;
        @memcpy(to[0..to_len], e.message.to[0].address);
    }
};

fn superuserCount(app: App) !usize {
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare("SELECT count(*) FROM _superusers");
    defer statement.finish();
    try testing.expect(try statement.step());
    return @intCast(statement.column(0).integer);
}

test "TestSendSystemAlert and TestSendSystemAlertToAllSuperusers" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    _ = try t.app.hooks().on_mailer_send.bind(.{ .call = Seen.take });
    const snapshot = try t.app.collections();
    defer snapshot.release();
    const superuser = try record_query.findAuthRecordByEmail(t.app, arena, snapshot.find(superusers_collection).?, "test2@example.com");

    Seen.count = 0;
    try send(t.app, arena, superuser, "test_subject", "test_details <a+b>");
    try testing.expectEqual(1, Seen.count);
    try testing.expectEqualStrings("test2@example.com", Seen.to[0..Seen.to_len]);

    Seen.count = 0;
    try sendToAllSuperusers(t.app, arena, "test_subject", "test_details <a+b>");
    try testing.expectEqual(try superuserCount(t.app), Seen.count);

    try testing.expectError(error.MissingAlertContent, send(t.app, arena, superuser, "", "x"));
    try testing.expectError(error.MissingAlertContent, send(t.app, arena, superuser, "x", ""));
}
