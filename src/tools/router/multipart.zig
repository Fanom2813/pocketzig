// Partial port of: tools/router/buffer_with_file.go, mime/multipart (missing: quoted-printable parts, bare LF boundaries)
const std = @import("std");
const Event = @import("Event.zig");
const Error = Event.Error;
const S = []const u8;
const m = std.mem;
const Io = std.Io;
const worker = @import("../worker.zig");

/// Supply a private directory. Files are unlinked immediately after opening.
pub const Temp = struct {
    io: Io,
    dir: Io.Dir,

    fn create(t: Temp, name: S) Error!Io.File {
        const file = t.dir.createFile(t.io, name, .{ .read = true, .exclusive = true }) catch return error.WriteFailed;
        errdefer file.close(t.io);
        t.dir.deleteFile(t.io, name) catch return error.WriteFailed;
        return file;
    }
    fn open(t: Temp, a: m.Allocator) Error!Io.File {
        var nonce: [16]u8 = undefined;
        t.io.random(&nonce);
        const name = try a.print("pb-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
        const pool = worker.io(t.io);
        var job = pool.concurrent(create, .{ t, name }) catch return error.Internal;
        return job.await(pool);
    }
    fn write(t: Temp, file: Io.File, bytes: S) Error!void {
        if (bytes.len == 0) return;
        const pool = worker.io(t.io);
        var job = pool.concurrent(Io.File.writeStreamingAll, .{ file, t.io, bytes }) catch return error.Internal;
        job.await(pool) catch return error.WriteFailed;
    }
};
pub const File = struct {
    key: S,
    name: S,
    original_name: S = "",
    mime: S,
    header_start: usize = 0,
    memory: S = "",
    disk: ?Io.File = null,
    size: usize = 0,

    pub fn close(f: File, t: Temp) void {
        if (f.disk) |file| file.close(t.io);
    }
    pub fn readAt(f: File, io: Io, offset: usize, buf: []u8) Error!usize {
        if (offset >= f.size) return 0;
        const n = @min(buf.len, f.memory.len -| offset);
        if (n != 0) @memcpy(buf[0..n], f.memory[offset..][0..n]);
        if (n < buf.len and offset + n < f.size) {
            const file = f.disk orelse return error.ReadFailed;
            const pool = worker.io(io);
            const pos: u64 = offset + n - f.memory.len;
            var job = pool.concurrent(Io.File.readPositionalAll, .{ file, io, buf[n..], pos }) catch return error.Internal;
            return n + (job.await(pool) catch return error.ReadFailed);
        }
        return n;
    }
};
/// The body, with what is left of its limit.
const Input = struct {
    r: *Io.Reader,
    left: usize,

    fn use(in: *Input, n: usize) Error!void {
        if (n > in.left) return error.TooLarge;
        in.left -= n;
        in.r.toss(n);
    }
    /// The next line with its end. The last one of a body may have none.
    fn line(in: *Input) Error!S {
        const found = in.r.peekDelimiterInclusive('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.TooLarge,
            error.ReadFailed => return error.ReadFailed,
            error.EndOfStream => in.r.buffered(),
        };
        if (found.len == 0) return error.BadRequest;
        // `use` only moves the position, the bytes stay until the next read.
        try in.use(found.len);
        return found;
    }
    /// Passes the bytes up to `marker` to the part and takes the marker.
    fn until(in: *Input, marker: S, part: *Part, e: *Event, budget: *usize) Error!void {
        if (in.r.buffer.len < marker.len) return error.BadRequest;
        while (true) {
            const bytes = in.r.peekGreedy(marker.len) catch |err| switch (err) {
                error.EndOfStream => return error.BadRequest,
                error.ReadFailed => return error.ReadFailed,
            };
            const found = m.find(u8, bytes, marker);
            const n = found orelse bytes.len - marker.len + 1;
            try part.push(e, budget, bytes[0..n]);
            try in.use(n);
            if (found != null) return in.use(marker.len);
        }
    }
};

/// A parameter of a header value such as `form-data; name="a"; filename="b;c.txt"`, or null.
fn parameter(a: m.Allocator, raw: S, name: S) Error!?S {
    var i = m.findScalar(u8, raw, ';') orelse return null;
    while (i < raw.len) {
        i += 1;
        const equals = m.findScalarPos(u8, raw, i, '=') orelse return null;
        const key = m.trim(u8, raw[i..equals], " \t");
        var start = equals + 1;
        while (start < raw.len and (raw[start] == ' ' or raw[start] == '\t')) start += 1;
        var value: S = "";
        if (start < raw.len and raw[start] == '"') {
            var out: std.ArrayList(u8) = .empty;
            i = start + 1;
            while (i < raw.len and raw[i] != '"') : (i += 1) {
                // A backslash escapes a special character only; Windows paths keep theirs.
                if (raw[i] == '\\' and i + 1 < raw.len and m.findScalar(u8, "()<>@,;:\\\"/[]?=", raw[i + 1]) != null) i += 1;
                try out.append(a, raw[i]);
            }
            value = out.items;
            i = m.findScalarPos(u8, raw, @min(i + 1, raw.len), ';') orelse raw.len;
        } else {
            i = m.findScalarPos(u8, raw, start, ';') orelse raw.len;
            value = try a.dupe(u8, m.trim(u8, raw[start..i], " \t"));
        }
        if (std.ascii.eqlIgnoreCase(key, name)) return value;
    }
    return null;
}

/// filename*=utf-8''%e2%82%ac (RFC 2231) wins over filename.
fn fileName(a: m.Allocator, disposition: S) Error!S {
    var name: S = "";
    if (try parameter(a, disposition, "filename*")) |extended| {
        var parts = m.splitScalar(u8, extended, '\'');
        const charset = parts.first();
        _ = parts.next();
        if (std.ascii.eqlIgnoreCase(charset, "utf-8") or std.ascii.eqlIgnoreCase(charset, "us-ascii")) {
            name = try @import("Pattern.zig").decode(a, parts.rest());
        }
    }
    if (name.len == 0) name = try parameter(a, disposition, "filename") orelse "";
    return name[if (m.findScalarLast(u8, name, '/')) |slash| slash + 1 else 0..];
}

const Part = struct {
    file: File,
    bytes: std.ArrayList(u8) = .empty,

    fn push(p: *Part, e: *Event, left: *usize, bytes: S) Error!void {
        if (bytes.len > left.* and p.file.disk == null) {
            if (p.file.name.len == 0) return error.TooLarge;
            const t = e.temp orelse return error.TooLarge;
            p.file.disk = try t.open(e.arena);
        }
        if (p.file.disk) |disk| {
            const t = e.temp orelse return error.Internal;
            try t.write(disk, bytes);
        } else {
            left.* -= bytes.len;
            try p.bytes.appendSlice(e.arena, bytes);
            p.file.memory = p.bytes.items;
        }
        p.file.size = std.math.add(usize, p.file.size, bytes.len) catch return error.TooLarge;
    }
};
/// Reuse field and upload storage. Only MIME framing needs a separate copy.
pub const Piece = union(enum) { bytes: S, upload: usize };

pub fn replay(e: *const Event, w: *Io.Writer) Error!void {
    var buf: [16384]u8 = undefined;
    for (e.envelope.items) |piece| switch (piece) {
        .bytes => |bytes| try w.writeAll(bytes),
        .upload => |i| {
            const file = e.uploads.items[i];
            try w.writeAll(file.memory);
            var pos = file.memory.len;
            while (pos < file.size) {
                const t = e.temp orelse return error.Internal;
                const n = try file.readAt(t.io, pos, &buf);
                if (n == 0) return error.ReadFailed;
                try w.writeAll(buf[0..n]);
                pos += n;
            }
        },
    };
}
fn finish(e: *Event, in: *Input, metadata: usize) Error!void {
    const tail = in.r.allocRemaining(e.arena, .limited(@min(metadata, in.left))) catch |err| switch (err) {
        error.StreamTooLong => return error.TooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
    };
    try e.envelope.append(e.arena, .{ .bytes = tail });
}

/// Appends the fields to `fields` and the files to `e.uploads`. `reader` needs room for a boundary in its buffer.
pub fn read(e: *Event, reader: *Io.Reader, mime: S, fields: *Event.Pairs) Error!void {
    const a = e.arena;
    const boundary = try parameter(a, mime, "boundary") orelse return error.BadRequest;
    if (boundary.len == 0 or boundary.len > 70 or m.findAny(u8, boundary, "\r\n") != null) return error.BadRequest;
    const marker = try m.concat(a, u8, &.{ "\r\n--", boundary });
    const dash_boundary = marker[2..];
    var in: Input = .{ .r = reader, .left = e.limit };
    var metadata: usize = 1 << 20;
    // Lines before the first boundary are not part of the form.
    while (true) {
        const line = try in.line();
        if (line.len > metadata) return error.TooLarge;
        metadata -= line.len;
        try e.envelope.append(a, .{ .bytes = try a.dupe(u8, line) });
        const text = m.trimEnd(u8, line, " \t\r\n");
        if (m.eql(u8, text, dash_boundary)) break;
        if (m.startsWith(u8, text, dash_boundary) and m.eql(u8, text[dash_boundary.len..], "--")) return finish(e, &in, metadata);
    }
    var memory: usize = e.multipart_memory;
    var text_memory: usize = 10 << 20;
    for (0..1000) |_| {
        var part: Part = .{ .file = .{ .key = "", .name = "", .mime = "" } };
        part.file.header_start = e.envelope.items.len;
        errdefer if (e.temp) |t| part.file.close(t);
        while (true) {
            const line = try in.line();
            if (line.len > metadata) return error.TooLarge;
            metadata -= line.len;
            const h = try a.dupe(u8, line);
            try e.envelope.append(a, .{ .bytes = h });
            const text = m.trimEnd(u8, h, "\r\n");
            if (text.len == h.len) return error.BadRequest;
            if (text.len == 0) break;
            const colon = m.findScalar(u8, text, ':') orelse return error.BadRequest;
            const value = m.trim(u8, text[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(text[0..colon], "Content-Disposition")) {
                const end = m.findScalar(u8, value, ';') orelse value.len;
                if (std.ascii.eqlIgnoreCase(m.trim(u8, value[0..end], " \t"), "form-data"))
                    part.file.key = try parameter(a, value, "name") orelse "";
                part.file.name = try fileName(a, value);
            } else if (std.ascii.eqlIgnoreCase(text[0..colon], "Content-Type")) {
                part.file.mime = value;
            }
        }
        try in.until(marker, &part, e, if (part.file.name.len == 0) &text_memory else &memory);
        if (part.file.name.len != 0) {
            part.file.original_name = part.file.name;
            try e.uploads.append(a, part.file);
            part.file.disk = null;
            try e.envelope.append(a, .{ .upload = e.uploads.items.len - 1 });
        } else {
            try e.envelope.append(a, .{ .bytes = part.file.memory });
            if (part.file.key.len != 0) try fields.append(a, .{ .key = part.file.key, .value = part.file.memory });
        }
        // "--" ends the form, else the line of the boundary ends.
        const rest = try a.dupe(u8, try in.line());
        try e.envelope.append(a, .{ .bytes = marker });
        try e.envelope.append(a, .{ .bytes = rest });
        if (m.startsWith(u8, rest, "--")) return finish(e, &in, metadata);
        if (m.trim(u8, rest, " \t\r\n").len != 0) return error.BadRequest;
    }
    return error.TooLarge;
}

test "BufferWithFile WriteReadClose and RereadableReadCloser" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const temp: Temp = .{ .io = std.testing.io, .dir = tmp.dir };
    var e: Event = .{ .arena = arena.allocator(), .temp = temp };
    var part: Part = .{ .file = .{ .key = "test", .name = "test", .mime = "" } };
    defer part.file.close(temp);
    var left: usize = 4;
    try part.push(&e, &left, "ab");
    try std.testing.expect(part.file.disk == null and part.file.memory.len == 2);
    try part.push(&e, &left, "c");
    try std.testing.expect(part.file.disk == null and part.file.memory.len == 3);
    try part.push(&e, &left, "de");
    try std.testing.expect(part.file.disk != null and part.file.memory.len == 3);
    var buf: [3]u8 = undefined;
    try std.testing.expect(try part.file.readAt(temp.io, 0, buf[0..0]) == 0);
    try std.testing.expect(try part.file.readAt(temp.io, 0, buf[0..2]) == 2);
    try std.testing.expectEqualStrings("ab", buf[0..2]);
    try std.testing.expect(try part.file.readAt(temp.io, 2, &buf) == 3);
    try std.testing.expectEqualStrings("cde", &buf);
    try std.testing.expect(try part.file.readAt(temp.io, 5, &buf) == 0);
    const body = "--x\r\nContent-Disposition: form-data; name=\"test\"; filename=\"test\"\r\n\r\ntest\r\n--x--\r\n";
    var input: Io.Reader = .fixed(body);
    e.input = &input;
    e.multipart_memory = 2;
    e.incoming = &.{.{ .key = "Content-Type", .value = "multipart/form-data; boundary=x" }};
    defer e.deinit();
    _ = try e.bindBody();
    try std.testing.expect(e.uploads.items[0].disk != null);
    for (0..5) |_| {
        var out: Io.Writer.Allocating = .init(e.arena);
        try e.reread(&out.writer);
        try std.testing.expectEqualStrings(body, out.written());
    }
}

test "multipart preamble, quoted parameters and a boundary split over reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "ignored\r\n--x\r\nContent-Disposition: form-data; name=\"a;b\"\r\n\r\nline\r\n--\r\nend\r\n--x\r\n" ++
        "Content-Disposition: form-data; name=\"f\"; filename=\"C:\\dir\\a;\\\"b.txt\"\r\n\r\n\r\n--x\r\n" ++
        "Content-Disposition: form-data; name=g; filename=\"x\"; filename*=utf-8''%e2%82%ac\r\n\r\n1\r\n--x--";
    // Every size of the read buffer, so that the boundary is cut at every byte.
    for (64..100) |size| {
        var fixed: Io.Reader = .fixed(body);
        var limited = fixed.limited(.unlimited, try a.alloc(u8, size));
        var e: Event = .{ .arena = a, .input = &limited.interface };
        var fields: Event.Pairs = .empty;
        read(&e, &limited.interface, "multipart/form-data; boundary=x", &fields) catch |err| {
            // A header line must fit the buffer.
            try std.testing.expect(err == error.TooLarge and size < 100);
            continue;
        };
        try std.testing.expectEqualStrings("a;b", fields.items[0].key);
        try std.testing.expectEqualStrings("line\r\n--\r\nend", fields.items[0].value);
        try std.testing.expectEqualStrings("C:\\dir\\a;\"b.txt", e.uploads.items[0].name);
        try std.testing.expectEqualStrings("\u{20ac}", e.uploads.items[1].name);
        var out: Io.Writer.Allocating = .init(a);
        try replay(&e, &out.writer);
        try std.testing.expectEqualStrings(body, out.written());
    }
    var e: Event = .{ .arena = a, .limit = 10 };
    var fixed: Io.Reader = .fixed(body);
    var fields: Event.Pairs = .empty;
    try std.testing.expectError(error.TooLarge, read(&e, &fixed, "multipart/form-data; boundary=x", &fields));
}
