// Ported from: core/field_editor.go
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Editor = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    /// Bytes; 0 means 5 MB.
    max_size: i64 = 0,
    convert_urls: bool = false,
    required: bool = false,

    pub fn columnType(_: *const Editor) Bytes {
        return "TEXT DEFAULT '' NOT NULL";
    }

    pub fn prepareValue(_: *const Editor, arena: Allocator, raw: Value) !Value {
        return .{ .text = try raw.toString(arena) };
    }

    pub fn maxBodySize(f: *const Editor) i64 {
        return if (f.max_size <= 0) 5 << 20 else f.max_size;
    }

    pub fn validateValue(f: *const Editor, _: App, record: *Record) !?validation.Error {
        const raw = record.getRaw(f.name);
        if (raw != .text) return fields.unsupported_value;
        const value = raw.text;
        if (f.required and value.len == 0) return validation.err_required;
        const max_size = f.maxBodySize();
        if (value.len > max_size) {
            return try validation.newError("validation_content_size_limit", "The maximum allowed content size is {{.maxSize}} bytes")
                .withParam(record.arena, .{ .name = "maxSize", .value = .{ .integer = max_size } });
        }
        return null;
    }

    pub fn validateSettings(f: *const Editor, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        try errors.field(arena, "maxSize", try validation.threshold(arena, f.max_size, .min, 0) orelse
            try validation.threshold(arena, f.max_size, .max, fields.max_safe_json_int));
    }
};
