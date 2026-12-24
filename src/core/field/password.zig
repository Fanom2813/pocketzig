// Ported from: core/field_password.go
//! The getters are `Record.get`, the driver value is in core/field.zig.
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const bcrypt = @import("../../tools/security/bcrypt.zig");
const text = @import("text.zig");
const Value = @import("../value.zig").Value;
const Secret = @import("../value.zig").Password;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const default_cost = 10;

pub const Password = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    pattern: Bytes = "",
    min: i64 = 0,
    /// 0 means 71.
    max: i64 = 0,
    /// bcrypt cost; 0 means the default.
    cost: i64 = 0,
    required: bool = false,

    pub fn columnType(_: *const Password) Bytes {
        return "TEXT DEFAULT '' NOT NULL";
    }

    /// The raw value is the stored hash.
    pub fn prepareValue(_: *const Password, arena: Allocator, raw: Value) !Value {
        const secret = try arena.create(Secret);
        secret.* = .{ .hash = try raw.toString(arena) };
        return .{ .password = secret };
    }

    /// Hashes the plain password. This is slow: keep it off the event loop.
    pub fn set(f: *const Password, record: *Record, raw: Value) !void {
        const secret = try record.arena.create(Secret);
        secret.* = .{ .plain = try raw.toString(record.arena) };
        if (secret.plain.len > 0) {
            // Go's bcrypt takes a cost below 4 as the default and refuses one above 31.
            const cost = if (f.cost < 4) default_cost else f.cost;
            if (cost > 31) {
                secret.last_error = error.InvalidCost;
            } else if (bcrypt.hash(record.io, secret.plain, std.math.cast(u6, cost) orelse default_cost)) |hash| {
                secret.hash = try record.arena.dupe(u8, &hash);
            } else |err| secret.last_error = err;
        }
        try record.setRaw(f.name, .{ .password = secret });
    }

    /// The plain password is dropped after a successful save.
    pub fn interceptBefore(f: *const Password, record: *Record, action: fields.Action) !void {
        if (action != .after_create and action != .after_update) return;
        const value = record.getRaw(f.name);
        if (value == .password) value.password.plain = "";
    }

    pub fn validateValue(f: *const Password, _: App, record: *Record) !?validation.Error {
        const raw = record.getRaw(f.name);
        if (raw != .password) return fields.unsupported_value;
        const secret = raw.password;
        // Go puts bcrypt's error here, which an answer shows like this.
        if (secret.last_error != null) return validation.newError("validation_invalid_value", "Invalid value.");
        if (f.required and secret.hash.len == 0) return validation.err_required;
        if (secret.plain.len == 0) return null;

        const length = std.math.cast(i64, text.runeCount(secret.plain)) orelse std.math.maxInt(i64);
        if (length < f.min) {
            return validation.newError("validation_min_text_constraint", try record.arena.print("Must be at least {d} character(s)", .{f.min}));
        }
        const max = if (f.max <= 0) 71 else f.max;
        if (length > max) {
            return validation.newError("validation_max_text_constraint", try record.arena.print("Must be less than {d} character(s)", .{max}));
        }
        if (f.pattern.len > 0 and !try text.matches(record.arena, f.pattern, secret.plain)) {
            return validation.newError("validation_invalid_format", "Invalid value format");
        }
        return null;
    }

    pub fn validateSettings(f: *const Password, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        try errors.field(arena, "min", try validation.threshold(arena, f.min, .min, 1) orelse
            try validation.threshold(arena, f.min, .max, 71));
        try errors.field(arena, "max", try validation.threshold(arena, f.max, .min, f.min) orelse
            try validation.threshold(arena, f.max, .max, 71));
        try errors.field(arena, "cost", try validation.threshold(arena, f.cost, .min, 4) orelse
            try validation.threshold(arena, f.cost, .max, 31));
        try errors.field(arena, "pattern", try text.checkRegex(arena, f.pattern));
    }
};
