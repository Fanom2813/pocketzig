// Partial port of: tools/mailer/smtp.go, net/smtp/smtp.go, net/smtp/auth.go, net/textproto, github.com/domodwyer/mailyak/v3 sender.go (missing: connecting and TLS, the caller gives the streams)
//! A small SMTP client over std.Io streams, doing what Go's does for PocketBase.
//!
//! zig-libs' smtp (docs/LIBRARIES.md, read at commit 3401d76) is not used: about 12,000 unreviewed lines
//! with their sasl, x509 and Unicode modules; no CRAM-MD5; TLS is only a seam that the caller fills, as
//! here; its transport has no time limits; its composer does not write the messages that mailyak writes.
//! What it does right is done here too: no line breaks in commands, bounded replies, nothing buffered
//! over STARTTLS, no password without TLS.
const std = @import("std");
const mailer = @import("mailer.zig");
const mime = @import("mime.zig");
const html2text = @import("html2text.zig");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const Streams = struct {
    /// Its buffer bounds the length of a reply line.
    reader: *Reader,
    writer: *Writer,
};

/// Does the TLS handshake of STARTTLS, checking the certificate against the host, and gives
/// the streams inside it.
pub const StartTls = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) anyerror!Streams,
};

/// A connection to the server. Time limits are its business.
pub const Transport = struct {
    streams: Streams,
    /// Null when the program can not do TLS.
    start_tls: ?StartTls = null,
    /// The connection began with TLS.
    encrypted: bool = false,
};

pub const Smtp = struct {
    host: Bytes,
    username: Bytes = "",
    password: Bytes = "",
    /// "PLAIN" or "LOGIN", as in the settings. PLAIN when it is neither.
    auth_method: enum { plain, login, cram_md5 } = .plain,
    /// The name given with EHLO.
    local_name: Bytes = "",

    pub const Error = Allocator.Error || error{ Smtp, Canceled };

    /// Why `send` returned `error.Smtp`.
    pub const Diagnostic = struct { message: Bytes = "" };

    /// Sends `message` over a connection that nothing was read from yet. `arena` holds what is
    /// needed meanwhile and the message of `diag`.
    pub fn send(self: Smtp, arena: Allocator, transport: Transport, message: mailer.Message, stamp: mime.Stamp, diag: *Diagnostic) Error!void {
        var session: Session = .{ .arena = arena, .diag = diag, .transport = transport, .streams = transport.streams, .tls = transport.encrypted, .local_name = self.local_name };
        session.run(self, message, stamp) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Smtp => return error.Smtp,
            error.Canceled => return error.Canceled,
            else => return session.fail("smtp: {s}", .{@errorName(err)}),
        };
    }
};

const Reply = struct { code: u16, text: Bytes };

const max_reply = 64 * 1024;

const Session = struct {
    arena: Allocator,
    diag: *Smtp.Diagnostic,
    transport: Transport,
    streams: Streams,
    tls: bool,
    local_name: Bytes,
    greeted: bool = false,
    /// The extensions of EHLO with their parameters.
    extensions: std.ArrayList(struct { Bytes, Bytes }) = .empty,

    fn fail(s: *Session, comptime format: []const u8, args: anytype) error{ Smtp, OutOfMemory } {
        s.diag.message = std.fmt.allocPrint(s.arena, format, args) catch return error.OutOfMemory;
        return error.Smtp;
    }

    fn readLine(s: *Session) !Bytes {
        const line = s.streams.reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return s.fail("smtp: connection closed", .{}),
            error.StreamTooLong => return s.fail("smtp: reply line too long", .{}),
            error.ReadFailed => return err,
        };
        return std.mem.trimEnd(u8, line, "\r\n");
    }

    /// Go's `ReadResponse`: `expect` is a code or its first two digits, 0 takes any.
    fn reply(s: *Session, expect: u16) !Reply {
        var text: std.ArrayList(u8) = .empty;
        var code: u16 = 0;
        var more = true;
        var first = true;
        while (more) {
            const line = try s.readLine();
            const valid = line.len >= 4 and (line[3] == ' ' or line[3] == '-');
            const found: ?u16 = if (valid) std.fmt.parseInt(u16, line[0..3], 10) catch null else null;
            if (first) {
                code = found orelse return s.fail("short response: \"{f}\"", .{std.zig.fmtString(line)});
                try text.appendSlice(s.arena, line[4..]);
                more = line[3] == '-';
                first = false;
            } else {
                try text.append(s.arena, '\n');
                if (found == code) {
                    try text.appendSlice(s.arena, line[4..]);
                    more = line[3] == '-';
                } else try text.appendSlice(s.arena, line);
            }
            if (text.items.len > max_reply) return s.fail("smtp: reply too long", .{});
        }
        const matches = switch (expect) {
            0 => true,
            1...99 => code / 10 == expect,
            else => code == expect,
        };
        if (!matches) return s.fail("{d:0>3} \"{f}\"", .{ code, std.zig.fmtString(text.items) });
        return .{ .code = code, .text = text.items };
    }

    fn command(s: *Session, expect: u16, comptime format: []const u8, args: anytype) !Reply {
        try s.streams.writer.print(format ++ "\r\n", args);
        try s.streams.writer.flush();
        return s.reply(expect);
    }

    /// Nothing that could end the line may reach a command.
    fn oneLine(s: *Session, text: Bytes) !Bytes {
        if (std.mem.findAny(u8, text, "\r\n\x00") != null) return s.fail("smtp: A line must not contain CR or LF", .{});
        return text;
    }

    fn ehlo(s: *Session) !void {
        const name = if (s.local_name.len > 0) s.local_name else "localhost";
        s.extensions.clearRetainingCapacity();
        const answer = s.command(250, "EHLO {s}", .{name}) catch |err| {
            if (err != error.Smtp) return err;
            _ = try s.command(250, "HELO {s}", .{name});
            return;
        };
        var lines = std.mem.splitScalar(u8, answer.text, '\n');
        _ = lines.first();
        while (lines.next()) |entry| {
            const at = std.mem.findScalar(u8, entry, ' ') orelse entry.len;
            try s.extensions.append(s.arena, .{ entry[0..at], entry[@min(at + 1, entry.len)..] });
        }
    }

    fn has(s: *const Session, name: Bytes) bool {
        for (s.extensions.items) |extension| {
            if (std.mem.eql(u8, extension[0], name)) return true;
        }
        return false;
    }

    fn base64(s: *Session, data: Bytes) !Bytes {
        const codec = std.base64.standard.Encoder;
        return codec.encode(try s.arena.alloc(u8, codec.calcSize(data.len)), data);
    }

    fn authenticate(s: *Session, smtp: Smtp) !void {
        const local = for ([_]Bytes{ "localhost", "127.0.0.1", "::1" }) |name| {
            if (std.mem.eql(u8, smtp.host, name)) break true;
        } else false;
        // Credentials never go over a connection that anyone can read.
        if (smtp.auth_method != .cram_md5 and !s.tls and !local) {
            _ = s.command(221, "QUIT", .{}) catch {};
            return s.fail("unencrypted connection", .{});
        }
        const first: Bytes = switch (smtp.auth_method) {
            .plain => try std.mem.concat(s.arena, u8, &.{ "AUTH PLAIN ", try s.base64(try std.mem.concat(s.arena, u8, &.{ "\x00", smtp.username, "\x00", smtp.password })) }),
            .login => "AUTH LOGIN",
            .cram_md5 => "AUTH CRAM-MD5",
        };
        var answer = try s.command(0, "{s}", .{first});
        while (true) {
            var challenge = answer.text;
            switch (answer.code) {
                334 => {
                    const codec = std.base64.standard.Decoder;
                    const size = codec.calcSizeForSlice(answer.text) catch return s.abort("illegal base64 data");
                    const out = try s.arena.alloc(u8, size);
                    codec.decode(out, answer.text) catch return s.abort("illegal base64 data");
                    challenge = out;
                },
                235 => return,
                else => {
                    const message = try std.fmt.allocPrint(s.arena, "{d:0>3} \"{f}\"", .{ answer.code, std.zig.fmtString(answer.text) });
                    return s.abort(message);
                },
            }
            const response: Bytes = switch (smtp.auth_method) {
                .plain => return s.abort("unexpected server challenge"),
                .login => if (std.ascii.eqlIgnoreCase(challenge, "username:"))
                    smtp.username
                else if (std.ascii.eqlIgnoreCase(challenge, "password:"))
                    smtp.password
                else
                    return,
                .cram_md5 => blk: {
                    var digest: [16]u8 = undefined;
                    std.crypto.auth.hmac.HmacMd5.create(&digest, challenge, smtp.password);
                    break :blk try std.fmt.allocPrint(s.arena, "{s} {s}", .{ smtp.username, &std.fmt.bytesToHex(digest, .lower) });
                },
            };
            answer = try s.command(0, "{s}", .{try s.base64(response)});
        }
    }

    fn abort(s: *Session, message: Bytes) !void {
        _ = s.command(501, "*", .{}) catch {};
        _ = s.command(221, "QUIT", .{}) catch {};
        return s.fail("{s}", .{message});
    }

    /// QUIT, whose outcome must not replace the message of an earlier failure.
    fn goodbye(s: *Session) void {
        const message = s.diag.message;
        defer s.diag.message = message;
        _ = s.command(221, "QUIT", .{}) catch {};
    }

    fn run(s: *Session, smtp: Smtp, message: mailer.Message, stamp: mime.Stamp) !void {
        _ = try s.reply(220);
        _ = try s.oneLine(s.local_name);
        try s.ehlo();
        // Every way out after the greeting says goodbye.
        var quit = true;
        defer if (quit) s.goodbye();
        if (!s.tls and s.has("STARTTLS")) {
            if (s.transport.start_tls) |tls| {
                _ = try s.command(220, "STARTTLS", .{});
                // Bytes sent before the handshake would be taken for protected ones.
                if (s.streams.reader.bufferedLen() > 0) return s.fail("smtp: data before the TLS handshake", .{});
                s.streams = try tls.run(tls.ctx);
                s.tls = true;
                try s.ehlo();
            } else return s.fail("smtp: the server offers STARTTLS and there is no TLS", .{});
        }
        if (smtp.username.len > 0 or smtp.password.len > 0) {
            s.authenticate(smtp) catch |err| {
                quit = false;
                return err;
            };
        }

        const from = try s.oneLine(try mailer.clean(s.arena, message.from.address));
        _ = try s.command(250, "MAIL FROM:<{s}>{s}{s}", .{
            from,
            @as(Bytes, if (s.has("8BITMIME")) " BODY=8BITMIME" else ""),
            @as(Bytes, if (s.has("SMTPUTF8")) " SMTPUTF8" else ""),
        });
        for ([_][]const mailer.Address{ message.to, message.cc, message.bcc }) |group| {
            for (group) |recipient| {
                const address = try mailer.clean(s.arena, recipient.address);
                if (address.len == 0) continue;
                _ = try s.command(25, "RCPT TO:<{s}>", .{try s.oneLine(address)});
            }
        }

        var plain = message.text;
        if (plain.len == 0) plain = html2text.html2Text(s.arena, message.html) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // HTML that can not be read has no text version.
            error.NestingDepth => "",
        };
        _ = try s.command(354, "DATA", .{});
        var buffer: [1024]u8 = undefined;
        var dots: DotWriter = .init(s.streams.writer, &buffer);
        // A failure from here on leaves the data unfinished, so the server drops the message.
        quit = false;
        try mime.write(s.arena, &dots.writer, message, plain, stamp);
        try dots.finish();
        try s.streams.writer.flush();
        _ = try s.reply(250);
        quit = true;
    }
};

/// Go's textproto dot writer: a dot at the start of a line is doubled, "\n" becomes "\r\n",
/// and "." on its own line ends the data.
pub const DotWriter = struct {
    out: *Writer,
    writer: Writer,
    state: enum { line_start, cr, data } = .line_start,

    pub fn init(out: *Writer, buffer: []u8) DotWriter {
        return .{ .out = out, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }

    fn put(self: *DotWriter, bytes: Bytes) Writer.Error!void {
        for (bytes) |c| {
            switch (self.state) {
                .line_start => {
                    if (c == '.') try self.out.writeByte('.');
                    self.state = if (c == '\r') .cr else .data;
                    if (c == '\n') {
                        try self.out.writeByte('\r');
                        self.state = .line_start;
                    }
                },
                .data => {
                    if (c == '\r') self.state = .cr;
                    if (c == '\n') {
                        try self.out.writeByte('\r');
                        self.state = .line_start;
                    }
                },
                .cr => self.state = if (c == '\n') .line_start else .data,
            }
            try self.out.writeByte(c);
        }
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        // Every `Writer` of this type is the field of a `DotWriter`.
        const self: *DotWriter = @alignCast(@fieldParentPtr("writer", w));
        try self.put(w.buffered());
        w.end = 0;
        var written: usize = 0;
        for (data, 0..) |bytes, i| {
            for (0..if (i == data.len - 1) splat else 1) |_| {
                try self.put(bytes);
                written += bytes.len;
            }
        }
        return written;
    }

    pub fn finish(self: *DotWriter) Writer.Error!void {
        try self.writer.flush();
        switch (self.state) {
            .data => try self.out.writeAll("\r\n"),
            .cr => try self.out.writeByte('\n'),
            .line_start => {},
        }
        try self.out.writeAll(".\r\n");
    }
};
