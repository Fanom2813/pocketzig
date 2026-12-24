// Partial port of: core/db.go (missing: ModelQuery, which the query builder covers; validateCollectionId and
// validateRecordId, which go with the models that use them)
// Ported from: core/db_model.go (the interface is `events.Model`)
// Partial port of: core/validators/db.go (only NormalizeUniqueIndexError)
//! Saving, deleting and validating models, with the hooks in PocketBase's order.
//!
//! `arena` must live until the outermost transaction has ended, since the "after" hooks run then.
const std = @import("std");
const query = @import("../db/query.zig");
const expression = @import("../db/expression.zig");
const sqlite = @import("../db/sqlite.zig");
const random = @import("../tools/security/random.zig");
const validation = @import("../tools/validation/validation.zig");
const json = @import("../tools/json.zig");
const options = @import("options.zig");
const events = @import("events.zig");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Model = events.Model;
const ModelEvent = events.ModelEvent;
const Failure = events.Failure;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const default_id_length = 15;
pub const default_id_alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";

/// GenerateDefaultRandomId. Not for secrets.
pub fn generateDefaultRandomId(io: std.Io) ![default_id_length]u8 {
    const source: std.Random.IoSource = .{ .io = io };
    var id: [default_id_length]u8 = undefined;
    try random.pseudorandomString(source.interface(), &id, default_id_alphabet);
    return id;
}

pub fn save(app: App, arena: Allocator, model: Model, failure: *Failure) !void {
    return write(app, arena, model, failure, true, false);
}
pub fn saveNoValidate(app: App, arena: Allocator, model: Model, failure: *Failure) !void {
    return write(app, arena, model, failure, false, false);
}
pub fn auxSave(app: App, arena: Allocator, model: Model, failure: *Failure) !void {
    return write(app, arena, model, failure, true, true);
}
pub fn auxSaveNoValidate(app: App, arena: Allocator, model: Model, failure: *Failure) !void {
    return write(app, arena, model, failure, false, true);
}

pub fn validate(app: App, arena: Allocator, model: Model, failure: *Failure) !void {
    var event: ModelEvent = .{ .app = app, .arena = arena, .model = model, .type = .validate, .failure = failure };
    const Final = struct {
        fn run(_: void, e: *ModelEvent) anyerror!void {
            if (e.model == .custom) {
                const c = e.model.custom;
                try c.table.post_validate(c.ptr, e.app, e.arena, e.failure);
            }
        }
    };
    try events.trigger(&app.hooks().on_model_validate, arena, &event, try model.tags(arena), {}, Final.run);
}

pub fn delete(app: App, arena: Allocator, model: Model, failure: *Failure) !void {
    return remove(app, arena, model, failure, false);
}
pub fn auxDelete(app: App, arena: Allocator, model: Model, failure: *Failure) !void {
    return remove(app, arena, model, failure, true);
}

const State = struct { with_validations: bool, aux: bool };

fn write(app: App, arena: Allocator, model: Model, failure: *Failure, with_validations: bool, aux: bool) !void {
    const state: State = .{ .with_validations = with_validations, .aux = aux };
    if (model.isNew()) return run(app, arena, model, failure, state, .create);
    return run(app, arena, model, failure, state, .update);
}

fn remove(app: App, arena: Allocator, model: Model, failure: *Failure, aux: bool) !void {
    return run(app, arena, model, failure, .{ .with_validations = false, .aux = aux }, .delete);
}

/// The three hooks around one write, and the "after" ones.
fn run(app: App, arena: Allocator, model: Model, failure: *Failure, state: State, comptime kind: events.EventType) !void {
    const op = @tagName(kind);
    var reporting = app;
    reporting.report = failure;
    var event: ModelEvent = .{ .app = reporting, .arena = arena, .model = model, .type = kind, .failure = failure };
    const Steps = struct {
        fn outer(s: State, e: *ModelEvent) anyerror!void {
            if (kind == .delete) {
                if (e.model.lastSavedPk().len == 0) {
                    e.failure.message = "the model can be deleted only if it is existing and has a non-empty primary key";
                    return error.UnsavedModel;
                }
            } else if (s.with_validations) try validate(e.app, e.arena, e.model, e.failure);
            const hook = &@field(e.app.hooks(), "on_model_" ++ op ++ "_execute");
            try events.trigger(hook, e.arena, e, try e.model.tags(e.arena), s, execute);
        }

        fn execute(s: State, e: *ModelEvent) anyerror!void {
            const q = switch (kind) {
                .create => try insertQuery(e),
                .update => try updateQuery(e),
                .delete => try query.delete(e.arena, e.model.tableName(), try idIs(e.arena, e.model.lastSavedPk())),
                .validate => @compileError("validate writes nothing"),
            };
            const compiled = try q.compile(e.arena);
            var diagnostic: sqlite.Diagnostic = .{};
            const done = if (s.aux)
                e.app.auxExec(compiled.sql, compiled.values, &diagnostic)
            else
                e.app.exec(compiled.sql, compiled.values, &diagnostic);
            done catch |err| {
                e.failure.message = try e.arena.dupe(u8, diagnostic.message());
                return err;
            };
            if (kind == .create) e.model.markAsNotNew();
        }
    };
    // A dry submission uses the same SQL without running model hooks or
    // retaining callbacks in a transaction owned by the caller.
    if (app.without_hooks) return Steps.execute(state, &event);
    const tags = try model.tags(arena);
    events.trigger(&@field(app.hooks(), "on_model_" ++ op), arena, &event, tags, state, Steps.outer) catch |err| {
        if (kind == .create) event.model.markAsNew();
        var failed = event;
        failed.app = app;
        failed.err = err;
        // The hooks get a copy, so that a failing one does not replace what the write said.
        var seen = failure.*;
        failed.failure = &seen;
        failed.app.report = &seen;
        const hook = &@field(app.hooks(), "on_model_after_" ++ op ++ "_error");
        // errors.Join: the error of the write stays the error, the message carries both.
        hook.trigger(arena, &failed, tags, &.{}) catch |hook_err| {
            if (seen.message.ptr == failure.message.ptr) seen.message = "";
            if (seen.errors.entries.items.ptr == failure.errors.entries.items.ptr) seen.errors = .{};
            failure.message = try std.mem.concat(arena, u8, &.{
                try describe(arena, err, failure.*), "\n", try describe(arena, hook_err, seen),
            });
            // The first ApiError of the joined errors is the answer (firstApiError).
            if (failure.api == null) failure.api = seen.api;
        };
        return err;
    };

    const tx = app.current orelse {
        return @field(event.app.hooks(), "on_model_after_" ++ op ++ "_success").trigger(arena, &event, try event.model.tags(arena), &.{});
    };
    const Pending = struct {
        event: ModelEvent,
        after: *App.AfterErrors,

        fn complete(ptr: ?*anyopaque, tx_error: ?anyerror) anyerror!void {
            const p: *@This() = @ptrCast(@alignCast(ptr.?));
            const e = &p.event;
            p.trigger(tx_error) catch |err| {
                if (p.after.api == null) p.after.api = e.failure.api;
                try p.after.add(e.arena, try describe(e.arena, err, e.failure.*));
                return err;
            };
        }

        fn trigger(p: *@This(), tx_error: ?anyerror) anyerror!void {
            const e = &p.event;
            const now = try e.model.tags(e.arena);
            if (tx_error) |err| {
                if (kind == .create) e.model.markAsNew();
                e.err = err;
                return @field(e.app.hooks(), "on_model_after_" ++ op ++ "_error").trigger(e.arena, e, now, &.{});
            }
            return @field(e.app.hooks(), "on_model_after_" ++ op ++ "_success").trigger(e.arena, e, now, &.{});
        }
    };
    const pending = try arena.create(Pending);
    // `after_errors` and `outer` are set together with `current`.
    pending.* = .{ .event = event, .after = app.after_errors.? };
    // The caller's `failure` may be gone when the transaction ends.
    pending.event.failure = try arena.create(Failure);
    pending.event.failure.* = .{};
    pending.event.app = app.outer.?.*;
    pending.event.app.report = pending.event.failure;
    try tx.onComplete(.{ .context = pending, .func = Pending.complete });
}

/// The text of a failure: its message, else its validation errors, else the name of the error.
pub fn describe(arena: Allocator, err: anyerror, failure: Failure) !Bytes {
    if (failure.message.len > 0) return failure.message;
    if (failure.errors.entries.items.len > 0) return failure.errors.render(arena);
    return @errorName(err);
}

fn idIs(arena: Allocator, id: Bytes) !expression.Expression {
    return .{ .hash = try arena.dupe(expression.Field, &.{expression.field("id", id)}) };
}

/// DBExport of the model.
fn dbExport(e: *ModelEvent) ![]const expression.Field {
    return switch (e.model) {
        .record => |r| r.dbExport(),
        .collection => |c| exportCollection(e.arena, c),
        .custom => |c| c.table.db_export(c.ptr, e.app, e.arena),
    };
}

fn exportedId(fields: []const expression.Field) ?Bytes {
    for (fields) |f| if (std.mem.eql(u8, f.name, "id")) {
        return if (f.term == .value and f.term.value == .text) f.term.value.text else null;
    };
    return null;
}

fn insertQuery(e: *ModelEvent) !query.Query {
    var fields = try dbExport(e);
    for (fields) |f| {
        if (std.mem.eql(u8, f.name, "id")) break;
    } else fields = try std.mem.concat(e.arena, expression.Field, &.{ fields, &.{expression.field("id", e.model.pk())} });
    if (exportedId(fields)) |id| if (id.len == 0) {
        e.failure.message = "empty primary key is not allowed when using the DBExporter interface";
        return error.EmptyPrimaryKey;
    };
    return query.insert(e.arena, e.model.tableName(), fields);
}

fn updateQuery(e: *ModelEvent) !query.Query {
    const fields = try dbExport(e);
    const id = exportedId(fields) orelse "";
    if (!std.mem.eql(u8, id, e.model.lastSavedPk())) {
        e.failure.message = "primary key change is not allowed";
        return error.PrimaryKeyChange;
    }
    return query.update(e.arena, e.model.tableName(), fields, try idIs(e.arena, e.model.lastSavedPk()));
}

fn exportCollection(arena: Allocator, c: *const Collection) ![]const expression.Field {
    var fields: std.Io.Writer.Allocating = .init(arena);
    try c.fields.write(arena, &fields.writer);
    var indexes: std.Io.Writer.Allocating = .init(arena);
    try options.writeValue(@as([]const Bytes, c.indexes.items), arena, &indexes.writer, false);
    var opts: std.Io.Writer.Allocating = .init(arena);
    try c.writeOptions(arena, &opts.writer);
    var times: [2][48]u8 = undefined;
    return arena.dupe(expression.Field, &.{
        expression.field("id", c.id),
        expression.field("type", c.type),
        expression.field("listRule", c.list_rule),
        expression.field("viewRule", c.view_rule),
        expression.field("createRule", c.create_rule),
        expression.field("updateRule", c.update_rule),
        expression.field("deleteRule", c.delete_rule),
        expression.field("name", c.name),
        expression.field("fields", fields.written()),
        expression.field("indexes", indexes.written()),
        expression.field("system", c.system),
        expression.field("created", try arena.dupe(u8, c.created.string(&times[0]))),
        expression.field("updated", try arena.dupe(u8, c.updated.string(&times[1]))),
        expression.field("options", opts.written()),
    });
}

/// NormalizeUniqueIndexError: a failed unique constraint becomes validation errors of the named columns,
/// every other error stays.
pub fn normalizeUniqueError(arena: Allocator, err: anyerror, failure: *Failure, table_name: Bytes, names: []const Bytes) anyerror {
    if (err != error.Constraint) return err;
    var message = try std.ascii.allocLowerString(arena, std.mem.trim(u8, failure.message, " \t\r\n"));
    if (std.mem.find(u8, message, "unique constraint failed") == null) return err;
    std.mem.replaceScalar(u8, message, ',', ' ');
    message = try std.mem.concat(arena, u8, &.{ message, " " });
    var errors: validation.Errors = .{};
    for (names) |name| {
        const column = try std.ascii.allocLowerString(arena, try arena.print(" {s}.{s} ", .{ table_name, name }));
        if (std.mem.find(u8, message, column) != null) {
            try errors.field(arena, name, validation.newError("validation_not_unique", "Value must be unique"));
        }
    }
    if (errors.entries.items.len == 0) return err;
    failure.errors = errors;
    return error.Validation;
}
