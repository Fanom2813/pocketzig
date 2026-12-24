// Ported from: core/field_autodate.go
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

const last_known_prefix = fields.internal_prefix ++ "_last_autodate_";

pub const Autodate = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    on_create: bool = false,
    on_update: bool = false,

    pub fn columnType(_: *const Autodate) Bytes {
        return "TEXT DEFAULT '' NOT NULL";
    }

    pub fn prepareValue(_: *const Autodate, arena: Allocator, raw: Value) !Value {
        return .{ .date = try raw.toDateTime(arena) };
    }

    pub fn validateValue(_: *const Autodate, _: App, _: *Record) !?validation.Error {
        return null;
    }

    pub fn validateSettings(f: *const Autodate, arena: Allocator, app: App, collection: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, null);
        var old_on_create = f.on_create;
        var old_on_update = f.on_update;
        const snapshot = try app.collections();
        defer snapshot.release();
        if (snapshot.find(collection.id)) |old| {
            if (old.fields.getById(f.id)) |field| if (field.* == .autodate) {
                old_on_create = field.autodate.on_create;
                old_on_update = field.autodate.on_update;
            };
        }
        const mismatch = validation.newError("validation_values_mismatch", "Values don't match.");
        const enable = validation.newError("validation_required", "either onCreate or onUpdate must be enabled");
        if (f.system and f.on_create != old_on_create) {
            try errors.field(arena, "onCreate", mismatch);
        } else if (!f.on_update and !f.on_create) try errors.field(arena, "onCreate", enable);
        if (f.system and f.on_update != old_on_update) {
            try errors.field(arena, "onUpdate", mismatch);
        } else if (!f.on_create and !f.on_update) try errors.field(arena, "onUpdate", enable);
    }

    pub fn interceptBefore(f: *const Autodate, record: *Record, action: fields.Action) !void {
        const enabled = switch (action) {
            .create_execute => f.on_create,
            .update_execute => f.on_update,
            else => false,
        };
        if (!enabled) return;
        // A date that was set by hand since the last save stays.
        if ((try record.getDateTime(f.name)).ns != (try f.lastKnown(record)).ns) return;
        const now: Value = .{ .date = .now(record.io) };
        try record.setRaw(f.name, now);
        // Set at once, so that a save that fails gets a new date again.
        try record.setRaw(try f.key(record), now);
    }

    pub fn interceptAfter(f: *const Autodate, record: *Record, action: fields.Action) !void {
        if (action != .create_execute and action != .update_execute) return;
        try record.setRaw(try f.key(record), record.getRaw(f.name));
    }

    fn key(f: *const Autodate, record: *Record) !Bytes {
        return std.mem.concat(record.arena, u8, &.{ last_known_prefix, f.name });
    }

    fn lastKnown(f: *const Autodate, record: *Record) !DateTime {
        const saved = try record.getDateTime(try f.key(record));
        if (!saved.isZero()) return saved;
        return record.originalValue(f.name).toDateTime(record.arena);
    }
};
