// Partial port of: fmt/print.go, fmt/format.go (missing: %p, %#v, the sharp flag except for %#x %#X %#o %#b %#q, hex floats, argument indexes)
//! The data of a template and how Go's fmt prints it.
const std = @import("std");
const json = @import("../json.zig");
const decimal = @import("decimal.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;


/// The typed strings of html/template: `safe` content is not escaped again in its own context.
pub const ContentType = enum { plain, css, html, html_attr, js, js_str, url, srcset };
pub const Safe = struct { kind: ContentType, text: Bytes };
pub const Field = struct { name: Bytes, value: Value };

/// What a template works on. Nothing is owned: the data must live as long as the execution.
pub const Value = union(enum) {
    /// No value at all: an absent map key.
    missing,
    /// An explicit null.
    nil,
    bool: bool,
    int: i64,
    float: f64,
    string: Bytes,
    safe: Safe,
    array: []const json.Value,
    object: json.Object,
    /// An object built by the caller, which can hold safe strings. Its names are unique and sorted.
    map: []const Field,

    pub fn from(value: json.Value) Value {
        return switch (value) {
            .null => .nil,
            .bool => |v| .{ .bool = v },
            .integer => |v| .{ .int = v },
            .float => |v| .{ .float = v },
            .string => |v| .{ .string = v },
            .array => |v| .{ .array = v },
            .object => |v| .{ .object = v },
        };
    }

    pub fn html(s: Bytes) Value {
        return .{ .safe = .{ .kind = .html, .text = s } };
    }

    /// The text of a string, safe or not.
    pub fn text(value: Value) ?Bytes {
        return switch (value) {
            .string => |s| s,
            .safe => |s| s.text,
            else => null,
        };
    }

    pub fn isNil(value: Value) bool {
        return value == .nil or value == .missing;
    }

    pub fn isMap(value: Value) bool {
        return value == .object or value == .map;
    }

    pub fn isTrue(value: Value) bool {
        return switch (value) {
            .missing, .nil => false,
            .bool => |v| v,
            .int => |v| v != 0,
            .float => |v| v != 0,
            .string => |v| v.len > 0,
            .safe => |v| v.text.len > 0,
            .array => |v| v.len > 0,
            .object => |v| v.count() > 0,
            .map => |v| v.len > 0,
        };
    }

    pub fn len(value: Value) ?usize {
        return switch (value) {
            .string => |v| v.len,
            .safe => |v| v.text.len,
            .array => |v| v.len,
            .object => |v| v.count(),
            .map => |v| v.len,
            else => null,
        };
    }

    pub fn lookup(value: Value, key: Bytes) ?Value {
        switch (value) {
            .object => |v| return if (v.get(key)) |found| from(found) else null,
            .map => |fields| for (fields) |field| {
                if (std.mem.eql(u8, field.name, key)) return field.value;
            },
            else => {},
        }
        return null;
    }

    /// The entries of an object or map, sorted by name.
    pub fn entries(value: Value, arena: Allocator) ![]const Field {
        if (value == .map) return value.map;
        const object = value.object;
        const result = try arena.alloc(Field, object.count());
        for (object.keys(), object.values(), result) |name, item, *field| field.* = .{ .name = name, .value = from(item) };
        std.mem.sort(Field, result, {}, struct {
            fn less(_: void, a: Field, b: Field) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        return result;
    }

    /// Go's name of the type, for messages.
    pub fn typeName(value: Value) Bytes {
        return switch (value) {
            .missing, .nil => "<nil>",
            .bool => "bool",
            .int => "int",
            .float => "float64",
            .string => "string",
            .safe => |s| switch (s.kind) {
                .plain => "string",
                .css => "template.CSS",
                .html => "template.HTML",
                .html_attr => "template.HTMLAttr",
                .js => "template.JS",
                .js_str => "template.JSStr",
                .url => "template.URL",
                .srcset => "template.Srcset",
            },
            .array => "[]interface {}",
            .object, .map => "map[string]interface {}",
        };
    }
};

/// strconv.FormatFloat(f, 'g', -1, 64): the shortest digits.
pub fn writeFloat(writer: *Writer, f: f64, upper: bool) !void {
    if (std.math.isNan(f)) return writer.writeAll("NaN");
    if (std.math.isInf(f)) return writer.writeAll(if (f > 0) "+Inf" else "-Inf");
    var buf: [64]u8 = undefined;
    // The shortest scientific form of a float64 has at most 24 bytes, with an "e" and a small exponent,
    // so neither of the next two can fail.
    const scientific = std.fmt.bufPrint(&buf, "{e}", .{f}) catch unreachable;
    const mark = std.mem.findScalar(u8, scientific, 'e').?;
    const exponent = std.fmt.parseInt(i32, scientific[mark + 1 ..], 10) catch unreachable;
    if (exponent < -4 or exponent >= 6) {
        try writer.writeAll(scientific[0..mark]);
        try writer.print("{c}{c}{d:0>2}", .{ @as(u8, if (upper) 'E' else 'e'), @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
    } else try writer.print("{d}", .{f});
}

/// fmt's %v.
pub fn write(arena: Allocator, writer: *Writer, value: Value) !void {
    try writeAt(arena, writer, value, 0);
}

/// Arrays and objects inside one another that are printed; what is deeper is an error.
pub const max_print_depth = 500;

fn writeAt(arena: Allocator, writer: *Writer, value: Value, depth: usize) !void {
    if (depth > max_print_depth) return error.TooDeep;
    switch (value) {
        .missing, .nil => try writer.writeAll("<nil>"),
        .bool => |v| try writer.writeAll(if (v) "true" else "false"),
        .int => |v| try writer.print("{d}", .{v}),
        .float => |v| try writeFloat(writer, v, false),
        .string => |v| try writer.writeAll(v),
        .safe => |v| try writer.writeAll(v.text),
        .array => |items| {
            try writer.writeByte('[');
            for (items, 0..) |item, i| {
                if (i > 0) try writer.writeByte(' ');
                try writeAt(arena, writer, .from(item), depth + 1);
            }
            try writer.writeByte(']');
        },
        .object, .map => {
            try writer.writeAll("map[");
            for (try value.entries(arena), 0..) |field, i| {
                if (i > 0) try writer.writeByte(' ');
                try writer.writeAll(field.name);
                try writer.writeByte(':');
                try writeAt(arena, writer, field.value, depth + 1);
            }
            try writer.writeByte(']');
        },
    }
}

/// fmt.Sprint: a space goes between two operands when neither is a string.
pub fn sprint(arena: Allocator, args: []const Value) !Bytes {
    var out: Writer.Allocating = .init(arena);
    var previous_string = false;
    for (args, 0..) |arg, i| {
        const is_string = arg == .string or arg == .safe;
        if (i > 0 and !is_string and !previous_string) try out.writer.writeByte(' ');
        try write(arena, &out.writer, arg);
        previous_string = is_string;
    }
    return out.written();
}

pub fn sprintln(arena: Allocator, args: []const Value) !Bytes {
    var out: Writer.Allocating = .init(arena);
    for (args, 0..) |arg, i| {
        if (i > 0) try out.writer.writeByte(' ');
        try write(arena, &out.writer, arg);
    }
    try out.writer.writeByte('\n');
    return out.written();
}

fn printable(code: u21) bool {
    return switch (code) {
        0...0x1f, 0x7f...0xa0, 0xad, 0x1680, 0x180e, 0x2000...0x200f, 0x2028...0x202f, 0x205f...0x206f, 0x3000, 0xd800...0xf8ff, 0xfeff, 0xfff0...0xfffb, 0xfffe, 0xffff => false,
        else => code <= 0x10ffff,
    };
}

fn quoteRune(writer: *Writer, code: u21, mark: u8) !void {
    // `mark` is an ASCII quote, so the cast fits. Callers give decoded or checked runes, which encode.
    if (code == mark or code == '\\') return writer.print("\\{c}", .{@as(u8, @intCast(code))});
    if (printable(code)) {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(code, &buf) catch unreachable;
        return writer.writeAll(buf[0..n]);
    }
    switch (code) {
        7 => try writer.writeAll("\\a"),
        8 => try writer.writeAll("\\b"),
        12 => try writer.writeAll("\\f"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        11 => try writer.writeAll("\\v"),
        else => if (code < ' ' or code == 0x7f)
            try writer.print("\\x{x:0>2}", .{code})
        else if (code < 0x10000)
            try writer.print("\\u{x:0>4}", .{code})
        else
            try writer.print("\\U{x:0>8}", .{code}),
    }
}

/// Reads one rune; a broken byte gives U+FFFD with the width 1, as in Go.
pub fn decode(source: Bytes) struct { code: u21, width: usize } {
    const width = std.unicode.utf8ByteSequenceLength(source[0]) catch return .{ .code = 0xfffd, .width = 1 };
    if (width > source.len) return .{ .code = 0xfffd, .width = 1 };
    const code = std.unicode.utf8Decode(source[0..width]) catch return .{ .code = 0xfffd, .width = 1 };
    return .{ .code = code, .width = width };
}

fn canBackquote(source: Bytes) bool {
    for (source) |byte| if (byte == '`' or byte == 0x7f or (byte < ' ' and byte != '\t')) return false;
    return std.unicode.utf8ValidateSlice(source);
}

/// strconv.Quote.
pub fn quote(writer: *Writer, source: Bytes) !void {
    try writer.writeByte('"');
    var i: usize = 0;
    while (i < source.len) {
        const rune = decode(source[i..]);
        if (rune.width == 1 and source[i] >= 0x80) {
            try writer.print("\\x{x:0>2}", .{source[i]});
        } else try quoteRune(writer, rune.code, '"');
        i += rune.width;
    }
    try writer.writeByte('"');
}

const Spec = struct {
    minus: bool = false,
    plus: bool = false,
    space: bool = false,
    zero: bool = false,
    sharp: bool = false,
    width: ?usize = null,
    precision: ?usize = null,
    verb: u8 = 0,
};

fn runeCount(source: Bytes) usize {
    var n: usize = 0;
    for (source) |byte| {
        if (byte & 0xc0 != 0x80) n += 1;
    }
    return n;
}

fn pad(writer: *Writer, spec: Spec, content: Bytes, number: bool) !void {
    const width = spec.width orelse 0;
    const have = runeCount(content);
    if (have >= width) return writer.writeAll(content);
    const fill = width - have;
    if (spec.minus) {
        try writer.writeAll(content);
        return writer.splatByteAll(' ', fill);
    }
    if (!spec.zero) {
        try writer.splatByteAll(' ', fill);
        return writer.writeAll(content);
    }
    const sign: usize = if (number and content.len > 0 and (content[0] == '-' or content[0] == '+' or content[0] == ' ')) 1 else 0;
    try writer.writeAll(content[0..sign]);
    try writer.splatByteAll('0', fill);
    try writer.writeAll(content[sign..]);
}

fn signOf(spec: Spec, negative: bool) Bytes {
    return if (negative) "-" else if (spec.plus) "+" else if (spec.space) " " else "";
}

fn badVerb(arena: Allocator, writer: *Writer, verb: u8, value: Value) !void {
    try writer.print("%!{c}(", .{verb});
    if (!value.isNil()) try writer.print("{s}=", .{value.typeName()});
    try write(arena, writer, value);
    try writer.writeByte(')');
}

fn formatInt(arena: Allocator, writer: *Writer, spec: Spec, value: Value) !void {
    const v = value.int;
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    switch (spec.verb) {
        'c', 'q' => {
            const code: u21 = if (v >= 0 and v <= 0x10ffff and !(v >= 0xd800 and v <= 0xdfff)) @intCast(v) else 0xfffd;
            // `code` was just limited to valid runes, so it encodes into 4 bytes.
            var buf: [4]u8 = undefined;
            if (spec.verb == 'q') {
                try w.writeByte('\'');
                try quoteRune(w, code, '\'');
                try w.writeByte('\'');
            } else try w.writeAll(buf[0 .. std.unicode.utf8Encode(code, &buf) catch unreachable]);
            return pad(writer, spec, out.written(), false);
        },
        'U' => {
            try w.print("U+{X:0>4}", .{@as(u64, @bitCast(v))});
            return pad(writer, spec, out.written(), false);
        },
        else => {},
    }
    var buf: [128]u8 = undefined;
    const base: u8 = switch (spec.verb) {
        'd', 'v' => 10,
        'x', 'X' => 16,
        'o', 'O' => 8,
        'b' => 2,
        else => return badVerb(arena, writer, spec.verb, value),
    };
    const digits = buf[0..std.fmt.printInt(&buf, @abs(v), base, if (spec.verb == 'X') .upper else .lower, .{})];
    try w.writeAll(signOf(spec, v < 0));
    if (spec.verb == 'O') try w.writeAll("0o");
    if (spec.sharp) try w.writeAll(switch (spec.verb) {
        'x' => "0x",
        'X' => "0X",
        'b' => "0b",
        else => if (digits[0] == '0') "" else "0",
    });
    if (spec.precision) |p| {
        if (p > 1000) return error.BadFormat;
        if (digits.len < p) try w.splatByteAll('0', p - digits.len);
    }
    if (!(spec.precision == 0 and v == 0)) try w.writeAll(digits);
    var padded = spec;
    if (spec.precision != null) padded.zero = false;
    try pad(writer, padded, out.written(), true);
}

fn formatFloat(arena: Allocator, writer: *Writer, spec: Spec, value: Value) !void {
    const f = value.float;
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    const verb: u8 = switch (spec.verb) {
        'v' => 'g',
        'F' => 'f',
        'f', 'e', 'E', 'g', 'G' => spec.verb,
        else => return badVerb(arena, writer, spec.verb, value),
    };
    const negative = std.math.signbit(f) and !std.math.isNan(f);
    const magnitude = @abs(f);
    try w.writeAll(signOf(spec, negative));
    const precision: ?usize = spec.precision orelse if (verb == 'f' or verb == 'e' or verb == 'E') 6 else null;
    if (std.math.isNan(f) or std.math.isInf(f)) {
        if (std.math.isNan(f)) try w.writeAll("NaN") else {
            if (!negative and !spec.plus and !spec.space) try w.writeByte('+');
            try w.writeAll("Inf");
        }
    } else if (precision) |p| {
        if (p > 1000) return error.BadFormat;
        try decimal.write(w, magnitude, verb, p);
    } else try writeFloat(w, magnitude, verb == 'G');
    try pad(writer, spec, out.written(), true);
}

fn formatOne(arena: Allocator, writer: *Writer, spec: Spec, value: Value, depth: usize) !void {
    if (depth > max_print_depth) return error.TooDeep;
    if (spec.verb == 'T') return pad(writer, spec, value.typeName(), false);
    switch (value) {
        .missing, .nil => if (spec.verb == 'v') return pad(writer, spec, "<nil>", false) else return badVerb(arena, writer, spec.verb, value),
        .bool => |v| switch (spec.verb) {
            'v', 't' => return pad(writer, spec, if (v) "true" else "false", false),
            else => return badVerb(arena, writer, spec.verb, value),
        },
        .int => return formatInt(arena, writer, spec, value),
        .float => return formatFloat(arena, writer, spec, value),
        .string, .safe => {
            // This branch is for strings, which have a text.
            var source = value.text().?;
            var out: Writer.Allocating = .init(arena);
            switch (spec.verb) {
                'v', 's', 'q' => {
                    if (spec.precision) |p| {
                        var end: usize = 0;
                        var n: usize = 0;
                        while (end < source.len and n < p) : (n += 1) end += decode(source[end..]).width;
                        source = source[0..end];
                    }
                    if (spec.verb != 'q') return pad(writer, spec, source, false);
                    if (spec.sharp and canBackquote(source)) try out.writer.print("`{s}`", .{source}) else try quote(&out.writer, source);
                },
                'x', 'X' => {
                    if (spec.precision) |p| source = source[0..@min(p, source.len)];
                    if (spec.sharp and source.len > 0 and !spec.space) try out.writer.writeAll(if (spec.verb == 'x') "0x" else "0X");
                    for (source, 0..) |byte, i| {
                        if (spec.sharp and spec.space and i > 0) try out.writer.writeByte(' ');
                        if (spec.sharp and spec.space) try out.writer.writeAll(if (spec.verb == 'x') "0x" else "0X");
                        if (spec.space and !spec.sharp and i > 0) try out.writer.writeByte(' ');
                        if (spec.verb == 'x') try out.writer.print("{x:0>2}", .{byte}) else try out.writer.print("{X:0>2}", .{byte});
                    }
                },
                else => return badVerb(arena, writer, spec.verb, value),
            }
            return pad(writer, spec, out.written(), false);
        },
        .array => |items| {
            try writer.writeByte('[');
            for (items, 0..) |item, i| {
                if (i > 0) try writer.writeByte(' ');
                try formatOne(arena, writer, spec, .from(item), depth + 1);
            }
            try writer.writeByte(']');
        },
        .object, .map => {
            try writer.writeAll("map[");
            for (try value.entries(arena), 0..) |field, i| {
                if (i > 0) try writer.writeByte(' ');
                try formatOne(arena, writer, spec, .{ .string = field.name }, depth + 1);
                try writer.writeByte(':');
                try formatOne(arena, writer, spec, field.value, depth + 1);
            }
            try writer.writeByte(']');
        },
    }
}

fn digitsAt(format: Bytes, i: *usize) !?usize {
    var result: ?usize = null;
    while (i.* < format.len and std.ascii.isDigit(format[i.*])) : (i.* += 1) {
        result = (result orelse 0) * 10 + format[i.*] - '0';
        if (result.? > 1_000_000) return error.BadFormat;
    }
    return result;
}

/// fmt.Sprintf.
pub fn sprintf(arena: Allocator, format: Bytes, args: []const Value) !Bytes {
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    var next: usize = 0;
    var i: usize = 0;
    while (i < format.len) {
        if (format[i] != '%') {
            try w.writeByte(format[i]);
            i += 1;
            continue;
        }
        i += 1;
        var spec: Spec = .{};
        while (i < format.len) : (i += 1) switch (format[i]) {
            '-' => spec.minus = true,
            '+' => spec.plus = true,
            ' ' => spec.space = true,
            '0' => spec.zero = true,
            '#' => spec.sharp = true,
            else => break,
        };
        inline for (.{ "width", "precision" }) |part| {
            const is_precision = comptime std.mem.eql(u8, part, "precision");
            const present = !is_precision or (i < format.len and format[i] == '.');
            if (present) {
                if (is_precision) i += 1;
                if (i < format.len and format[i] == '*') {
                    i += 1;
                    const arg: ?Value = if (next < args.len) args[next] else null;
                    next += 1;
                    if (arg != null and arg.? == .int and @abs(arg.?.int) <= 1_000_000) {
                        if (arg.?.int < 0) {
                            if (!is_precision) {
                                spec.minus = true;
                                spec.width = @abs(arg.?.int);
                            }
                        } else @field(spec, part) = @intCast(arg.?.int); // At most 1,000,000.
                    } else try w.writeAll(if (is_precision) "%!(BADPREC)" else "%!(BADWIDTH)");
                } else {
                    const value = try digitsAt(format, &i);
                    @field(spec, part) = if (is_precision) value orelse 0 else value;
                }
            }
        }
        if (i >= format.len) {
            try w.writeAll("%!(NOVERB)");
            break;
        }
        if (format[i] == '[') return error.UnsupportedFormat;
        const rune = decode(format[i..]);
        const verb_text = format[i .. i + rune.width];
        i += rune.width;
        if (rune.code == '%') {
            try w.writeByte('%');
            continue;
        }
        spec.verb = if (rune.code < 0x80) @intCast(rune.code) else '?';
        if (next >= args.len) {
            try w.print("%!{s}(MISSING)", .{verb_text});
            continue;
        }
        const arg = args[next];
        next += 1;
        if (spec.verb == 'p') return error.UnsupportedFormat;
        if (spec.sharp) switch (spec.verb) {
            'x', 'X', 'o', 'b' => if (arg != .int and arg != .string and arg != .safe) return error.UnsupportedFormat,
            'q' => if (arg != .string and arg != .safe) return error.UnsupportedFormat,
            else => return error.UnsupportedFormat,
        };
        try formatOne(arena, w, spec, arg, 0);
    }
    if (next < args.len) {
        try w.writeAll("%!(EXTRA ");
        for (args[next..], 0..) |arg, n| {
            if (n > 0) try w.writeAll(", ");
            if (!arg.isNil()) try w.print("{s}=", .{arg.typeName()});
            try write(arena, w, arg);
        }
        try w.writeByte(')');
    }
    return out.written();
}

test "sprintf like Go" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items: []const json.Value = &.{ .{ .integer = 1 }, .{ .integer = 2 } };
    const cases = [_]struct { Bytes, []const Value, Bytes }{
        .{ "%d", &.{.{ .int = -5 }}, "-5" },
        .{ "%5d|%-5d|%05d|%+d", &.{ .{ .int = 42 }, .{ .int = 42 }, .{ .int = -42 }, .{ .int = 42 } }, "   42|42   |-0042|+42" },
        .{ "%x %X %o %b", &.{ .{ .int = 255 }, .{ .int = 255 }, .{ .int = 8 }, .{ .int = 5 } }, "ff FF 10 101" },
        .{ "%c%c %q %U", &.{ .{ .int = 'h' }, .{ .int = 0xe9 }, .{ .int = 'x' }, .{ .int = 0x1f600 } }, "h\u{e9} 'x' U+1F600" },
        .{ "%.2f|%8.3f|%.2f", &.{ .{ .float = 2.675 }, .{ .float = -3.14159 }, .{ .float = 1e6 } }, "2.67|  -3.142|1000000.00" },
        .{ "%g %v %v %v %v", &.{ .{ .float = 3.5 }, .{ .float = 1000000 }, .{ .float = 1234.5 }, .{ .float = 1e-7 }, .{ .float = 100 } }, "3.5 1e+06 1234.5 1e-07 100" },
        .{ "%e %.3g", &.{ .{ .float = 1234.5678 }, .{ .float = 1234.5678 } }, "1.234568e+03 1.23e+03" },
        .{ "%s|%6s|%-6s|%.2s|", &.{ .{ .string = "abc" }, .{ .string = "h\u{e9}" }, .{ .string = "ab" }, .{ .string = "abc" } }, "abc|    h\u{e9}|ab    |ab|" },
        .{ "%q %x", &.{ .{ .string = "a\"\n\x01\u{2028}\u{e9}" }, .{ .string = "hi" } }, "\"a\\\"\\n\\x01\\u2028\u{e9}\" 6869" },
        .{ "%t %v %v", &.{ .{ .bool = true }, .nil, .{ .array = items } }, "true <nil> [1 2]" },
        .{ "%d %s %!", &.{ .{ .string = "hi" }, .{ .int = 1 } }, "%!d(string=hi) %!s(int=1) %!!(MISSING)" },
        .{ "%d", &.{}, "%!d(MISSING)" },
        .{ "a%", &.{}, "a%!(NOVERB)" },
        .{ "%%", &.{.{ .int = 1 }}, "%%!(EXTRA int=1)" },
        .{ "%*d|%-*d|", &.{ .{ .int = 4 }, .{ .int = 7 }, .{ .int = 4 }, .{ .int = 7 } }, "   7|7   |" },
        .{ "%T %T %T", &.{ .{ .int = 1 }, Value.html("x"), .{ .float = 1 } }, "int template.HTML float64" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[2], try sprintf(a, case[0], case[1]));
    try std.testing.expectError(error.UnsupportedFormat, sprintf(a, "%#v", &.{.{ .int = 1 }}));
    try std.testing.expectEqualStrings("0xff 017 0b1 `a` 0x6869 \"`\"", try sprintf(a, "%#x %#o %#b %#q %#x %#q", &.{ .{ .int = 255 }, .{ .int = 15 }, .{ .int = 1 }, .{ .string = "a" }, .{ .string = "hi" }, .{ .string = "`" } }));
    try std.testing.expectError(error.UnsupportedFormat, sprintf(a, "%[1]d", &.{.{ .int = 1 }}));
    try std.testing.expectEqualStrings("1 2a3 4", try sprint(a, &.{ .{ .int = 1 }, .{ .int = 2 }, .{ .string = "a" }, .{ .int = 3 }, .{ .int = 4 } }));
}
