// Ported from: tools/mailer/mailer_test.go, html2text_test.go, smtp_test.go
const std = @import("std");
const mailer = @import("mailer.zig");
const mime = @import("mime.zig");
const smtp = @import("smtp.zig");
const html2text = @import("html2text.zig");
const Sendmail = mailer.Sendmail;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;

fn rep(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    return &struct {
        const out: [text.len * count]u8 = blk: {
            var all: [text.len * count]u8 = undefined;
            for (0..count) |i| all[i * text.len ..][0..text.len].* = text[0..text.len].*;
            break :blk all;
        };
    }.out;
}

test "addressesToStrings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const john: mailer.Address = .{ .name = "John Doe", .address = "test1@example.com" };
    const jane: mailer.Address = .{ .name = "Jane Doe", .address = "test2@example.com" };
    for ([_]struct { bool, []const mailer.Address, []const Bytes }{
        .{ true, &.{ john, jane }, &.{ "\"John Doe\" <test1@example.com>", "\"Jane Doe\" <test2@example.com>" } },
        .{ true, &.{ john, .{ .address = "test2@example.com" } }, &.{ "\"John Doe\" <test1@example.com>", "test2@example.com" } },
        .{ false, &.{ john, jane }, &.{ "test1@example.com", "test2@example.com" } },
    }) |case| {
        const result = try mailer.addressesToStrings(a, case[1], case[0]);
        try expectEqual(case[2].len, result.len);
        for (case[2], result) |want, got| try expectEqualStrings(want, got);
    }
}

test "addresses and encoded words as Go writes them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { mailer.Address, Bytes }{
        .{ .{ .name = "Bob \"the\" \\ builder", .address = "bob@example.com" }, "\"Bob \\\"the\\\" \\\\ builder\" <bob@example.com>" },
        .{ .{ .name = "Böb", .address = "bob@example.com" }, "=?utf-8?q?B=C3=B6b?= <bob@example.com>" },
        .{ .{ .name = "Böb, Jr.", .address = "bob@example.com" }, "=?utf-8?b?QsO2YiwgSnIu?= <bob@example.com>" },
        .{ .{ .name = "x", .address = "a b..c@example.com" }, "\"x\" <\"a b..c\"@example.com>" },
        .{ .{ .name = "x\r\nBcc: y@z", .address = "a@b.c\r\nRCPT TO:<x>" }, "=?utf-8?b?eA0KQmNjOiB5QHo=?= <\"a@b.cRCPT TO:<x>\"@>" },
    }, 0..) |case, i| {
        var out: Writer.Allocating = .init(a);
        try case[0].write(&out.writer);
        // The last one is nonsense; what matters is that it has no line break.
        if (i == 4) {
            try expect(std.mem.findAny(u8, out.written(), "\r\n") == null);
        } else try expectEqualStrings(case[1], out.written());
    }
    try expectEqualStrings("plain subject?", try mailer.headerText(a, "UTF-8", "plain subject?"));
    try expectEqualStrings("=?UTF-8?q?a=3D=5F=3F_=C3=A9?=", try mailer.headerText(a, "UTF-8", "a=_? é"));
    try expectEqualStrings("ab", try mailer.headerText(a, "UTF-8", "a\r\nb"));
    // A long word is split between runes.
    var accents: std.ArrayList(u8) = .empty;
    for (0..11) |_| try accents.appendSlice(a, "é");
    try expectEqualStrings("=?UTF-8?q?" ++ rep("=C3=A9", 10) ++ "?= =?UTF-8?q?=C3=A9?=", try mailer.headerText(a, "UTF-8", accents.items));
}

test "detected MIME types" {
    const script = "#!/bin/node\n" ++ rep("a", 100);
    try expectEqualStrings("text/javascript", mailer.sniff(script));
    try expectEqualStrings("image/png", mailer.sniff("\x89PNG\r\n\x1a\nrest"));
    try expectEqualStrings("text/plain; charset=utf-8", mailer.sniff("test"));
    try expectEqualStrings("text/html; charset=utf-8", mailer.sniff("\n <!DOCTYPE html><p>"));
    try expectEqualStrings("application/octet-stream", mailer.sniff("\x01\x02\x00"));
}

test "HTML2Text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Bytes, Bytes }{
        .{ "", "" },
        .{ "ab  c", "ab c" },
        .{ "<!-- test html comment -->", "" },
        .{ "<!-- test html comment -->   a   ", "a" },
        .{ "<span>a</span>b<span>c</span>", "abc" },
        .{ "<a href=\"a/b/c\">test</span>", "[test](a/b/c)" },
        .{ "<a href=\"\">test</span>", "[test]" },
        .{ "<span>a</span>  <span>b</span>", "a b" },
        .{ "<span>a</span>   b   <span>c</span>", "a b c" },
        .{ "<span>a</span>   b   <div>c</div>", "a b \r\nc" },
        .{ page, "Lorem ipsum \r\nDolor sit amet \r\n[Verify](a/b/c)  \r\n[Verify2.1 Verify2.2](a/b/c)  \r\n\r\n- ul.test1 \r\n- ul.test2 \r\n- ul.test3  \r\n- ol.test1 \r\n- ol.test2 \r\n- ol.test3         \r\nThanks,\r\nPocketBase team" },
        // Beyond the Go cases.
        .{ "<p>a &amp; b &lt;c&gt; &#x41;</p><a href='/?a=1&amp;b=2&copy=3'></a>", "a & b <c> A[LINK](/?a=1&b=2&copy=3)" },
        .{ "<ul><li>a<li>b</ul>1 < 2", "- a\r\n- b1 < 2" },
    }) |case| {
        const result = try html2text.html2Text(a, case[0]);
        try expectEqualStrings(case[1], result);
    }
    var deep: std.ArrayList(u8) = .empty;
    for (0..600) |_| try deep.appendSlice(a, "<div>");
    try testing.expectError(error.NestingDepth, html2text.html2Text(a, deep.items));
}

const page = "\n" ++
    "\t\t\t\t<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.0 Strict//EN\" \"http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd\">\n" ++
    "\t\t\t\t<html xmlns=\"http://www.w3.org/1999/xhtml\">\n" ++
    "\t\t\t\t<head>\n" ++
    "\t\t\t\t    <meta http-equiv=\"Content-Type\" content=\"text/html; charset=UTF-8\" />\n" ++
    "\t\t\t\t    <meta name=\"viewport\" content=\"width=device-width,initial-scale=1\" />\n" ++
    "\t\t\t\t    <style>\n" ++
    "\t\t\t\t        body {\n" ++
    "\t\t\t\t            padding: 0;\n" ++
    "\t\t\t\t        }\n" ++
    "\t\t\t\t    </style>\n" ++
    "\t\t\t\t</head>\n" ++
    "\t\t\t\t<body>\n" ++
    "\t\t\t\t\t<!-- test html comment -->\n" ++
    "\t\t\t\t\t<style>\n" ++
    "\t\t\t\t\t    body {\n" ++
    "\t\t\t\t\t        padding: 0;\n" ++
    "\t\t\t\t\t    }\n" ++
    "\t\t\t\t\t</style>\n" ++
    "\t\t\t\t    <div class=\"wrapper\">\n" ++
    "\t\t\t\t        <div class=\"content\">\n" ++
    "\t\t\t\t            <p>Lorem ipsum</p>\n" ++
    "\t\t\t\t            <p>Dolor sit amet</p>\n" ++
    "\t\t\t\t            <p>\n" ++
    "\t\t\t\t            \t<a href=\"a/b/c\">Verify</a>\n" ++
    "\t\t\t\t            </p>\n" ++
    "\t\t\t\t            <br>\n" ++
    "\t\t\t\t            <p>\n" ++
    "\t\t\t\t            \t<a href=\"a/b/c\"><strong>Verify2.1</strong> <strong>Verify2.2</strong></a>\n" ++
    "\t\t\t\t            </p>\n" ++
    "\t\t\t\t            <br>\n" ++
    "\t\t\t\t            <br>\n" ++
    "\t\t\t\t            <div>\n" ++
    "\t\t\t\t            \t<div>\n" ++
    "\t\t\t\t            \t\t<div>\n" ++
    "\t\t\t\t\t\t\t            <ul>\n" ++
    "\t\t\t\t\t\t\t            \t<li>ul.test1</li>\n" ++
    "\t\t\t\t\t\t\t            \t<li>ul.test2</li>\n" ++
    "\t\t\t\t\t\t\t            \t<li>ul.test3</li>\n" ++
    "\t\t\t\t\t\t\t            </ul>\n" ++
    "\t\t\t\t\t\t\t            <ol>\n" ++
    "\t\t\t\t\t\t\t            \t<li>ol.test1</li>\n" ++
    "\t\t\t\t\t\t\t            \t<li>ol.test2</li>\n" ++
    "\t\t\t\t\t\t\t            \t<li>ol.test3</li>\n" ++
    "\t\t\t\t\t\t\t            </ol>\n" ++
    "\t\t\t\t            \t\t</div>\n" ++
    "\t\t\t\t            \t</div>\n" ++
    "\t\t\t\t            </div>\n" ++
    "\t\t\t\t            <select>\n" ++
    "\t\t\t\t            \t<option>Option 1</option>\n" ++
    "\t\t\t\t            \t<option>Option 2</option>\n" ++
    "\t\t\t\t            </select>\n" ++
    "\t\t\t\t            <textarea>test</textarea>\n" ++
    "\t\t\t\t            <input type=\"text\" value=\"test\" />\n" ++
    "\t\t\t\t            <button>test</button>\n" ++
    "\t\t\t\t            <p>\n" ++
    "\t\t\t\t                Thanks,<br/>\n" ++
    "\t\t\t\t                PocketBase team\n" ++
    "\t\t\t\t            </p>\n" ++
    "\t\t\t\t        </div>\n" ++
    "\t\t\t\t    </div>\n" ++
    "\t\t\t\t</body>\n" ++
    "\t\t\t\t</html>\n" ++
    "\t\t\t";

fn testStamp() mime.Stamp {
    return .{ .date = "Thu, 24 Dec 2026 10:00:00 +0000", .boundaries = .{ @splat('m'), @splat('a') }, .id = @splat('i') };
}

const m_line = &@as([60]u8, @splat('m'));
const a_line = &@as([60]u8, @splat('a'));

test "the MIME of a message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var date: [40]u8 = undefined;
    try expectEqualStrings("Thu, 24 Dec 2026 12:30:05 +0230", mime.date(&date, 1798106405, 150));
    try expectEqualStrings("Thu, 01 Jan 1970 00:00:00 +0000", mime.date(&date, 0, 0));

    var file: Reader = .fixed("test");
    var long: Reader = .fixed(rep("x", 46));
    var out: Writer.Allocating = .init(a);
    try mime.write(a, &out.writer, .{
        .from = .{ .name = "Sender\r\nX: y", .address = "s@example.com" },
        .to = &.{ .{ .address = "a@example.com" }, .{ .name = "B", .address = "b@example.com" } },
        .bcc = &.{.{ .address = "hidden@example.com" }},
        .subject = "Hi\nthere",
        .html = "<p>é</p> \n.",
        .headers = &.{ .{ .name = "X-Test", .value = "v\r\nBcc: z" }, .{ .name = "bad: name", .value = "v" } },
        .attachments = &.{.{ .name = "a\"\r\n.txt", .content = &file }},
        .inline_attachments = &.{.{ .name = "logo", .content = &long, .mime = "image/png" }},
    }, "é", testStamp());
    const want = try std.mem.concat(a, u8, &.{
        "From: SenderX: y <s@example.com>\r\n",
        "MIME-Version: 1.0\r\nDate: Thu, 24 Dec 2026 10:00:00 +0000\r\nSubject: Hithere\r\n",
        "To: a@example.com,\"B\" <b@example.com>\r\n",
        "X-Test: vBcc: z\r\n",
        "Message-ID: <iiiiiiiiiiiiiii@example.com>\r\n",
        "Content-Type: multipart/mixed;\r\n\tboundary=\"", m_line, "\"; charset=UTF-8\r\n\r\n",
        "--", m_line, "\r\nContent-Type: multipart/alternative;\r\n\tboundary=\"", a_line, "\"\r\n\r\n",
        "--", a_line, "\r\nContent-Transfer-Encoding: quoted-printable\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\n=C3=A9",
        "\r\n--", a_line, "\r\nContent-Transfer-Encoding: quoted-printable\r\nContent-Type: text/html; charset=UTF-8\r\n\r\n<p>=C3=A9</p>=20\r\n.",
        "\r\n--", a_line, "--\r\n",
        "\r\n--", m_line, "\r\nContent-Disposition: attachment;\n\tfilename=\"a\\\"\\r\\n.txt\"; name=\"a\\\"\\r\\n.txt\"\r\n",
        "Content-ID: <a\".txt>\r\nContent-Transfer-Encoding: base64\r\nContent-Type: text/plain; charset=utf-8;\n\tfilename=\"a\\\"\\r\\n.txt\"; name=\"a\\\"\\r\\n.txt\"\r\n\r\ndGVzdA==",
        "\r\n--", m_line, "\r\nContent-Disposition: inline;\n\tfilename=\"logo\"; name=\"logo\"\r\n",
        "Content-ID: <logo>\r\nContent-Transfer-Encoding: base64\r\nContent-Type: image/png;\n\tfilename=\"logo\"; name=\"logo\"\r\n\r\n",
        rep("eHh4", 15) ++ "\r\neA==",
        "\r\n--", m_line, "--\r\n",
    });
    try expectEqualStrings(want, out.written());

    var empty: Writer.Allocating = .init(a);
    try mime.write(a, &empty.writer, .{ .from = .{ .address = "nobody" } }, "", testStamp());
    try expectEqualStrings("From: nobody\r\nMIME-Version: 1.0\r\nDate: Thu, 24 Dec 2026 10:00:00 +0000\r\nSubject: \r\n\r\n", empty.written());
}

test "quoted printable lines and base64 of a large file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Writer.Allocating = .init(a);
    var qp: mime.QuotedPrintable = .{ .w = &out.writer };
    try qp.writeAll(rep("a", 80) ++ " \r\nb\rc\nd\t");
    try qp.finish();
    try expectEqualStrings(rep("a", 75) ++ "=\r\n" ++ rep("a", 5) ++ "=20\r\nb\r\nc\r\nd=09", out.written());

    // Longer than one chunk of the encoder: every line but the last has 60 characters.
    const data = try a.alloc(u8, 10_000);
    @memset(data, 'z');
    var file: Reader = .fixed(data);
    var mail: Writer.Allocating = .init(a);
    try mime.write(a, &mail.writer, .{ .from = .{ .address = "s@x.y" }, .attachments = &.{.{ .name = "z", .content = &file }} }, "", testStamp());
    const start = std.mem.find(u8, mail.written(), "name=\"z\"\r\n\r\n").? + "name=\"z\"\r\n\r\n".len;
    const end = std.mem.findPos(u8, mail.written(), start, "\r\n--").?;
    var lines = std.mem.splitSequence(u8, mail.written()[start..end], "\r\n");
    var encoded: std.ArrayList(u8) = .empty;
    while (lines.next()) |line| {
        try expect(line.len == 60 or lines.peek() == null);
        try encoded.appendSlice(a, line);
    }
    const decoded = try a.alloc(u8, data.len);
    try std.base64.standard.Decoder.decode(decoded, encoded.items);
    try testing.expectEqualSlices(u8, data, decoded);
}

/// A server that says what the script says, whatever it hears.
const Server = struct {
    reader: Reader,
    heard: Writer.Allocating,
    /// What it says inside TLS, when it starts.
    tls_script: ?Bytes = null,
    tls_reader: Reader = undefined,
    upgrades: usize = 0,

    fn init(a: Allocator, script: Bytes) Server {
        return .{ .reader = .fixed(script), .heard = .init(a) };
    }

    fn upgrade(ctx: *anyopaque) anyerror!smtp.Streams {
        // The other side of `Transport.ctx`.
        const self: *Server = @ptrCast(@alignCast(ctx));
        self.upgrades += 1;
        self.tls_reader = .fixed(self.tls_script.?);
        return .{ .reader = &self.tls_reader, .writer = &self.heard.writer };
    }

    fn transport(self: *Server) smtp.Transport {
        return .{ .streams = .{ .reader = &self.reader, .writer = &self.heard.writer }, .start_tls = if (self.tls_script != null) .{ .ctx = self, .run = upgrade } else null };
    }
};

const message: mailer.Message = .{
    .from = .{ .name = "S", .address = "s@example.com" },
    .to = &.{.{ .address = "to@example.com" }},
    .cc = &.{.{ .address = "cc@example.com" }},
    .bcc = &.{.{ .address = "bcc@example.com" }},
    .subject = "Hi",
    .html = "<p>.dot</p>",
};

const accepted = "250 ok\r\n250 ok\r\n250 ok\r\n250 ok\r\n354 go\r\n250 queued\r\n221 bye\r\n";

test "a session over STARTTLS with AUTH PLAIN" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server: Server = .init(a, "220 hello\r\n250-host\r\n250-STARTTLS\r\n250 AUTH PLAIN\r\n220 go ahead\r\n");
    server.tls_script = "250-host\r\n250-8BITMIME\r\n250 AUTH PLAIN LOGIN\r\n235 fine\r\n" ++ accepted;
    var diag: smtp.Smtp.Diagnostic = .{};
    const client: smtp.Smtp = .{ .host = "mail.example.com", .username = "u", .password = "p", .local_name = "me.test" };
    client.send(a, server.transport(), message, testStamp(), &diag) catch |err| {
        std.debug.print("{s}\n", .{diag.message});
        return err;
    };
    try expectEqual(1, server.upgrades);
    const heard = server.heard.written();
    const want = "EHLO me.test\r\nSTARTTLS\r\nEHLO me.test\r\nAUTH PLAIN AHUAcA==\r\nMAIL FROM:<s@example.com> BODY=8BITMIME\r\n" ++
        "RCPT TO:<to@example.com>\r\nRCPT TO:<cc@example.com>\r\nRCPT TO:<bcc@example.com>\r\nDATA\r\nFrom: S <s@example.com>\r\n";
    try expectEqualStrings(want, heard[0..@min(want.len, heard.len)]);
    try expect(std.mem.endsWith(u8, heard, "--\r\n.\r\nQUIT\r\n"));
    // The text version was made from the HTML, and its leading dot was doubled.
    try expect(std.mem.find(u8, heard, "\r\n\r\n..dot\r\n--") != null);
    try expect(std.mem.find(u8, heard, "BCC") == null);
}

test "AUTH LOGIN and CRAM-MD5" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: smtp.Smtp.Diagnostic = .{};
    {
        // "Username:" and "Password:", the case does not matter.
        var server: Server = .init(a, "220 hi\r\n250 host\r\n334 VXNlcm5hbWU6\r\n334 cEFzU3dPckQ6\r\n235 ok\r\n" ++ accepted);
        const client: smtp.Smtp = .{ .host = "localhost", .username = "test", .password = "123456", .auth_method = .login };
        try client.send(a, server.transport(), message, testStamp(), &diag);
        try expect(std.mem.find(u8, server.heard.written(), "AUTH LOGIN\r\ndGVzdA==\r\nMTIzNDU2\r\nMAIL FROM:") != null);
    }
    {
        // RFC 2195: the example of the protocol.
        var server: Server = .init(a, "220 hi\r\n250 host\r\n334 PDE4OTYuNjk3MTcwOTUyQHBvc3RvZmZpY2UucmVzdG9uLm1jaS5uZXQ+\r\n235 ok\r\n" ++ accepted);
        const client: smtp.Smtp = .{ .host = "mail.example.com", .username = "tim", .password = "tanstaaftanstaaf", .auth_method = .cram_md5 };
        try client.send(a, server.transport(), message, testStamp(), &diag);
        try expect(std.mem.find(u8, server.heard.written(), "AUTH CRAM-MD5\r\ndGltIGI5MTNhNjAyYzdlZGE3YTQ5NWI0ZTZlNzMzNGQzODkw\r\n") != null);
    }
}

test "credentials stay home without TLS" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: smtp.Smtp.Diagnostic = .{};
    for ([_]struct { Bytes, bool, bool }{
        .{ "localhost", false, true },     .{ "localhost", true, true },  .{ "127.0.0.1", false, true },
        .{ "::1", false, true },           .{ "example.com", false, false }, .{ "example.com", true, true },
    }) |case| {
        for ([_]bool{ false, true }) |login| {
            const script = if (login)
                "220 hi\r\n250 host\r\n334 VXNlcm5hbWU6\r\n334 UGFzc3dvcmQ6\r\n235 ok\r\n" ++ accepted
            else
                "220 hi\r\n250 host\r\n235 ok\r\n" ++ accepted;
            var server: Server = .init(a, script);
            var transport = server.transport();
            transport.encrypted = case[1];
            const client: smtp.Smtp = .{ .host = case[0], .username = "test", .password = "123456", .auth_method = if (login) .login else .plain };
            const result = client.send(a, transport, message, testStamp(), &diag);
            if (case[2]) {
                try result;
            } else {
                try testing.expectError(error.Smtp, result);
                try expectEqualStrings("unencrypted connection", diag.message);
                try expectEqualStrings("EHLO localhost\r\nQUIT\r\n", server.heard.written());
            }
        }
    }
}

test "what a server can get wrong" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: smtp.Smtp.Diagnostic = .{};
    const client: smtp.Smtp = .{ .host = "localhost", .username = "u", .password = "p" };
    for ([_]struct { Bytes, Bytes }{
        .{ "554 go away\r\n", "554 \"go away\"" },
        .{ "", "smtp: connection closed" },
        .{ "220 hi\r\n250 host\r\n535-bad\r\n535 password\r\n501 x\r\n221 bye\r\n", "535 \"bad\\npassword\"" },
        .{ "220 hi\r\n250 host\r\n334 !!!\r\n", "illegal base64 data" },
        .{ "220 hi\r\n250 host\r\n334 eA==\r\n", "unexpected server challenge" },
        .{ "220 hi\r\n250 host\r\n235 ok\r\n550 no sender\r\n", "550 \"no sender\"" },
        .{ "220 hi\r\n250 host\r\n235 ok\r\n250 ok\r\n550 no such user\r\n", "550 \"no such user\"" },
        .{ "220 hi\r\n250 host\r\n235 ok\r\n250 ok\r\n250 ok\r\n250 ok\r\n250 ok\r\n554 no data\r\n", "554 \"no data\"" },
        .{ "220 hi\r\n250 host\r\n250-STARTTLS\r\n", "250 \"STARTTLS\"" },
        .{ "220\r\n", "short response: \"220\"" },
    }) |case| {
        var server: Server = .init(a, case[0]);
        try testing.expectError(error.Smtp, client.send(a, server.transport(), message, testStamp(), &diag));
        if (std.mem.find(u8, case[0], "STARTTLS") == null) try expectEqualStrings(case[1], diag.message);
    }
    {
        // STARTTLS offered and no TLS to do it with.
        var server: Server = .init(a, "220 hi\r\n250-host\r\n250 STARTTLS\r\n");
        try testing.expectError(error.Smtp, client.send(a, server.transport(), message, testStamp(), &diag));
    }
    {
        // Commands slipped in before the handshake.
        var server: Server = .init(a, "220 hi\r\n250-host\r\n250 STARTTLS\r\n220 go\r\n250 injected\r\n");
        server.tls_script = "";
        try testing.expectError(error.Smtp, client.send(a, server.transport(), message, testStamp(), &diag));
        try expectEqualStrings("smtp: data before the TLS handshake", diag.message);
        try expectEqual(0, server.upgrades);
    }
    {
        // Addresses can not carry commands: line breaks are dropped.
        var server: Server = .init(a, "220 hi\r\n250 host\r\n250 ok\r\n250 ok\r\n354 go\r\n250 ok\r\n221 bye\r\n");
        const open: smtp.Smtp = .{ .host = "mail.example.com" };
        try open.send(a, server.transport(), .{ .from = .{ .address = "a@b\r\nRSET" }, .to = &.{.{ .address = "c@d\r\nDATA" }}, .text = "t" }, testStamp(), &diag);
        try expect(std.mem.find(u8, server.heard.written(), "MAIL FROM:<a@bRSET>\r\nRCPT TO:<c@dDATA>\r\nDATA\r\n") != null);
    }
    {
        // HELO for a server without EHLO.
        var server: Server = .init(a, "220 hi\r\n502 what\r\n250 ok\r\n250 ok\r\n250 ok\r\n250 ok\r\n250 ok\r\n354 go\r\n250 ok\r\n221 bye\r\n");
        const open: smtp.Smtp = .{ .host = "mail.example.com" };
        try open.send(a, server.transport(), message, testStamp(), &diag);
        try expect(std.mem.startsWith(u8, server.heard.written(), "EHLO localhost\r\nHELO localhost\r\n"));
    }
}

test "what sendmail is given" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Writer.Allocating = .init(a);
    try Sendmail.write(a, &out.writer, .{
        .from = .{ .name = "S", .address = "s@example.com" },
        .to = &.{ .{ .name = "A", .address = "a@example.com" }, .{ .address = "b@example.com" } },
        .bcc = &.{.{ .address = "c@example.com" }},
        .subject = "é",
        .text = "body",
        .headers = &.{ .{ .name = "x-custom", .value = "one\r\nInjected: 1" }, .{ .name = "bad name", .value = "v" } },
    }, "abcdefghijklmno");
    try expectEqualStrings("Bcc: c@example.com\r\nContent-Type: text/plain; charset=UTF-8\r\nFrom: \"S\" <s@example.com>\r\n" ++
        "Message-Id: <abcdefghijklmno@example.com>\r\nSubject: =?utf-8?q?=C3=A9?=\r\nTo: a@example.com,b@example.com\r\n" ++
        "X-Custom: one  Injected: 1\r\n\r\nbody", out.written());
}

test "what needs a process or randomness compiles" {
    _ = &Sendmail.send;
    const random: mime.Stamp = .random(testing.io, "date");
    try expect(!std.mem.eql(u8, &random.boundaries[0], &random.boundaries[1]));
    for (random.id) |c| try expect(std.ascii.isAlphanumeric(c));
}
