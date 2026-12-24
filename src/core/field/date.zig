// Ported from: core/field_date.go
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const DateTime = @import("../../tools/types/DateTime.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Date = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    min: DateTime = .{},
    max: DateTime = .{},
    required: bool = false,

    pub fn columnType(_: *const Date) Bytes {
        return "TEXT DEFAULT '' NOT NULL";
    }

    pub fn prepareValue(_: *const Date, arena: Allocator, raw: Value) !Value {
        return .{ .date = try raw.toDateTime(arena) };
    }

    pub fn validateValue(f: *const Date, _: App, record: *Record) !?validation.Error {
        const raw = record.getRaw(f.name);
        if (raw != .date) return fields.unsupported_value;
        if (raw.date.isZero()) return if (f.required) validation.err_required else null;
        // ozzo compares the times, not their text, which has milliseconds only.
        if (!f.min.isZero() and raw.date.ns < f.min.ns) return threshold(record.arena, .min, f.min);
        if (!f.max.isZero() and raw.date.ns > f.max.ns) return threshold(record.arena, .max, f.max);
        return null;
    }

    fn threshold(arena: Allocator, bound: validation.Bound, limit: DateTime) !?validation.Error {
        var buffer: [48]u8 = undefined;
        const text = try arena.dupe(u8, limit.string(&buffer));
        // Any text on the wrong side of the limit gives ozzo's error.
        return validation.timeThreshold(arena, if (bound == .min) " " else "~", bound, text);
    }

    pub fn validateSettings(f: *const Date, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        // Go's check of Max against Min has no effect: the methods of ozzo's DateRule return a changed copy
        // that the code drops. Max is always a date here, so there is nothing to report.
    }
};
