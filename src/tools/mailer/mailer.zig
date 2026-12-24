// Partial port of: tools/mailer/mailer.go, net/mail/message.go, mime/encodedword.go (missing: the OnSend hook, the caller triggers it around `send`)
//! The message of a mail and how addresses and words are written in its headers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const Smtp = @import("smtp.zig").Smtp;
pub const Sendmail = @import("sendmail.zig").Sendmail;
pub const html2Text = @import("html2text.zig").html2Text;
pub const sniff = @import("sniff.zig").detect;

pub const Address = struct {
    name: Bytes = "",
    address: Bytes,

    /// Go's `mail.Address.String`.
    pub fn write(self: Address, w: *Writer) Writer.Error!void {
        const at = std.mem.findScalarLast(u8, self.address, '@');
        const local = if (at) |i| self.address[0..i] else self.address;
        const domain = if (at) |i| self.address[i + 1 ..] else "";
        if (self.name.len > 0) {
            var printable = true;
            for (self.name) |b| {
                if (b >= 0x80 or ((b < '!' or b > '~') and b != ' ' and b != '\t')) printable = false;
            }
            if (printable) {
                try quote(w, self.name);
            } else {
                const base64 = std.mem.findAny(u8, self.name, "\"#$%&'(),.:;<>@[]^`{|}~") != null;
                try encodeWord(w, "utf-8", if (base64) .b else .q, self.name);
            }
            try w.writeByte(' ');
        }
        try w.writeByte('<');
        for (local, 0..) |b, i| {
            const atext = b >= 0x80 or (b >= '!' and b <= '~' and std.mem.findScalar(u8, "()<>[]:;@\\,\".", b) == null);
            // A dot is fine between two other characters.
            if (atext or (b == '.' and i > 0 and local[i - 1] != '.' and i < local.len - 1)) continue;
            try quote(w, local);
            break;
        } else try w.writeAll(local);
        try w.writeByte('@');
        try writeWithoutBreaks(w, domain);
        try w.writeByte('>');
    }

    /// The whole address, or only the part with the "@".
    pub fn string(self: Address, arena: Allocator, with_name: bool) Allocator.Error!Bytes {
        if (!with_name or self.name.len == 0) return clean(arena, self.address);
        var out: Writer.Allocating = .init(arena);
        self.write(&out.writer) catch return error.OutOfMemory;
        return out.written();
    }
};

fn quote(w: *Writer, text: Bytes) Writer.Error!void {
    try w.writeByte('"');
    for (text) |b| {
        if (b >= 0x80 or (b >= '!' and b <= '~' and b != '"' and b != '\\') or b == ' ' or b == '\t') {
            try w.writeByte(b);
        } else if (b >= ' ' and b <= '~') {
            try w.writeByte('\\');
            try w.writeByte(b);
        }
        // Control characters are dropped.
    }
    try w.writeByte('"');
}

fn writeWithoutBreaks(w: *Writer, text: Bytes) Writer.Error!void {
    for (text) |b| {
        if (b != '\r' and b != '\n' and b != 0) try w.writeByte(b);
    }
}

/// `text` without CR, LF and NUL, so that it can not start a header or a command of its own.
pub fn clean(arena: Allocator, text: Bytes) Allocator.Error!Bytes {
    if (std.mem.findAny(u8, text, "\r\n\x00") == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    for (text) |b| {
        if (b != '\r' and b != '\n' and b != 0) out.appendAssumeCapacity(b);
    }
    return out.items;
}

pub const WordEncoding = enum { q, b };

/// Go's `mime.WordEncoder.Encode` for UTF-8 text (RFC 2047); plain text stays as it is.
pub fn encodeWord(w: *Writer, charset: Bytes, encoding: WordEncoding, text: Bytes) Writer.Error!void {
    for (text) |b| {
        if ((b < ' ' or b > '~') and b != '\t') break;
    } else return w.writeAll(text);
    const max_content = 75 - "=?UTF-8?q??=".len;
    const letter: Bytes = if (encoding == .q) "q" else "b";
    try w.print("=?{s}?{s}?", .{ charset, letter });
    const codec = std.base64.standard.Encoder;
    const max_raw = max_content / 4 * 3;
    var start: usize = 0;
    var length: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        const plain = b >= ' ' and b <= '~' and b != '=' and b != '?' and b != '_';
        // An invalid byte counts as one rune.
        var rune: usize = if (b < 0x80) 1 else std.unicode.utf8ByteSequenceLength(b) catch 1;
        if (rune > 1 and (rune > text.len - i or !std.unicode.utf8ValidateSlice(text[i..][0..rune]))) rune = 1;
        const cost = if (encoding == .b) rune else if (plain) 1 else 3 * rune;
        const limit: usize = if (encoding == .b) max_raw else max_content;
        if (length + cost > limit and (encoding == .q or codec.calcSize(text.len) > max_content)) {
            if (encoding == .b) {
                try codec.encodeWriter(w, text[start..i]);
                start = i;
            }
            try w.print("?= =?{s}?{s}?", .{ charset, letter });
            length = 0;
        }
        if (encoding == .q) for (text[i..][0..rune]) |c| {
            if (c == ' ') {
                try w.writeByte('_');
            } else if (c >= '!' and c <= '~' and c != '=' and c != '?' and c != '_') {
                try w.writeByte(c);
            } else try w.print("={X:0>2}", .{c});
        };
        length += cost;
        i += rune;
    }
    if (encoding == .b) try codec.encodeWriter(w, text[start..]);
    try w.writeAll("?=");
}

/// `text` without line breaks, Q encoded when it has to be.
pub fn headerText(arena: Allocator, charset: Bytes, text: Bytes) Allocator.Error!Bytes {
    var out: Writer.Allocating = .init(arena);
    encodeWord(&out.writer, charset, .q, try clean(arena, text)) catch return error.OutOfMemory;
    return out.written();
}

pub const Header = struct { name: Bytes, value: Bytes };

pub const Attachment = struct {
    name: Bytes,
    /// Read once, when the message is written.
    content: *std.Io.Reader,
    /// Told from the first bytes when empty.
    mime: Bytes = "",
};

pub const Message = struct {
    from: Address,
    to: []const Address = &.{},
    bcc: []const Address = &.{},
    cc: []const Address = &.{},
    subject: Bytes = "",
    html: Bytes = "",
    text: Bytes = "",
    headers: []const Header = &.{},
    attachments: []const Attachment = &.{},
    /// Referred to by the HTML as "cid:name".
    inline_attachments: []const Attachment = &.{},
};

/// The addresses as strings. Without names only the part with the "@" is kept, so that
/// nothing is wrapped in angle brackets.
pub fn addressesToStrings(arena: Allocator, addresses: []const Address, with_name: bool) Allocator.Error![]const Bytes {
    const out = try arena.alloc(Bytes, addresses.len);
    for (addresses, out) |address, *text| text.* = try address.string(arena, with_name);
    return out;
}

/// The domain of the sender for a Message-ID, when the address has exactly one "@".
pub fn domainOf(address: Bytes) ?Bytes {
    var parts = std.mem.splitScalar(u8, address, '@');
    _ = parts.first();
    const domain = parts.next() orelse return null;
    return if (parts.next() == null) domain else null;
}
