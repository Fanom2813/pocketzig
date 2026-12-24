// Ported from: core/field_json.go
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const json = @import("../../tools/json.zig");
const is = @import("../../tools/validation/is.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const default_max_size: i64 = 1 << 20;

pub const Json = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    /// Bytes; 0 means 1 MB.
    max_size: i64 = 0,
    /// The value must not be null, "", [] or {}.
    required: bool = false,

    pub fn columnType(_: *const Json) Bytes {
        return "JSON DEFAULT NULL";
    }

    /// Texts are taken as JSON when they look like it, so that form values and JSON bodies give the same.
    pub fn prepareValue(_: *const Json, arena: Allocator, raw: Value) !Value {
        switch (raw) {
            .null => return .{ .json = "" },
            .json => return raw,
            .text => |text| {
                if (text.len > 0) {
                    if (std.mem.eql(u8, text, "null") or std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "false")) {
                        return .{ .json = text };
                    }
                    const looks = std.ascii.isDigit(text[0]) or std.mem.findScalar(u8, "-\"[{", text[0]) != null;
                    if (looks and try is.json(arena, text)) return .{ .json = text };
                }
                return .{ .json = try quote(arena, text) };
            },
            else => {
                var out: Writer.Allocating = .init(arena);
                try raw.write(arena, &out.writer);
                return .{ .json = out.written() };
            },
        }
    }

    pub fn maxBodySize(f: *const Json) i64 {
        return if (f.max_size <= 0) default_max_size else f.max_size;
    }

    pub fn validateValue(f: *const Json, _: App, record: *Record) !?validation.Error {
        const value = record.getRaw(f.name);
        if (value != .json) return fields.unsupported_value;
        const raw = value.json;
        const max_size = f.maxBodySize();
        if (raw.len > max_size) {
            return try validation.newError("validation_json_size_limit", "The maximum allowed JSON size is {{.maxSize}} bytes")
                .withParam(record.arena, .{ .name = "maxSize", .value = .{ .integer = max_size } });
        }
        if (raw.len > 0) {
            const invalid = validation.newError("validation_invalid_json", "Must be a valid json value");
            if (!try is.json(record.arena, raw)) return invalid;
            // encoding/json/v2 also refuses duplicated names.
            _ = json.parse(record.arena, raw, .{ .allow_duplicate_names = false }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return invalid,
            };
        }
        if (f.required) {
            const trimmed = std.mem.trim(u8, if (raw.len == 0) "null" else raw, " \t\r\n");
            for ([_]Bytes{ "null", "\"\"", "[]", "{}", "" }) |empty| {
                if (std.mem.eql(u8, trimmed, empty)) return validation.err_required;
            }
        }
        return null;
    }

    pub fn validateSettings(f: *const Json, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        try errors.field(arena, "maxSize", try validation.threshold(arena, f.max_size, .min, 0) orelse
            try validation.threshold(arena, f.max_size, .max, fields.max_safe_json_int));
    }
};

/// `strconv.Quote`. Which runes above ASCII are printable is approximated by the usual blank and control ranges.
fn quote(arena: Allocator, text: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    var i: usize = 0;
    while (i < text.len) {
        const byte = text[i];
        var width: usize = std.unicode.utf8ByteSequenceLength(byte) catch 0;
        var rune: u21 = byte;
        if (width > 1) {
            if (width <= text.len - i) {
                rune = std.unicode.utf8Decode(text[i..][0..width]) catch blk: {
                    width = 0;
                    break :blk byte;
                };
            } else width = 0;
        }
        if (width == 0) {
            try out.print(arena, "\\x{x:0>2}", .{byte});
            i += 1;
            continue;
        }
        switch (rune) {
            '"', '\\' => try out.appendSlice(arena, &.{ '\\', byte }),
            7 => try out.appendSlice(arena, "\\a"),
            8 => try out.appendSlice(arena, "\\b"),
            12 => try out.appendSlice(arena, "\\f"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            11 => try out.appendSlice(arena, "\\v"),
            0...6, 14...31, 127 => try out.print(arena, "\\x{x:0>2}", .{byte}),
            0x80...0xa0, 0xad, 0x2000...0x200f, 0x2028...0x202f, 0x205f...0x2064, 0x3000, 0xe000...0xf8ff, 0xfeff, 0xfff9...0xfffb => try out.print(arena, "\\u{x:0>4}", .{rune}),
            else => try out.appendSlice(arena, text[i..][0..width]),
        }
        i += width;
    }
    try out.append(arena, '"');
    return out.items;
}
