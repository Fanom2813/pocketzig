// Partial port of: encoding/xml of Go (missing: all but what the responses of S3 need: elements and their text, without attributes and namespaces)
//! A pull reader over a whole document that was read into memory with a limit.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Error = error{ XmlSyntax, XmlEnd, OutOfMemory };

/// How deep elements may be: the responses of S3 have four.
const max_depth = 32;

pub const Reader = struct {
    arena: Allocator,
    rest: Bytes,
    depth: usize = 0,
    /// Set after "<a/>": the next event closes it.
    closed: bool = false,

    /// The name of the root element. XmlEnd when there is none.
    pub fn root(reader: *Reader) Error!Bytes {
        while (true) switch (try reader.next()) {
            .start => |name| return name,
            .text => {},
            .end => return error.XmlSyntax,
        };
    }

    /// The next child of the current element, or null when that element ends.
    pub fn child(reader: *Reader) Error!?Bytes {
        while (true) switch (try reader.next()) {
            .start => |name| return name,
            .text => {},
            .end => return null,
        };
    }

    /// The text of the current element up to its end; what its children hold is left out.
    pub fn text(reader: *Reader) Error!Bytes {
        var result: Bytes = "";
        while (true) switch (try reader.next()) {
            .start => try reader.skip(),
            .text => |part| result = if (result.len == 0) part else try std.mem.concat(reader.arena, u8, &.{ result, part }),
            .end => return result,
        };
    }

    /// Past the end of the current element.
    pub fn skip(reader: *Reader) Error!void {
        const level = reader.depth - 1;
        while (reader.depth > level) _ = try reader.next();
    }

    const Event = union(enum) { start: Bytes, text: Bytes, end };

    fn next(reader: *Reader) Error!Event {
        if (reader.closed) {
            reader.closed = false;
            reader.depth -= 1;
            return .end;
        }
        while (true) {
            if (reader.rest.len == 0) return if (reader.depth == 0) error.XmlEnd else error.XmlSyntax;
            if (reader.rest[0] != '<') {
                const end = std.mem.findScalar(u8, reader.rest, '<') orelse reader.rest.len;
                const raw = reader.rest[0..end];
                reader.rest = reader.rest[end..];
                if (reader.depth == 0) continue;
                return .{ .text = try decode(reader.arena, raw) };
            }
            if (reader.skipPast("<!--", "-->") catch return error.XmlSyntax) continue;
            if (reader.skipPast("<?", "?>") catch return error.XmlSyntax) continue;
            if (std.mem.startsWith(u8, reader.rest, "<![CDATA[")) {
                const end = std.mem.find(u8, reader.rest, "]]>") orelse return error.XmlSyntax;
                const raw = reader.rest[9..end];
                reader.rest = reader.rest[end + 3 ..];
                return .{ .text = raw };
            }
            if (reader.skipPast("<!", ">") catch return error.XmlSyntax) continue;
            return reader.tag();
        }
    }

    fn skipPast(reader: *Reader, open: Bytes, close: Bytes) !bool {
        if (!std.mem.startsWith(u8, reader.rest, open)) return false;
        const end = std.mem.findPos(u8, reader.rest, open.len, close) orelse return error.XmlSyntax;
        reader.rest = reader.rest[end + close.len ..];
        return true;
    }

    fn tag(reader: *Reader) Error!Event {
        var i: usize = 1;
        var quote: u8 = 0;
        while (i < reader.rest.len) : (i += 1) {
            const c = reader.rest[i];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '>') break;
        } else return error.XmlSyntax;
        var inside = reader.rest[1..i];
        reader.rest = reader.rest[i + 1 ..];
        const ending = std.mem.startsWith(u8, inside, "/");
        if (ending) inside = inside[1..];
        const empty = !ending and std.mem.endsWith(u8, inside, "/");
        if (empty) inside = inside[0 .. inside.len - 1];
        var name = inside[0 .. std.mem.findAny(u8, inside, " \t\r\n") orelse inside.len];
        if (std.mem.findScalarLast(u8, name, ':')) |colon| name = name[colon + 1 ..];
        if (name.len == 0) return error.XmlSyntax;
        if (ending) {
            if (reader.depth == 0) return error.XmlSyntax;
            reader.depth -= 1;
            return .end;
        }
        if (reader.depth == max_depth) return error.XmlSyntax;
        reader.depth += 1;
        reader.closed = empty;
        return .{ .start = name };
    }
};

/// The entities read back and "\r\n" as "\n".
fn decode(arena: Allocator, raw: Bytes) Error!Bytes {
    if (std.mem.findAny(u8, raw, "&\r") == null) return raw;
    var out: std.ArrayList(u8) = try .initCapacity(arena, raw.len);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        // Nothing here is longer than what it stands for.
        if (raw[i] == '\r') {
            if (i + 1 < raw.len and raw[i + 1] == '\n') continue;
            out.appendAssumeCapacity('\n');
        } else if (raw[i] == '&') {
            const end = std.mem.findScalarPos(u8, raw, i, ';') orelse return error.XmlSyntax;
            const name = raw[i + 1 .. end];
            if (std.mem.startsWith(u8, name, "#")) {
                const hex = std.mem.startsWith(u8, name, "#x");
                const number = std.fmt.parseInt(u21, name[if (hex) 2 else 1..], if (hex) 16 else 10) catch return error.XmlSyntax;
                var encoded: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(number, &encoded) catch return error.XmlSyntax;
                out.appendSliceAssumeCapacity(encoded[0..len]);
            } else {
                const names = [_]Bytes{ "amp", "lt", "gt", "quot", "apos" };
                const found = for (names, "&<>\"'") |entity, c| {
                    if (std.mem.eql(u8, entity, name)) break c;
                } else return error.XmlSyntax;
                out.appendAssumeCapacity(found);
            }
            i = end;
        } else out.appendAssumeCapacity(raw[i]);
    }
    return out.items;
}

/// xml.EscapeText, for the one document that is sent.
pub fn escape(out: *std.ArrayList(u8), arena: Allocator, value: Bytes) !void {
    for (value) |c| switch (c) {
        '"' => try out.appendSlice(arena, "&#34;"),
        '\'' => try out.appendSlice(arena, "&#39;"),
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '\t' => try out.appendSlice(arena, "&#x9;"),
        '\n' => try out.appendSlice(arena, "&#xA;"),
        '\r' => try out.appendSlice(arena, "&#xD;"),
        else => try out.append(arena, c),
    };
}

const testing = std.testing;

test "elements, entities and broken documents" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reader: Reader = .{ .arena = a, .rest = "\n <?xml version=\"1.0\"?><!-- c --><a:R x='>'>\n<K>a&amp;b&#34;&#x41;\r\n</K><E/><![CDATA[<]]></a:R>" };
    try testing.expectEqualStrings("R", try reader.root());
    try testing.expectEqualStrings("K", (try reader.child()).?);
    try testing.expectEqualStrings("a&b\"A\n", try reader.text());
    try testing.expectEqualStrings("E", (try reader.child()).?);
    try testing.expectEqualStrings("", try reader.text());
    try testing.expectEqual(null, try reader.child());

    for ([_]Bytes{ "<a><b></b>", "<a>&nope;</a>", "<a", "</a>" }) |broken| {
        var bad: Reader = .{ .arena = a, .rest = broken };
        const failed = if (bad.root()) |_| bad.text() else |err| @as(Error!Bytes, err);
        try testing.expectError(error.XmlSyntax, failed);
    }
    var empty: Reader = .{ .arena = a, .rest = "test" };
    try testing.expectError(error.XmlEnd, empty.root());
}
