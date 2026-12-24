// Partial port of: core/field_file.go (only Intercept, that is storing, deleting and cleaning up the files of a
// record, and validateRecordForFilesOP; the field is field/file.zig), core/base.go registerBaseHooks (only the
// removal of the files of a deleted record or collection) (missing: the removal runs before the delete
// call returns, Go does it in the background)
//! What saving a record does with its files. `bind` puts it on the hooks: new files are written before the row,
//! deleted again when the row or the transaction fails, and replaced ones go after the commit.
const std = @import("std");
const events = @import("events.zig");
const fields = @import("field.zig");
const record_query = @import("record_query.zig");
const validation = @import("../tools/validation/validation.zig");
const expression = @import("../db/expression.zig");
const value_module = @import("value.zig");
const Value = value_module.Value;
const FileItem = value_module.FileItem;
const Filesystem = @import("../tools/filesystem/Filesystem.zig");
const Upload = @import("../tools/filesystem/file.zig");
const App = @import("App.zig");
const Record = @import("Record.zig");
const RecordEvent = events.RecordEvent;
const RecordHook = events.RecordHook;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const log = std.log.scoped(.files);
const handler_id = "__pbFileFieldHook__";
const uploaded_prefix = fields.internal_prefix ++ "_uploadedFilesPrefix_";
const deleted_prefix = fields.internal_prefix ++ "_deletedFilesPrefix_";

/// Once per app; a second call replaces the handlers. Priority 98 puts `execute` just around the system handlers
/// of record_model.zig's execute. Go runs it inside them, as the interceptor of the file field, among those of the
/// other fields. The others (autodate, password, text) and this one touch different values, so the one thing that
/// differs: a failed upload leaves an autodate field as it was, where Go may already have set it.
pub fn bind(hooks: *events.Hooks) !void {
    for ([_]*RecordHook{ &hooks.on_record_create_execute, &hooks.on_record_update_execute }) |hook| {
        _ = try hook.bind(.{ .id = handler_id, .priority = 98, .call = execute });
    }
    for ([_]*RecordHook{ &hooks.on_record_after_create_success, &hooks.on_record_after_update_success }) |hook| {
        _ = try hook.bind(.{ .id = handler_id, .priority = -99, .call = committed });
    }
    for ([_]*RecordHook{ &hooks.on_record_after_create_error, &hooks.on_record_after_update_error }) |hook| {
        _ = try hook.bind(.{ .id = handler_id, .priority = -99, .call = rolledBack });
    }
    _ = try hooks.on_record_after_delete_success.bind(.{ .id = handler_id, .priority = -99, .call = recordDeleted });
    _ = try hooks.on_collection_after_delete_success.bind(.{ .id = handler_id, .priority = -99, .call = collectionDeleted });
}

/// NewFilesystem: S3 when the settings say so, else below the data directory. What it borrows lives in `arena`.
/// error.NoHttpClient for S3 in an app without a client.
pub fn newFilesystem(app: App, arena: Allocator) !Filesystem {
    const snapshot = app.settings();
    defer snapshot.release();
    const s3 = snapshot.value.s3;
    var storage: Filesystem = if (s3.enabled) try .openS3(arena, app.shared.gpa, app.io(), app.shared.http orelse return error.NoHttpClient, .{
        .bucket = s3.bucket,
        .region = s3.region,
        .endpoint = s3.endpoint,
        .access_key = s3.access_key,
        .secret_key = s3.secret,
        .use_path_style = s3.force_path_style,
    }) else try .openLocal(app.io(), try std.fs.path.join(arena, &.{ app.shared.data_dir, "storage" }));
    storage.on_new_writer = &app.hooks().on_filesystem_new_writer;
    storage.on_delete = &app.hooks().on_filesystem_delete;
    return storage;
}

/// BaseFilesPath.
pub fn basePath(arena: Allocator, record: *const Record) !Bytes {
    const id = if (record.last_saved_pk.len > 0) record.last_saved_pk else record.id;
    return std.mem.concat(arena, u8, &.{ record.collection.baseFilesPath(), "/", id });
}

fn key(arena: Allocator, prefix: Bytes, field: *const fields.Field) !Bytes {
    return std.mem.concat(arena, u8, &.{ prefix, field.name() });
}

fn items(arena: Allocator, record: *const Record, name: Bytes) ![]const FileItem {
    return record.getRaw(name).fileItems(arena);
}

/// The stored names of the value.
fn names(arena: Allocator, list: []const FileItem) ![]const Bytes {
    var result: std.ArrayList(Bytes) = .empty;
    for (list) |item| if (item == .name) try result.append(arena, item.name);
    return result.items;
}

fn without(arena: Allocator, base: []const Bytes, excluded: []const Bytes) ![]const Bytes {
    var result: std.ArrayList(Bytes) = .empty;
    next: for (base) |name| {
        for (excluded) |other| if (std.mem.eql(u8, name, other)) continue :next;
        try result.append(arena, name);
    }
    return result.items;
}

/// getLatestOldValue.
fn oldNames(app: App, arena: Allocator, record: *Record, name: Bytes) ![]const Bytes {
    if (!record.isNew()) {
        if (record_query.findRecordById(app, arena, record.collection, record.last_saved_pk)) |latest| {
            return names(arena, try items(arena, latest, name));
        } else |err| if (err == error.OutOfMemory) return err;
    }
    return names(arena, try record.originalValue(name).fileItems(arena));
}

/// validateRecordForFilesOP: a new record must have an id of its own before files go under it.
fn validateRecord(app: App, arena: Allocator, record: *Record, failure: *events.Failure) !void {
    if (!record.isNew()) return;
    const issue: validation.Error = blk: {
        if (record.id.len == 0) break :blk validation.newError("validation_missing_id", "The record id is missing.");
        const field = record.collection.field(fields.name_id) orelse return error.InvalidIdField;
        if (field.* != .text) return error.InvalidIdField;
        if (try field.text.validatePlainValue(arena, record.id)) |found| break :blk found;
        const condition = [_]expression.Expression{.{ .hash = &.{expression.field(fields.name_id, record.id)} }};
        if (try record_query.countRecords(app, arena, record.collection, &condition) == 0) return;
        break :blk validation.newError("validation_invalid_or_existing_id", "The model id is invalid or already exists.");
    };
    failure.errors = .{};
    try failure.errors.field(arena, fields.name_id, issue);
    return error.Validation;
}

/// deleteFilesByNamesList: each file and its thumbs. Returns the names whose files stayed.
fn deleteFiles(app: App, arena: Allocator, record: *Record, list: []const Bytes, failure: *events.Failure) ![]const Bytes {
    if (list.len == 0) return &.{};
    try validateRecord(app, arena, record, failure);
    var storage = try newFilesystem(app, arena);
    defer storage.close();
    const base = try basePath(arena, record);
    var stayed: std.ArrayList(Bytes) = .empty;
    var i = list.len;
    while (i > 0) {
        i -= 1;
        const name = list[i];
        if (name.len == 0 or std.mem.findAny(u8, name, "/\\") != null) continue;
        storage.delete(try std.mem.concat(arena, u8, &.{ base, "/", name })) catch |err| if (err != error.NotFound) {
            log.warn("Failed to delete file {s}: {t}", .{ name, err });
            try stayed.append(arena, name);
            continue;
        };
        storage.deletePrefix(arena, try std.mem.concat(arena, u8, &.{ base, "/thumbs_", name, "/" })) catch |err| {
            log.warn("Failed to delete file thumbs of {s}: {t}", .{ name, err });
        };
    }
    return stayed.items;
}

fn newNames(arena: Allocator, list: []const FileItem) ![]const Bytes {
    var result: std.ArrayList(Bytes) = .empty;
    for (list) |item| if (item == .file) try result.append(arena, item.file.name);
    return result.items;
}

/// processFilesToUpload: all new files of one field, or none.
fn upload(app: App, arena: Allocator, record: *Record, field: *const fields.Field, failure: *events.Failure) !void {
    const list = try items(arena, record, field.name());
    const new = try newNames(arena, list);
    if (new.len == 0) return;
    try validateRecord(app, arena, record, failure);
    var storage = try newFilesystem(app, arena);
    defer storage.close();
    const base = try basePath(arena, record);
    var written: std.ArrayList(Bytes) = .empty;
    for (list) |item| {
        if (item != .file) continue;
        storage.uploadFile(item.file, try std.mem.concat(arena, u8, &.{ base, "/", item.file.name })) catch |err| {
            _ = deleteFiles(app, arena, record, written.items, failure) catch |cleanup| log.warn("Failed to clean up uploads: {t}", .{cleanup});
            return err;
        };
        try written.append(arena, item.file.name);
    }
}

/// afterRecordExecuteFailure for the fields before `end`.
fn discard(app: App, arena: Allocator, record: *Record, end: usize) void {
    // The failure of the save is what the caller gets; this one is only reported.
    var own: events.Failure = .{};
    for (record.collection.fields.items()[0..end]) |*field| {
        if (field.* != .file) continue;
        const new = newNames(arena, items(arena, record, field.name()) catch continue) catch continue;
        _ = deleteFiles(app, arena, record, new, &own) catch |err| log.warn("Failed to cleanup the new uploaded file after record db write failure: {t}", .{err});
    }
}

fn execute(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    const arena = e.arena;
    const record = e.record;
    const list = record.collection.fields.items();
    const old = try arena.alloc([]const Bytes, list.len);
    for (list, old, 0..) |*field, *kept, i| {
        if (field.* != .file) continue;
        kept.* = try oldNames(e.app, arena, record, field.name());
        upload(e.app, arena, record, field, e.failure) catch |err| {
            discard(e.app, arena, record, i);
            return err;
        };
    }
    chain.next() catch |err| {
        discard(e.app, arena, record, list.len);
        return err;
    };
    // The values of the record live in its own arena.
    const own = record.arena;
    for (list, old) |*field, kept| {
        if (field.* != .file) continue;
        const current = try items(own, record, field.name());

        // rememberFilesToDelete
        const delete_key = try key(own, deleted_prefix, field);
        var marked: std.ArrayList(Bytes) = .empty;
        try marked.appendSlice(own, try record.getRaw(delete_key).toStringSlice(own));
        for (try without(arena, kept, try names(arena, current))) |name| try marked.append(own, try own.dupe(u8, name));
        try record.setRaw(delete_key, .{ .list = marked.items });

        // afterRecordExecuteSuccess: the files give way to their names, and are remembered for a rollback.
        const upload_key = try key(own, uploaded_prefix, field);
        var uploaded: std.ArrayList(FileItem) = .empty;
        const before = record.getRaw(upload_key);
        if (before == .files) try uploaded.appendSlice(own, before.files);
        const replaced = try own.alloc(FileItem, current.len);
        for (replaced, current) |*to, item| {
            to.* = .{ .name = item.fileName() };
            if (item == .file) try uploaded.append(own, item);
        }
        try record.setRaw(field.name(), try Value.ofFiles(own, replaced, field.isMultiple()));
        try record.setRaw(upload_key, .{ .files = uploaded.items });
    }
}

/// After the commit: the replaced files go.
fn committed(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    const record = e.record;
    const own = record.arena;
    for (record.collection.fields.items()) |*field| {
        if (field.* != .file) continue;
        const upload_key = try key(own, uploaded_prefix, field);
        if (record.getRaw(upload_key) != .null) try record.setRaw(upload_key, .null);
        const delete_key = try key(own, deleted_prefix, field);
        const marked = try record.getRaw(delete_key).toStringSlice(own);
        if (marked.len == 0) continue;
        const gone = try without(own, marked, try names(own, try items(own, record, field.name())));
        try record.setRaw(delete_key, .{ .list = try deleteFiles(e.app, own, record, gone, e.failure) });
    }
    return chain.next();
}

/// After a rollback of a transaction: what was written for it goes. Without one, `execute` did that.
fn rolledBack(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    if (e.app.isTransactional()) return chain.next();
    const record = e.record;
    const own = record.arena;
    for (record.collection.fields.items()) |*field| {
        if (field.* != .file) continue;
        const upload_key = try key(own, uploaded_prefix, field);
        const uploaded = record.getRaw(upload_key);
        if (uploaded == .files) {
            if (deleteFiles(e.app, own, record, try newNames(own, uploaded.files), e.failure)) |stayed| {
                if (stayed.len == 0) try record.setRaw(upload_key, .null);
            } else |err| log.warn("Failed to cleanup all new files after record commit failure: {t}", .{err});
        }
        const delete_key = try key(own, deleted_prefix, field);
        if (record.getRaw(delete_key) != .null) try record.setRaw(delete_key, .null);
        // Only for a record that was never there: nothing else can be writing into its folder.
        if (record.isNew()) deleteEmptyDir(e.app, own, record) catch |err| {
            log.warn("Failed to delete empty dir after new record commit failure: {t}", .{err});
        };
    }
    return chain.next();
}

fn deleteEmptyDir(app: App, arena: Allocator, record: *Record) !void {
    const Run = struct {
        arena: Allocator,
        record: *Record,
        fn run(c: @This(), tx: App) anyerror!void {
            var failure: events.Failure = .{};
            try validateRecord(tx, c.arena, c.record, &failure);
            var storage = try newFilesystem(tx, c.arena);
            defer storage.close();
            const base = try basePath(c.arena, c.record);
            if (!try storage.isEmptyDir(c.arena, base)) return;
            storage.delete(base) catch |err| if (err != error.NotFound) return err;
        }
    };
    try app.runInTransaction(Run{ .arena = arena, .record = record }, Run.run);
}

fn deletePrefix(app: App, arena: Allocator, base: Bytes) void {
    const run = struct {
        fn run(a: App, scratch: Allocator, path: Bytes) !void {
            var storage = try newFilesystem(a, scratch);
            defer storage.close();
            // With the slash, so that "ab" does not take "abc" with it.
            try storage.deletePrefix(scratch, try std.mem.concat(scratch, u8, &.{ path, "/" }));
        }
    }.run;
    run(app, arena, base) catch |err| log.warn("Failed to delete storage prefix {s} (non critical): {t}", .{ base, err });
}

fn recordDeleted(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    deletePrefix(e.app, e.arena, try basePath(e.arena, e.record));
    return chain.next();
}

fn collectionDeleted(_: ?*anyopaque, e: *events.CollectionEvent, chain: *events.CollectionHook.Chain) anyerror!void {
    if (!e.collection.isView() and e.collection.id.len > 0) deletePrefix(e.app, e.arena, e.collection.baseFilesPath());
    return chain.next();
}

test {
    _ = @import("record_files_test.zig");
}
