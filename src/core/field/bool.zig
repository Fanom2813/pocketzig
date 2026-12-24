// Ported from: core/field_bool.go
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Bool = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    /// The value must be true.
    required: bool = false,

    pub fn columnType(_: *const Bool) Bytes {
        return "BOOLEAN DEFAULT FALSE NOT NULL";
    }

    pub fn prepareValue(_: *const Bool, _: Allocator, raw: Value) !Value {
        return .{ .bool = raw.toBool() };
    }

    pub fn validateValue(f: *const Bool, _: App, record: *Record) !?validation.Error {
        const raw = record.getRaw(f.name);
        if (raw != .bool) return fields.unsupported_value;
        return if (f.required and !raw.bool) validation.err_required else null;
    }

    pub fn validateSettings(f: *const Bool, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
    }
};
