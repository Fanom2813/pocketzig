// Partial port of: core/record_model.go (only the hooks: onRecordValidate, onRecordSaveExecute,
// onRecordDeleteExecute, the cascade and the field interceptors; the rest is Record.zig; the files of records are
// record_files.zig)
const std = @import("std");
const query = @import("../db/query.zig");
const table = @import("../db/table.zig");
const dbutils = @import("../tools/dbutils.zig");
const inflector = @import("../tools/inflector.zig");
const validation = @import("../tools/validation/validation.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const fields_module = @import("field.zig");
const collections = @import("collections.zig");
const record_query = @import("record_query.zig");
const App = @import("App.zig");
const Record = @import("Record.zig");
const RecordEvent = events.RecordEvent;
const RecordHook = events.RecordHook;
const Action = fields_module.Action;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Step = *const fn (*RecordEvent, *RecordHook.Chain) anyerror!void;

pub fn bind(hooks: *events.Hooks) !void {
    try add(&hooks.on_record_validate, 99, .validate, validateValues);
    try add(&hooks.on_record_create, -99, .create, next);
    try add(&hooks.on_record_create_execute, 99, .create_execute, saveExecute);
    try add(&hooks.on_record_after_create_success, -99, .after_create, next);
    try add(&hooks.on_record_after_create_error, -99, .after_create_error, next);
    try add(&hooks.on_record_update, -99, .update, next);
    try add(&hooks.on_record_update_execute, 99, .update_execute, saveExecute);
    try add(&hooks.on_record_after_update_success, -99, .after_update, next);
    try add(&hooks.on_record_after_update_error, -99, .after_update_error, next);
    try add(&hooks.on_record_delete, -99, .delete, refuseViews);
    try add(&hooks.on_record_delete_execute, 99, .delete_execute, deleteExecute);
    try add(&hooks.on_record_after_delete_success, -99, .after_delete, next);
    try add(&hooks.on_record_after_delete_error, -99, .after_delete_error, next);
    // Last, so that among equal priorities these run after the handlers above, as Go's file interceptors do.
    try @import("record_files.zig").bind(hooks);
}

/// A system handler: the field interceptors around `step`.
fn add(hook: *RecordHook, priority: i32, comptime action: Action, comptime step: Step) !void {
    const Impl = struct {
        fn call(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
            try e.record.interceptBefore(action);
            try step(e, chain);
            try e.record.interceptAfter(action);
        }
    };
    _ = try hook.bind(.{ .id = events.system_hook_id, .priority = priority, .call = Impl.call });
}

fn next(_: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    return chain.next();
}

fn validateValues(e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    var errors: validation.Errors = .{};
    for (e.record.collection.fields.items()) |*field| {
        if (try field.validateValue(e.app, e.record)) |issue| try errors.field(e.arena, field.name(), issue);
    }
    if (errors.entries.items.len > 0) {
        e.failure.errors = errors;
        return error.Validation;
    }
    return chain.next();
}

fn saveExecute(e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    const record = e.record;
    const collection = record.collection;
    if (collection.isAuth()) {
        if (!record.isNew()) {
            const saved = try record_query.findRecordById(e.app, e.arena, collection, record.id);
            // A change of the password or the email signs the old tokens out.
            if (std.mem.eql(u8, try saved.tokenKey(), try record.tokenKey()) and
                (!saved.get(fields_module.name_password).eql(record.get(fields_module.name_password)) or
                    !std.mem.eql(u8, try saved.email(), try record.email())))
            {
                try record.refreshTokenKey();
            }
        }

        // The ids of all auth collections are kept distinct, in case a rule mixes them up.
        const snapshot = try e.app.collections();
        defer snapshot.release();
        for (snapshot.all) |other| {
            if (!other.isAuth() or std.mem.eql(u8, other.id, collection.id)) continue;
            _ = record_query.findRecordById(e.app, e.arena, other, record.id) catch continue;
            e.failure.errors = .{};
            try e.failure.errors.field(e.arena, fields_module.name_id, validation.newError("validation_invalid_auth_id", "Invalid or duplicated auth record id."));
            return error.Validation;
        }
    }
    chain.next() catch |err| {
        const names = try collection.fields.names(e.arena);
        return db.normalizeUniqueError(e.arena, err, e.failure, collection.name, names);
    };
}

fn refuseViews(e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    if (e.record.collection.isView()) {
        e.failure.message = "view records cannot be deleted";
        return error.ViewRecord;
    }
    return chain.next();
}

fn deleteExecute(e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    // Read outside of the transaction, so that it does less.
    const refs = blk: {
        const snapshot = try e.app.collections();
        defer snapshot.release();
        const found = try collections.findReferences(e.arena, snapshot.all, e.record.collection.id, &.{});
        // The records of the cascade outlive the snapshot: their hooks may run at the end of a transaction.
        const owned = try e.arena.alloc(collections.Reference, found.len);
        for (owned, found) |*to, ref| {
            const copy = try collections.findByNameOrId(e.app, e.arena, ref.collection.id);
            const list = try e.arena.alloc(*const fields_module.Field, ref.fields.len);
            for (list, ref.fields) |*field, old| field.* = copy.fields.getById(old.id()) orelse return error.NoRows;
            to.* = .{ .collection = copy, .fields = list };
        }
        break :blk owned;
    };
    std.mem.sort(collections.Reference, refs, {}, struct {
        fn less(_: void, a: collections.Reference, b: collections.Reference) bool {
            return std.mem.lessThan(u8, a.collection.name, b.collection.name);
        }
    }.less);

    const Run = struct {
        e: *RecordEvent,
        chain: *RecordHook.Chain,
        refs: []const collections.Reference,

        fn run(r: @This(), app: App) anyerror!void {
            r.e.app = app;
            // The record goes first, so that records that point at each other do not loop.
            try r.chain.next();
            try cascade(app, r.e, r.refs);
        }
    };
    const original = e.app;
    defer e.app = original;
    try original.runInTransaction(Run{ .e = e, .chain = chain, .refs = refs }, Run.run);
}

/// Inside a transaction.
fn cascade(app: App, e: *RecordEvent, refs: []const collections.Reference) !void {
    const main = e.record;
    const batch = 8000;
    for (refs) |ref| {
        if (ref.collection.isView()) continue;
        const table_name = try inflector.columnify(e.arena, ref.collection.name);
        for (ref.fields) |field| {
            const column = try e.arena.print("{s}.{s}", .{ table_name, try inflector.columnify(e.arena, field.name()) });
            var sql: std.ArrayList(u8) = .empty;
            try sql.print(e.arena, "SELECT [[{s}.id]] FROM {{{{{s}}}}} WHERE ", .{ table_name, table_name });
            if (field.isMultiple()) {
                try sql.print(e.arena, "EXISTS (SELECT 1 FROM {s} {{{{__je__}}}} WHERE [[__je__.value]]={{:id}})", .{
                    try dbutils.jsonEach(e.arena, column),
                });
            } else try sql.print(e.arena, "[[{s}]]={{:id}}", .{column});
            if (std.mem.eql(u8, ref.collection.id, main.collection.id)) {
                try sql.print(e.arena, " AND NOT ([[{s}.id]]={{:id}})", .{table_name});
            }
            try sql.print(e.arena, " LIMIT {d}", .{batch});
            var q = query.raw(sql.items);
            try q.bind(e.arena, &.{.{ .name = "id", .value = .{ .text = main.id } }});

            while (true) {
                const ids = try texts(app, e.arena, q);
                if (ids.len == 0) break;
                try deleteRefRecords(app, e, ref, ids, field.name());
                if (ids.len < batch) break;
            }
        }
    }
}

/// The first column of a query, as texts.
fn texts(app: App, arena: Allocator, q: query.Query) ![]const Bytes {
    const compiled = try q.compile(arena);
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare(compiled.sql);
    defer statement.finish();
    try statement.bindAll(compiled.values);
    var result: std.ArrayList(Bytes) = .empty;
    while (try statement.step()) try result.append(arena, try arena.dupe(u8, statement.column(0).text));
    return result.items;
}

/// Takes the deleted id out of the records, or deletes them.
fn deleteRefRecords(app: App, e: *RecordEvent, ref: collections.Reference, ids: []const Bytes, name: Bytes) !void {
    const found = ref.collection.fields.getByName(name) orelse return error.NoRows;
    if (found.* != .relation) return error.NoRows;
    const relation = &found.relation;
    for (ids) |id| {
        const record = record_query.findRecordById(app, e.arena, ref.collection, id) catch |err| switch (err) {
            error.NoRows => continue,
            else => return err,
        };
        var left: std.ArrayList(Bytes) = .empty;
        try left.appendSlice(e.arena, try record.getStringSlice(name));
        var i = left.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, left.items[i], e.record.id)) {
                _ = left.orderedRemove(i);
                break;
            }
        }
        if (left.items.len == 0) {
            if (relation.cascade_delete) {
                try db.delete(app, e.arena, .{ .record = record }, e.failure);
                continue;
            }
            if (relation.required) {
                e.failure.message = try e.arena.print(
                    "the record cannot be deleted because it is part of a required reference in record {s} ({s} collection)",
                    .{ record.id, record.collection.name },
                );
                return error.RequiredReference;
            }
        }
        // Without validation: another field may point at a record that is gone already.
        try record.set(name, .{ .list = left.items });
        try db.saveNoValidate(app, e.arena, .{ .record = record }, e.failure);
    }
}
