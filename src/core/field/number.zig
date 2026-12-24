// Ported from: core/field_number.go
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const only_int_error = validation.newError("validation_only_int_constraint", "Decimal numbers are not allowed");
const min_error = validation.newError("validation_min_number_constraint", "Must be greater or equal than {{.min}}");
const max_error = validation.newError("validation_max_number_constraint", "Must be less or equal than {{.max}}");

pub const Number = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    min: ?f64 = null,
    max: ?f64 = null,
    only_int: bool = false,
    required: bool = false,

    pub fn columnType(_: *const Number) Bytes {
        return "NUMERIC DEFAULT 0 NOT NULL";
    }

    pub fn prepareValue(_: *const Number, _: Allocator, raw: Value) !Value {
        return .{ .float = raw.toFloat() };
    }

    pub fn validateValue(f: *const Number, _: App, record: *Record) !?validation.Error {
        const raw = record.getRaw(f.name);
        if (raw != .float) return fields.unsupported_value;
        const value = raw.float;
        if (!std.math.isFinite(value)) {
            return validation.newError("validation_not_a_number", "The submitted number is not properly formatted");
        }
        if (value == 0) return if (f.required) validation.err_required else null;
        if (f.only_int and !isInt(value)) return only_int_error;
        if (f.min) |min| if (value < min) {
            return try min_error.withParam(record.arena, .{ .name = "min", .value = .{ .number = min } });
        };
        if (f.max) |max| if (value > max) {
            return try max_error.withParam(record.arena, .{ .name = "max", .value = .{ .number = max } });
        };
        return null;
    }

    pub fn validateSettings(f: *const Number, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        if (f.min) |min| if (f.only_int and !isInt(min)) try errors.field(arena, "min", only_int_error);
        const max = f.max orelse return;
        if (f.only_int and !isInt(max)) {
            try errors.field(arena, "max", only_int_error);
        } else if (f.min) |min| if (max < min) {
            try errors.field(arena, "max", try min_error.withParam(arena, .{ .name = "min", .value = .{ .number = min } }));
        };
    }
};

/// Go's `value == float64(int64(value))`, which fails outside of the range of int64.
fn isInt(value: f64) bool {
    return @trunc(value) == value and value >= -0x1p63 and value < 0x1p63;
}
