// Ported from: core/field_text.go
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const Regexp = @import("../../tools/regexp/Regexp.zig");
const random = @import("../../tools/security/random_by_regex.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const lowercase_id_pattern = "^[a-z0-9]+$";

const forbidden_pk_characters = [_]Bytes{ ".", "/", "\\", "|", "\"", "'", "`", "<", ">", ":", "?", "*", "%", "$", "\x00", "\t", "\n", "\r", " " };
const reserved_pks = [_]Bytes{
    "CON",  "PRN",  "AUX",  "NUL",  "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7",
    "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
};

pub const Text = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    min: i64 = 0,
    /// 0 means 5000.
    max: i64 = 0,
    pattern: Bytes = "",
    /// Fills an empty value of a new record, and is used by "name:autogenerate".
    autogenerate_pattern: Bytes = "",
    required: bool = false,
    primary_key: bool = false,

    pub fn columnType(f: *const Text) Bytes {
        return if (f.primary_key)
            "TEXT PRIMARY KEY DEFAULT ('r'||lower(hex(randomblob(7)))) NOT NULL"
        else
            "TEXT DEFAULT '' NOT NULL";
    }

    pub fn prepareValue(_: *const Text, arena: Allocator, raw: Value) !Value {
        return .{ .text = try raw.toString(arena) };
    }

    pub fn validateValue(f: *const Text, app: App, record: *Record) !?validation.Error {
        const raw = record.getRaw(f.name);
        if (raw != .text) return fields.unsupported_value;
        const value = raw.text;
        if (f.primary_key) {
            if (!record.isNew()) {
                if (!std.mem.eql(u8, record.last_saved_pk, value)) {
                    return validation.newError("validation_pk_change", "The record primary key cannot be changed.");
                }
                // The id can not change any more, and it may come from another system.
                return null;
            } else if (!std.mem.eql(u8, f.pattern, lowercase_id_pattern) and try exists(app, record, value)) {
                return validation.newError("validation_pk_invalid", "The record primary key is invalid or already exists.");
            }
        }
        return f.validatePlainValue(record.arena, value);
    }

    /// Ids that differ only in case would collide as directory names.
    fn exists(app: App, record: *Record, value: Bytes) !bool {
        const sql = try record.arena.print("SELECT (1) FROM {s} WHERE id = ? COLLATE NOCASE LIMIT 1", .{
            try @import("../../db/table.zig").quoteName(record.arena, record.collection.name),
        });
        var reader = try app.reader();
        defer reader.release();
        const statement = reader.connection.prepare(sql) catch return true;
        defer statement.finish();
        statement.bindAll(&.{.{ .text = value }}) catch return true;
        return statement.step() catch true;
    }

    pub fn validatePlainValue(f: *const Text, arena: Allocator, value: Bytes) !?validation.Error {
        if (f.required or f.primary_key) {
            if (validation.required(value.len == 0)) |issue| return issue;
        }
        if (value.len == 0) return null;

        const length = std.math.cast(i64, runeCount(value)) orelse std.math.maxInt(i64);
        if (f.min > 0 and length < f.min) {
            return try validation.newError("validation_min_text_constraint", "Must be at least {{.min}} character(s).")
                .withParam(arena, .{ .name = "min", .value = .{ .integer = f.min } });
        }
        const max = if (f.max == 0) 5000 else f.max;
        if (max > 0 and length > max) {
            return try validation.newError("validation_max_text_constraint", "Must be no more than {{.max}} character(s).")
                .withParam(arena, .{ .name = "max", .value = .{ .integer = max } });
        }
        if (f.pattern.len > 0 and !try matches(arena, f.pattern, value)) {
            return validation.newError("validation_invalid_format", "Invalid value format.");
        }
        if (f.primary_key and !std.mem.eql(u8, f.pattern, lowercase_id_pattern)) {
            for (forbidden_pk_characters) |character| {
                if (std.mem.find(u8, value, character) != null) {
                    return try validation.newError("validation_forbidden_pk_character", "'{{.ch}}' is not a valid primary key character.")
                        .withParam(arena, .{ .name = "ch", .value = .{ .string = character } });
                }
            }
            if (length <= 4) {
                for (reserved_pks) |reserved| {
                    if (std.ascii.eqlIgnoreCase(value, reserved)) {
                        return try validation.newError("validation_reserved_pk", "The primary key '{{.reserved}}' is reserved and cannot be used.")
                            .withParam(arena, .{ .name = "reserved", .value = .{ .string = reserved } });
                    }
                }
            }
        }
        return null;
    }

    pub fn validateSettings(f: *const Text, arena: Allocator, app: App, collection: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        if (f.primary_key and f.name.len > 0 and !std.mem.eql(u8, f.name, fields.name_id) and try fields.checkName(arena, f.name) == null) {
            try errors.field(arena, "name", validation.newError("validation_in_invalid", "The primary key must be named \"id\"."));
        }
        if (f.primary_key) {
            var primary_keys: usize = 0;
            for (collection.fields.items()) |*other| {
                if (other.* == .text and other.text.primary_key) primary_keys += 1;
            }
            if (primary_keys > 1) try errors.field(arena, "primaryKey", validation.newError(
                "validation_unsupported_composite_pk",
                "Composite PKs are not supported and the collection must have only 1 PK.",
            ));
        }
        const max_int = fields.max_safe_json_int;
        try errors.field(arena, "min", try validation.threshold(arena, f.min, .min, 0) orelse
            try validation.threshold(arena, f.min, .max, max_int));
        try errors.field(arena, "max", try validation.threshold(arena, f.max, .min, f.min) orelse
            try validation.threshold(arena, f.max, .max, max_int));
        if (f.primary_key and f.pattern.len == 0) {
            try errors.field(arena, "pattern", validation.err_required);
        } else try errors.field(arena, "pattern", try checkRegex(arena, f.pattern));
        if (f.primary_key) {
            try errors.field(arena, "hidden", validation.empty(!f.hidden));
            try errors.field(arena, "required", validation.required(!f.required));
        }
        try errors.field(arena, "autogeneratePattern", try checkRegex(arena, f.autogenerate_pattern) orelse
            try f.checkAutogeneratePattern(arena, app.io()));
    }

    fn checkAutogeneratePattern(f: *const Text, arena: Allocator, io: std.Io) !?validation.Error {
        if (f.autogenerate_pattern.len == 0) return null;
        for (0..10) |_| {
            const generated = random.randomStringByRegex(arena, io, f.autogenerate_pattern, .perl) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return validation.newError("validation_invalid_autogenerate_pattern", @errorName(err)),
            };
            if (try f.validatePlainValue(arena, generated) != null) {
                return validation.newError("validation_invalid_autogenerate_pattern_value", try arena.print(
                    "The provided autogenerate pattern could produce invalid field values, ex.: \"{s}\"",
                    .{generated},
                ));
            }
        }
        return null;
    }

    /// The setter of "name:autogenerate": `raw` with a generated text after it.
    pub fn autogenerate(f: *const Text, record: *Record, raw: Value) !void {
        var value = try raw.toString(record.arena);
        if (f.autogenerate_pattern.len > 0) {
            value = try std.mem.concat(record.arena, u8, &.{ value, try f.generate(record) });
        }
        try record.setRaw(f.name, .{ .text = value });
    }

    fn generate(f: *const Text, record: *Record) !Bytes {
        return random.randomStringByRegex(record.arena, record.io, f.autogenerate_pattern, .perl);
    }

    pub fn interceptBefore(f: *const Text, record: *Record, action: fields.Action) !void {
        if (action != .validate and action != .create) return;
        if (f.autogenerate_pattern.len == 0 or !record.isNew()) return;
        const value = record.getRaw(f.name);
        if (value == .text and value.text.len > 0) return;
        try record.setRaw(f.name, .{ .text = try f.generate(record) });
    }
};

pub fn runeCount(text: Bytes) usize {
    // As Go, every byte that is no valid text counts as one, but nearly all text is valid.
    if (std.unicode.utf8CountCodepoints(text)) |valid| return valid else |_| {}
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (count += 1) {
        const width = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const valid = width <= text.len - i and std.unicode.utf8ValidateSlice(text[i..][0..width]);
        i += if (valid) width else 1;
    }
    return count;
}

/// Go's regexp.MatchString, false for a pattern that does not compile.
pub fn matches(arena: Allocator, pattern: Bytes, value: Bytes) !bool {
    var re = Regexp.compile(arena, pattern) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer re.deinit();
    return re.isMatch(arena, value);
}

/// validators.IsRegex.
pub fn checkRegex(arena: Allocator, pattern: Bytes) !?validation.Error {
    if (pattern.len == 0) return null;
    var diagnostic: @import("../../tools/regexp/syntax.zig").Diagnostic = .{ .code = error.OutOfMemory, .expr = "" };
    var re = Regexp.compileDetailed(arena, pattern, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Go's message of the compile error.
        else => return validation.newError("validation_invalid_regex", try diagnostic.message(arena)),
    };
    re.deinit();
    return null;
}
