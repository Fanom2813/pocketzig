// Partial port of: core/field_file.go (missing: Intercept, that is storing, deleting and cleaning up files and
// validateRecordForFilesOP)
//! The value of a file field: names of stored files, and new files that are still to be written (value.zig's
//! `.file` and `.files`).
const std = @import("std");
const fields = @import("../field.zig");
const Regexp = @import("../../tools/regexp/Regexp.zig");
const record_query = @import("../record_query.zig");
const validation = @import("../../tools/validation/validation.zig");
const value_module = @import("../value.zig");
const Value = value_module.Value;
const FileItem = value_module.FileItem;
const Upload = @import("../../tools/filesystem/file.zig");
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const default_max_size: i64 = 5 << 20;
const thumb_size_pattern = "^(\\d+)x(\\d+)(t|b|f)?$";

pub const File = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    /// Bytes; 0 means 5 MB.
    max_size: i64 = 0,
    max_select: i64 = 0,
    mime_types: []const Bytes = &.{},
    thumbs: []const Bytes = &.{},
    protected: bool = false,
    required: bool = false,

    pub fn columnType(f: *const File) Bytes {
        return if (f.max_select > 1) "JSON DEFAULT '[]' NOT NULL" else "TEXT DEFAULT '' NOT NULL";
    }

    /// One name or file, the last selected one, or the list of them without repetitions.
    pub fn prepareValue(f: *const File, arena: Allocator, raw: Value) !Value {
        return Value.ofFiles(arena, try raw.fileItems(arena), f.max_select > 1);
    }

    /// The value after "name+", "+name" or "name-".
    pub fn modify(f: *const File, arena: Allocator, current: Value, modifier: fields.Modifier, raw: Value) !Value {
        const old = try current.fileItems(arena);
        const change = try raw.fileItems(arena);
        var items: std.ArrayList(FileItem) = .empty;
        switch (modifier) {
            .append => for ([_][]const FileItem{ old, change }) |part| try items.appendSlice(arena, part),
            .prepend => for ([_][]const FileItem{ change, old }) |part| try items.appendSlice(arena, part),
            else => for (old) |item| {
                for (change) |other| {
                    if (std.mem.eql(u8, item.fileName(), other.fileName())) break;
                } else try items.append(arena, item);
            },
        }
        return f.prepareValue(arena, .{ .files = items.items });
    }

    fn maxSize(f: *const File) i64 {
        return if (f.max_size <= 0) default_max_size else f.max_size;
    }

    /// CalculateMaxBodySize.
    pub fn maxBodySize(f: *const File) i64 {
        return f.maxSize() *| @max(f.max_select, 1);
    }

    /// The names that are stored now, so that they may stay.
    fn oldNames(f: *const File, app: App, record: *Record) ![]const Bytes {
        if (!record.isNew()) {
            if (record_query.findRecordById(app, record.arena, record.collection, record.last_saved_pk)) |latest| {
                return latest.getRaw(f.name).toStringSlice(record.arena);
            } else |err| if (err == error.OutOfMemory) return err;
        }
        return record.originalValue(f.name).toStringSlice(record.arena);
    }

    pub fn validateValue(f: *const File, app: App, record: *Record) !?validation.Error {
        const arena = record.arena;
        const items = try record.getRaw(f.name).fileItems(arena);
        if (items.len == 0) return if (f.required) validation.err_required else null;

        // A new plain name is refused: new files come as files.
        const old = try f.oldNames(app, record);
        var invalid: std.ArrayList(Bytes) = .empty;
        next: for (items) |item| {
            if (item != .name) continue;
            for (old) |other| if (std.mem.eql(u8, item.name, other)) continue :next;
            try invalid.append(arena, cut(item.name, 250));
        }
        if (invalid.items.len > 0) {
            return try validation.newError("validation_invalid_file", "Invalid new files: {{.invalidFiles}}.")
                .withParam(arena, .{ .name = "invalidFiles", .value = .{ .strings = invalid.items } });
        }

        const max_select = @max(f.max_select, 1);
        if (items.len > max_select) {
            return try validation.newError("validation_too_many_files", "The maximum allowed files is {{.maxSelect}}")
                .withParam(arena, .{ .name = "maxSelect", .value = .{ .integer = max_select } });
        }

        for (items) |item| {
            if (item != .file) continue;
            if (try f.checkFile(arena, record.io, item.file)) |issue| return issue;
        }
        return null;
    }

    fn checkFile(f: *const File, arena: Allocator, io: std.Io, file: *const Upload) !?validation.Error {
        // The name may have been changed after it was generated.
        const name = file.name;
        if (validation.required(name.len == 0)) |issue| return issue;
        if (try validation.length(arena, name.len, 1, 150)) |issue| return issue;
        // Go's `^[^\./\\][^/\\]+$`.
        if (name.len < 2 or name[0] == '.' or std.mem.findAny(u8, name, "/\\") != null) {
            return validation.newError("validation_match_invalid", "must be in a valid format");
        }
        const max_size = f.maxSize();
        if (file.size > max_size) {
            const issue = validation.newError("validation_file_size_limit", "Failed to upload {{.file}} - the maximum allowed file size is {{.maxSize}} bytes.");
            const named = try issue.withParam(arena, .{ .name = "file", .value = .{ .string = cut(file.original_name, 300) } });
            return try named.withParam(arena, .{ .name = "maxSize", .value = .{ .integer = max_size } });
        }
        if (f.mime_types.len > 0) return f.checkContentType(arena, io, file);
        return null;
    }

    /// validators.UploadedFileMimeType.
    fn checkContentType(f: *const File, arena: Allocator, io: std.Io, file: *const Upload) !?validation.Error {
        const found = Upload.detect(io, file.source) catch return validation.newError("validation_invalid_mime_type", try arena.print("Failed to upload \"{s}\" due to unsupported file type.", .{cut(file.original_name, 300)}));
        for (f.mime_types) |allowed| if (found.is(allowed)) return null;
        return validation.newError("validation_invalid_mime_type", try arena.print("\"{s}\" mime type must be one of: {s}.", .{
            file.name, try std.mem.join(arena, ", ", f.mime_types),
        }));
    }

    pub fn validateSettings(f: *const File, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        try errors.field(arena, "maxSelect", try validation.threshold(arena, f.max_select, .min, 0) orelse
            try validation.threshold(arena, f.max_select, .max, fields.max_safe_json_int));
        try errors.field(arena, "maxSize", try validation.threshold(arena, f.max_size, .min, 0) orelse
            try validation.threshold(arena, f.max_size, .max, fields.max_safe_json_int));
        var size = try Regexp.compile(arena, thumb_size_pattern);
        defer size.deinit();
        const rules = [_]validation.Rule{ .{ .not_in = &.{ "0x0", "0x0t", "0x0b", "0x0f" } }, .{ .match = &size } };
        if (try validation.each(arena, f.thumbs, &rules)) |failure| try errors.put(arena, "thumbs", failure);
    }
};

fn cut(text: Bytes, max: usize) Bytes {
    return text[0..@min(text.len, max)];
}
