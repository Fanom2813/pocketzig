// Ported from: core/field_select.go
//! The setters with modifiers and the driver value are in core/field.zig.
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Select = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    values: []const Bytes = &.{},
    max_select: i64 = 0,
    required: bool = false,

    pub fn columnType(f: *const Select) Bytes {
        return if (f.max_select > 1) "JSON DEFAULT '[]' NOT NULL" else "TEXT DEFAULT '' NOT NULL";
    }

    /// One text, the last selected one, or the list of them without repetitions.
    pub fn prepareValue(f: *const Select, arena: Allocator, raw: Value) !Value {
        const items = try raw.toStringSlice(arena);
        if (f.max_select > 1) return .{ .list = items };
        return .{ .text = if (items.len == 0) "" else items[items.len - 1] };
    }

    pub fn validateValue(f: *const Select, _: App, record: *Record) !?validation.Error {
        const selected = try record.getRaw(f.name).toStringSlice(record.arena);
        if (selected.len == 0) return if (f.required) validation.err_required else null;
        const max_select = @max(f.max_select, 1);
        if (selected.len > max_select) {
            return try validation.newError("validation_too_many_values", "Select no more than {{.maxSelect}}")
                .withParam(record.arena, .{ .name = "maxSelect", .value = .{ .integer = max_select } });
        }
        for (selected) |value| {
            for (f.values) |allowed| {
                if (std.mem.eql(u8, value, allowed)) break;
            } else return try validation.newError("validation_invalid_value", "Invalid value {{.value}}")
                .withParam(record.arena, .{ .name = "value", .value = .{ .string = value } });
        }
        return null;
    }

    pub fn validateSettings(f: *const Select, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        try errors.field(arena, "values", validation.required(f.values.len == 0));
        const max = std.math.cast(i64, @max(f.values.len, 1)) orelse std.math.maxInt(i64);
        try errors.field(arena, "maxSelect", try validation.threshold(arena, f.max_select, .min, 0) orelse
            try validation.threshold(arena, f.max_select, .max, max));
    }
};
