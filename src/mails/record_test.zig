// Ported from: mails/record_test.go
const std = @import("std");
const mails = @import("record.zig");
const Collection = @import("../core/Collection.zig");
const Record = @import("../core/Record.zig");
const mailer = @import("../tools/mailer/mailer.zig");
const testing = std.testing;
const Bytes = []const u8;

const meta: mails.Meta = .{
    .app_name = "Acme",
    .app_url = "http://localhost:8090",
    .sender_name = "Support",
    .sender_address = "support@example.com",
};

const token = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.payload.signature";
/// The name of the record, escaped, before the hidden field that is not replaced.
const escaped = "&lt;p&gt;test &#39;&#34;&amp; {TOKEN}&lt;/p&gt;{RECORD:tokenKey}";

fn expectParts(sent: mailer.Message, parts: []const Bytes) !void {
    for (parts) |part| {
        if (std.mem.find(u8, sent.html, part) == null) {
            std.debug.print("could not find {s}\nin\n{s}\n", .{ part, sent.html });
            return error.TestExpectedEqual;
        }
    }
}

test "the mails of a record" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var collection: Collection = try .init(a, testing.io, "auth", "users", "");
    try collection.fields.add(a, .{ .text = .{ .name = "name" } });
    // Like the collection of PocketBase's test data.
    const extra = "{RECORD:name}{RECORD:tokenKey}";
    inline for (.{ "verification_template", "reset_password_template", "confirm_email_change_template" }) |member| {
        const template = &@field(collection.auth, member);
        template.body = try std.mem.concat(a, u8, &.{ template.body, extra });
    }
    collection.auth.otp.email_template.body = try std.mem.concat(a, u8, &.{ collection.auth.otp.email_template.body, extra });
    collection.auth.auth_alert.email_template.body = try std.mem.concat(a, u8, &.{ collection.auth.auth_alert.email_template.body, extra });
    try collection.buildShape(a);

    const user = try Record.init(a, testing.io, &collection);
    try user.setEmail("test@example.com");
    // To test that it is escaped, and that a value is not taken for a placeholder.
    try user.set("name", .{ .text = "<p>test '\"& {TOKEN}</p>" });
    try user.setTokenKey("secret_key");

    const alert = try mails.authAlert(a, meta, user, "<p>test_info</p>");
    try expectParts(alert, &.{ escaped, "login to your Acme account from a new location", "If this was you", "If this wasn't you", "&lt;p&gt;test_info&lt;/p&gt;" });
    try testing.expectEqualStrings("Login from a new location", alert.subject);
    try testing.expectEqualStrings("test@example.com", alert.to[0].address);
    try testing.expectEqualStrings("Support", alert.from.name);
    try testing.expect(std.mem.startsWith(u8, alert.html, "\n<!DOCTYPE html PUBLIC"));
    try testing.expect(std.mem.endsWith(u8, alert.html, "</body>\n</html>\n"));

    const reset = try mails.passwordReset(a, meta, user, token);
    try expectParts(reset, &.{ escaped, "http://localhost:8090/_/#/auth/confirm-password-reset/" ++ token });
    try testing.expectEqualStrings("Reset your Acme password", reset.subject);

    try expectParts(try mails.verification(a, meta, user, token), &.{ escaped, "http://localhost:8090/_/#/auth/confirm-verification/" ++ token });

    const change = try mails.changeEmail(a, meta, user, "new_test@example.com", token);
    try expectParts(change, &.{ escaped, "http://localhost:8090/_/#/auth/confirm-email-change/" ++ token });
    try testing.expectEqualStrings("new_test@example.com", change.to[0].address);

    try expectParts(try mails.otp(a, meta, user, "test_otp_id", "test_otp_code"), &.{ escaped, "one-time password", "test_otp_code" });
}
