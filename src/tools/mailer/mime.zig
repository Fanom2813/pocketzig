// Ported from: github.com/domodwyer/mailyak/v3 mime.go, attachments.go, splitter.go, mime/multipart/writer.go, mime/quotedprintable/writer.go
//! The bytes of a mail as PocketBase sends it over SMTP: multipart/mixed holding the
//! multipart/alternative of text and HTML, then the attachments.
const std = @import("std");
const mailer = @import("mailer.zig");
const sniff = @import("sniff.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

/// What differs between two sendings of one message.
pub const Stamp = struct {
    /// RFC 1123 with a numeric zone, see `date`.
    date: Bytes,
    boundaries: [2][60]u8,
    /// The left side of the Message-ID.
    id: [15]u8,

    pub fn random(io: std.Io, when: Bytes) Stamp {
        var out: Stamp = .{ .date = when, .boundaries = undefined, .id = undefined };
        for (&out.boundaries) |*boundary| {
            var bytes: [30]u8 = undefined;
            io.random(&bytes);
            boundary.* = std.fmt.bytesToHex(bytes, .lower);
        }
        const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
        var source: std.Random.IoSource = .{ .io = io };
        for (&out.id) |*c| c.* = alphabet[source.interface().uintLessThan(usize, alphabet.len)];
        return out;
    }
};

/// "Mon, 02 Jan 2006 15:04:05 +0000" for `unix` seconds in the zone `offset` minutes east of UTC.
pub fn date(buffer: *[40]u8, unix: i64, offset: i32) Bytes {
    // Years before 1970 or after 9999 do not happen to a clock.
    const local: u64 = @intCast(std.math.clamp(unix +| @as(i64, offset) * 60, 0, 253402300799));
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = local };
    const day = seconds.getEpochDay();
    const year = day.calculateYearDay();
    const month = year.calculateMonthDay();
    const time = seconds.getDaySeconds();
    const weekdays = [_]Bytes{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_]Bytes{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const zone = @abs(offset);
    return std.fmt.bufPrint(buffer, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} {c}{d:0>2}{d:0>2}", .{
        weekdays[day.day % 7],
        month.day_index + 1,
        months[month.month.numeric() - 1],
        year.year,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
        @as(u8, if (offset < 0) '-' else '+'),
        zone / 60,
        zone % 60,
        // The longest date has 31 bytes.
    }) catch unreachable;
}

/// Go's quoted-printable writer.
pub const QuotedPrintable = struct {
    w: *Writer,
    line: [78]u8 = undefined,
    len: usize = 0,
    cr: bool = false,

    pub fn writeAll(self: *QuotedPrintable, data: Bytes) Writer.Error!void {
        for (data) |b| switch (b) {
            '!'...'<', '>'...'~', ' ', '\t' => try self.put(b),
            '\r', '\n' => {
                if (self.cr and b == '\n') {
                    self.cr = false;
                    continue;
                }
                self.cr = b == '\r';
                try self.checkLast();
                try self.newLine();
            },
            else => try self.encode(b),
        };
    }

    pub fn finish(self: *QuotedPrintable) Writer.Error!void {
        try self.checkLast();
        try self.flush();
    }

    fn put(self: *QuotedPrintable, b: u8) Writer.Error!void {
        if (self.len == 75) try self.softBreak();
        self.line[self.len] = b;
        self.len += 1;
        self.cr = false;
    }

    fn encode(self: *QuotedPrintable, b: u8) Writer.Error!void {
        if (75 - self.len < 3) try self.softBreak();
        const hex = "0123456789ABCDEF";
        self.line[self.len..][0..3].* = .{ '=', hex[b >> 4], hex[b & 15] };
        self.len += 3;
    }

    /// Spaces at the end of a line are encoded.
    fn checkLast(self: *QuotedPrintable) Writer.Error!void {
        if (self.len == 0) return;
        const b = self.line[self.len - 1];
        if (b == ' ' or b == '\t') {
            self.len -= 1;
            try self.encode(b);
        }
    }

    fn softBreak(self: *QuotedPrintable) Writer.Error!void {
        self.line[self.len] = '=';
        self.len += 1;
        try self.newLine();
    }

    fn newLine(self: *QuotedPrintable) Writer.Error!void {
        self.line[self.len..][0..2].* = "\r\n".*;
        self.len += 2;
        try self.flush();
    }

    fn flush(self: *QuotedPrintable) Writer.Error!void {
        try self.w.writeAll(self.line[0..self.len]);
        self.len = 0;
    }
};

pub const WriteError = Writer.Error || Allocator.Error || error{ReadFailed};

/// Go's `%q` of a file name.
fn quoted(w: *Writer, text: Bytes) Writer.Error!void {
    try w.writeByte('"');
    for (text) |b| switch (b) {
        '"', '\\' => try w.print("\\{c}", .{b}),
        '\t' => try w.writeAll("\\t"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        0...8, 11, 12, 14...31, 127 => try w.print("\\x{x:0>2}", .{b}),
        else => try w.writeByte(b),
    };
    try w.writeByte('"');
}

fn attachment(arena: Allocator, w: *Writer, item: mailer.Attachment, disposition: Bytes, boundary: Bytes) WriteError!void {
    // 57 bytes give a line of 76; lines of 60 come from 45 bytes.
    var chunk: [45 * 80]u8 = undefined;
    var len = try item.content.readSliceShort(&chunk);
    const mime = if (item.mime.len > 0) try mailer.clean(arena, item.mime) else sniff.detect(chunk[0..len]);

    try w.print("\r\n--{s}\r\nContent-Disposition: {s};\n\tfilename=", .{ boundary, disposition });
    try quoted(w, item.name);
    try w.writeAll("; name=");
    try quoted(w, item.name);
    // Unlike mailyak, a name can not add headers of its own here.
    try w.print("\r\nContent-ID: <{s}>\r\nContent-Transfer-Encoding: base64\r\nContent-Type: {s};\n\tfilename=", .{ try mailer.clean(arena, item.name), mime });
    try quoted(w, item.name);
    try w.writeAll("; name=");
    try quoted(w, item.name);
    try w.writeAll("\r\n\r\n");
    while (len > 0) {
        var at: usize = 0;
        while (at < len) : (at += 45) {
            const part = chunk[at..@min(at + 45, len)];
            var line: [60]u8 = undefined;
            try w.writeAll(std.base64.standard.Encoder.encode(&line, part));
            // A full line ends with a break, also the last one.
            if (part.len > 42) try w.writeAll("\r\n");
        }
        if (len < chunk.len) break;
        len = try item.content.readSliceShort(&chunk);
    }
}

fn addressList(arena: Allocator, w: *Writer, name: Bytes, addresses: []const mailer.Address) WriteError!void {
    var first = true;
    for (addresses) |address| {
        const text = try mailer.clean(arena, try address.string(arena, true));
        if (text.len == 0) continue;
        if (first) try w.print("{s}: ", .{name}) else try w.writeByte(',');
        first = false;
        try w.writeAll(text);
    }
    if (!first) try w.writeAll("\r\n");
}

fn textPart(w: *Writer, kind: Bytes, data: Bytes, boundary: Bytes, first: *bool) Writer.Error!void {
    if (data.len == 0) return;
    if (!first.*) try w.writeAll("\r\n");
    first.* = false;
    try w.print("--{s}\r\nContent-Transfer-Encoding: quoted-printable\r\nContent-Type: {s}; charset=UTF-8\r\n\r\n", .{ boundary, kind });
    var qp: QuotedPrintable = .{ .w = w };
    try qp.writeAll(data);
    try qp.finish();
}

/// Writes the whole message. `plain` is the text part; `scratch` holds what is needed meanwhile.
/// The Bcc addresses are not written.
pub fn write(scratch: Allocator, w: *Writer, message: mailer.Message, plain: Bytes, stamp: Stamp) WriteError!void {
    const from = try mailer.clean(scratch, message.from.address);
    if (message.from.name.len > 0) {
        try w.print("From: {s} <{s}>\r\n", .{ try mailer.headerText(scratch, "UTF-8", message.from.name), from });
    } else try w.print("From: {s}\r\n", .{from});
    try w.print("MIME-Version: 1.0\r\nDate: {s}\r\nSubject: {s}\r\n", .{ stamp.date, try mailer.headerText(scratch, "UTF-8", message.subject) });
    try addressList(scratch, w, "To", message.to);
    try addressList(scratch, w, "CC", message.cc);

    var has_id = false;
    for (message.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "Message-ID")) has_id = true;
        const name = try mailer.clean(scratch, header.name);
        // A name with a colon or a space would be read as something else.
        if (name.len == 0 or std.mem.findAny(u8, name, ": \t") != null) continue;
        try w.print("{s}: {s}\r\n", .{ name, try mailer.headerText(scratch, "UTF-8", header.value) });
    }
    if (!has_id) {
        if (mailer.domainOf(from)) |domain| {
            const value = try std.fmt.allocPrint(scratch, "<{s}@{s}>", .{ &stamp.id, domain });
            try w.print("Message-ID: {s}\r\n", .{try mailer.headerText(scratch, "UTF-8", value)});
        }
    }

    const has_body = message.html.len > 0 or plain.len > 0;
    const count = message.attachments.len + message.inline_attachments.len;
    if (!has_body and count == 0) return w.writeAll("\r\n");
    const mixed: Bytes = &stamp.boundaries[0];
    const alternative: Bytes = &stamp.boundaries[1];
    try w.print("Content-Type: multipart/mixed;\r\n\tboundary=\"{s}\"; charset=UTF-8\r\n\r\n", .{mixed});
    if (has_body) {
        try w.print("--{s}\r\nContent-Type: multipart/alternative;\r\n\tboundary=\"{s}\"\r\n\r\n", .{ mixed, alternative });
        var first = true;
        try textPart(w, "text/plain", plain, alternative, &first);
        try textPart(w, "text/html", message.html, alternative, &first);
        try w.print("\r\n--{s}--\r\n", .{alternative});
    }
    for (message.attachments) |item| try attachment(scratch, w, item, "attachment", mixed);
    for (message.inline_attachments) |item| try attachment(scratch, w, item, "inline", mixed);
    try w.print("\r\n--{s}--\r\n", .{mixed});
}
