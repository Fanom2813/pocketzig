// Ported from: plugins/jsvm/form_data.go
//! `FormData` of scripts and its multipart encoding for `$http.send`. The class is script code: only the sending needs
//! to be Zig. Entries keep the order of their first key (Go's map has none).
const std = @import("std");
const File = @import("../../tools/filesystem/file.zig");
const random = @import("../../tools/security/random.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Defines the global `FormData`. `__pairs` is what `$http.send` takes: a value that is no file is a string,
/// as `cast.ToString` makes it.
pub const script =
    \\(function () {
    \\    "use strict"
    \\    const data = new WeakMap()
    \\    const of = (form) => data.get(form)
    \\    const all = (form, key) => of(form).get(String(key))
    \\    const text = (v) => typeof v === "object" ? v ?? "" : String(v ?? "")
    \\    class FormData {
    \\        constructor() { data.set(this, new Map()) }
    \\        append(key, value) { const list = all(this, key); if (list) list.push(value); else this.set(key, value) }
    \\        set(key, value) { of(this).set(String(key), [value]) }
    \\        delete(key) { of(this).delete(String(key)) }
    \\        get(key) { return all(this, key)?.[0] ?? null }
    \\        getAll(key) { return [...(all(this, key) ?? [])] }
    \\        has(key) { return !!all(this, key)?.length }
    \\        keys() { return [...of(this).keys()] }
    \\        values() { return [...of(this).values()].flat(1) }
    \\        entries() { return [...of(this)].flatMap(([k, list]) => list.map((v) => [k, v])) }
    \\        __pairs() { return this.entries().map(([k, v]) => [k, text(v)]) }
    \\    }
    \\    globalThis.FormData = FormData
    \\})
;

pub const Part = struct {
    name: Bytes,
    value: union(enum) { text: Bytes, file: *const File },
};

pub const Multipart = struct { content_type: Bytes, body: Bytes };

/// `toMultipart`, as Go's mime/multipart writes it.
pub fn toMultipart(arena: Allocator, io: std.Io, parts: []const Part) !Multipart {
    var seed: [60]u8 = undefined;
    try random.randomString(io, &seed, "0123456789abcdef");
    const boundary = try arena.dupe(u8, &seed);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (parts, 0..) |part, i| {
        try w.print("{s}--{s}\r\nContent-Disposition: form-data; name=\"", .{ if (i == 0) "" else "\r\n", boundary });
        try quote(w, part.name);
        switch (part.value) {
            .text => |text| {
                try w.writeAll("\"\r\n\r\n");
                try w.writeAll(text);
            },
            .file => |file| {
                try w.writeAll("\"; filename=\"");
                try quote(w, file.original_name);
                try w.writeAll("\"\r\nContent-Type: application/octet-stream\r\n\r\n");
                var buffer: [4096]u8 = undefined;
                var content = try file.open(io, &buffer);
                defer content.close(io);
                _ = try content.reader().streamRemaining(w);
            },
        }
    }
    try w.print("{s}--{s}--\r\n", .{ if (parts.len == 0) "" else "\r\n", boundary });
    return .{ .content_type = try std.mem.concat(arena, u8, &.{ "multipart/form-data; boundary=", boundary }), .body = out.written() };
}

/// `escapeQuotes`.
fn quote(w: *std.Io.Writer, text: Bytes) !void {
    for (text) |c| switch (c) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        '\r' => try w.writeAll("%0D"),
        '\n' => try w.writeAll("%0A"),
        else => try w.writeByte(c),
    };
}

test "TestFormDataToMultipart" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try File.fromBytes(a, std.testing.io, "abc", "test");
    const made = try toMultipart(a, std.testing.io, &.{
        .{ .name = "a", .value = .{ .text = "1" } },
        .{ .name = "b", .value = .{ .text = "test1" } },
        .{ .name = "b", .value = .{ .text = "test2" } },
        .{ .name = "c", .value = .{ .file = file } },
    });
    try std.testing.expect(std.mem.indexOf(u8, made.content_type, "multipart/form-data; boundary=") != null);
    for ([_]Bytes{
        "Content-Disposition: form-data; name=\"a\"\r\n\r\n1",
        "Content-Disposition: form-data; name=\"b\"\r\n\r\ntest1",
        "Content-Disposition: form-data; name=\"b\"\r\n\r\ntest2",
        "Content-Disposition: form-data; name=\"c\"; filename=\"test\"\r\nContent-Type: application/octet-stream\r\n\r\nabc",
    }) |part| try std.testing.expect(std.mem.indexOf(u8, made.body, part) != null);
}
