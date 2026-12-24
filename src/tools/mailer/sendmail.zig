// Partial port of: tools/mailer/sendmail.go, net/http/header.go (missing: the order of equal header names)
//! Mails through the "sendmail" command, for development and tests.
const std = @import("std");
const mailer = @import("mailer.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const Sendmail = struct {
    pub fn send(io: std.Io, arena: Allocator, message: mailer.Message, id: *const [15]u8) !void {
        var data: Writer.Allocating = .init(arena);
        try write(arena, &data.writer, message, id);

        const path = for ([_]Bytes{ "/usr/sbin/sendmail", "/usr/bin/sendmail" }) |path| {
            std.Io.Dir.accessAbsolute(io, path, .{ .execute = true }) catch continue;
            break path;
        } else "sendmail";
        var child = std.process.spawn(io, .{ .argv = &.{ path, "-i", "-t" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch |err| switch (err) {
            error.FileNotFound => return error.SendmailNotFound,
            else => return err,
        };
        defer child.kill(io);
        // `.pipe` was asked for, so there is one.
        const stdin = child.stdin.?;
        try stdin.writeStreamingAll(io, data.written());
        stdin.close(io);
        child.stdin = null;
        const term = try child.wait(io);
        if (term != .exited or term.exited != 0) return error.SendmailFailed;
    }

    const Field = struct { name: Bytes, value: Bytes };

    /// Go's `textproto.CanonicalMIMEHeaderKey`, or null for a name that is no token.
    fn canonical(arena: Allocator, name: Bytes) Allocator.Error!?Bytes {
        if (name.len == 0) return null;
        const out = try arena.alloc(u8, name.len);
        var upper = true;
        for (name, out) |b, *c| {
            if (!std.ascii.isAlphanumeric(b) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", b) == null) return null;
            c.* = if (upper) std.ascii.toUpper(b) else std.ascii.toLower(b);
            upper = b == '-';
        }
        return out;
    }

    fn set(arena: Allocator, fields: *std.ArrayList(Field), name: Bytes, value: Bytes) Allocator.Error!void {
        const key = try canonical(arena, name) orelse return;
        // Line breaks become spaces, as Go writes them.
        const copy = try arena.dupe(u8, value);
        std.mem.replaceScalar(u8, copy, '\r', ' ');
        std.mem.replaceScalar(u8, copy, '\n', ' ');
        std.mem.replaceScalar(u8, copy, 0, ' ');
        const text = std.mem.trim(u8, copy, " \t");
        for (fields.items) |*field| {
            if (std.mem.eql(u8, field.name, key)) {
                field.value = text;
                return;
            }
        }
        try fields.append(arena, .{ .name = key, .value = text });
    }

    fn joined(arena: Allocator, addresses: []const mailer.Address) Allocator.Error!Bytes {
        return std.mem.join(arena, ",", try mailer.addressesToStrings(arena, addresses, false));
    }

    fn lessThan(_: void, a: Field, b: Field) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }

    /// What is given to the command: headers sorted by name, then the HTML or the text.
    pub fn write(arena: Allocator, w: *Writer, message: mailer.Message, id: *const [15]u8) (Allocator.Error || Writer.Error)!void {
        var fields: std.ArrayList(Field) = .empty;
        var from: Writer.Allocating = .init(arena);
        try message.from.write(&from.writer);
        try set(arena, &fields, "Subject", try mailer.headerText(arena, "utf-8", message.subject));
        try set(arena, &fields, "From", from.written());
        try set(arena, &fields, "To", try joined(arena, message.to));
        try set(arena, &fields, "Content-Type", if (message.html.len > 0) "text/html; charset=UTF-8" else "text/plain; charset=UTF-8");
        if (message.cc.len > 0) try set(arena, &fields, "Cc", try joined(arena, message.cc));
        if (message.bcc.len > 0) try set(arena, &fields, "Bcc", try joined(arena, message.bcc));
        var has_id = false;
        for (message.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Message-ID") and header.value.len > 0) has_id = true;
            try set(arena, &fields, header.name, header.value);
        }
        if (!has_id) {
            if (mailer.domainOf(message.from.address)) |domain| {
                try set(arena, &fields, "Message-ID", try std.fmt.allocPrint(arena, "<{s}@{s}>", .{ id, domain }));
            }
        }
        std.mem.sort(Field, fields.items, {}, lessThan);
        for (fields.items) |field| try w.print("{s}: {s}\r\n", .{ field.name, field.value });
        try w.writeAll("\r\n");
        try w.writeAll(if (message.html.len > 0) message.html else message.text);
    }
};
