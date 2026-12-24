// Partial port of: core/events.go (missing: the request events of collections, records, auth, settings, batch,
// files and realtime, FilesystemNewWriterEvent and FilesystemDeleteEvent, which are tools/filesystem's, and the
// router, server and listener of ServeEvent)
// Partial port of: core/app.go (missing: the hooks of those events)
// Partial port of: core/base.go (missing: the system hooks outside this group)
//! The hooks of everything that is saved or deleted. The hooks of records and collections run from a
//! system handler on the hooks of models, as in Go.
const std = @import("std");
const hook_module = @import("../tools/hook.zig");
const validation = @import("../tools/validation/validation.zig");
const expression = @import("../db/expression.zig");
const App = @import("App.zig");
const RequestInfo = @import("request_info.zig");
const Record = @import("Record.zig");
const Collection = @import("Collection.zig");
const json = @import("../tools/json.zig");
const mailer = @import("../tools/mailer/mailer.zig");
const Filesystem = @import("../tools/filesystem/Filesystem.zig");
const Client = @import("../tools/subscriptions/Client.zig");
const Message = @import("../tools/subscriptions/Message.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const system_hook_id = "__pbSystemHook__";

/// What went wrong, next to the Zig error.
pub const Failure = struct {
    /// Set with `error.Validation`.
    errors: validation.Errors = .{},
    message: Bytes = "",
    /// The answer that a hook asked for with an ApiError. The API sends it instead of its own 400.
    api: ?*const @import("../tools/router/ApiError.zig") = null,
};

pub const EventType = enum { create, update, delete, validate };

/// A model that is neither a record nor a collection (settings, logs, params).
pub const Custom = struct {
    ptr: *anyopaque,
    table: *const Table,

    pub const Table = struct {
        table_name: *const fn (*anyopaque) Bytes,
        pk: *const fn (*anyopaque) Bytes,
        last_saved_pk: *const fn (*anyopaque) Bytes,
        mark_as_new: *const fn (*anyopaque) void,
        mark_as_not_new: *const fn (*anyopaque) void,
        db_export: *const fn (*anyopaque, App, Allocator) anyerror![]const expression.Field,
        post_validate: *const fn (*anyopaque, App, Allocator, *Failure) anyerror!void,
    };

    /// `ptr` points to a struct with the methods tableName, pk, lastSavedPk, markAsNew, markAsNotNew,
    /// dbExport and, if it likes, postValidate.
    pub fn from(ptr: anytype) Custom {
        const T = std.meta.Child(@TypeOf(ptr));
        const Impl = struct {
            fn self(p: *anyopaque) *T {
                return @ptrCast(@alignCast(p));
            }
            fn tableName(p: *anyopaque) Bytes {
                return self(p).tableName();
            }
            fn pk(p: *anyopaque) Bytes {
                return self(p).pk();
            }
            fn lastSavedPk(p: *anyopaque) Bytes {
                return self(p).lastSavedPk();
            }
            fn markAsNew(p: *anyopaque) void {
                self(p).markAsNew();
            }
            fn markAsNotNew(p: *anyopaque) void {
                self(p).markAsNotNew();
            }
            fn dbExport(p: *anyopaque, app: App, arena: Allocator) anyerror![]const expression.Field {
                return self(p).dbExport(app, arena);
            }
            fn postValidate(p: *anyopaque, app: App, arena: Allocator, failure: *Failure) anyerror!void {
                if (@hasDecl(T, "postValidate")) try self(p).postValidate(app, arena, failure);
            }
            const table: Table = .{
                .table_name = tableName,
                .pk = pk,
                .last_saved_pk = lastSavedPk,
                .mark_as_new = markAsNew,
                .mark_as_not_new = markAsNotNew,
                .db_export = dbExport,
                .post_validate = postValidate,
            };
        };
        return .{ .ptr = ptr, .table = &Impl.table };
    }
};

pub const Model = union(enum) {
    record: *Record,
    collection: *Collection,
    custom: Custom,

    pub fn tableName(m: Model) Bytes {
        return switch (m) {
            .record => |r| r.collection.name,
            .collection => "_collections",
            .custom => |c| c.table.table_name(c.ptr),
        };
    }
    pub fn pk(m: Model) Bytes {
        return switch (m) {
            .record => |r| r.id,
            .collection => |c| c.id,
            .custom => |c| c.table.pk(c.ptr),
        };
    }
    pub fn lastSavedPk(m: Model) Bytes {
        return switch (m) {
            .record => |r| r.last_saved_pk,
            .collection => |c| c.last_saved_id,
            .custom => |c| c.table.last_saved_pk(c.ptr),
        };
    }
    pub fn isNew(m: Model) bool {
        return m.lastSavedPk().len == 0;
    }
    pub fn markAsNew(m: Model) void {
        switch (m) {
            .record => |r| r.markAsNew(),
            .collection => |c| c.last_saved_id = "",
            .custom => |c| c.table.mark_as_new(c.ptr),
        }
    }
    pub fn markAsNotNew(m: Model) void {
        switch (m) {
            .record => |r| r.markAsNotNew(),
            .collection => |c| c.markAsNotNew(),
            .custom => |c| c.table.mark_as_not_new(c.ptr),
        }
    }

    /// The tags of the model hooks, in `arena`.
    pub fn tags(m: Model, arena: Allocator) ![]const Bytes {
        return switch (m) {
            .record => |r| arena.dupe(Bytes, &recordTags(r)),
            .collection => |c| collectionTags(arena, c),
            .custom => arena.dupe(Bytes, &.{m.tableName()}),
        };
    }
};

pub fn recordTags(record: *const Record) [2]Bytes {
    return .{ record.collection.name, record.collection.id };
}

pub fn collectionTags(arena: Allocator, c: *const Collection) ![]const Bytes {
    var result: std.ArrayList(Bytes) = .empty;
    for ([_]Bytes{ c.id, c.name }) |tag| if (tag.len > 0) try result.append(arena, tag);
    return result.items;
}

/// `app` can be changed by a hook for the ones after it. `err` is set for the "after error" hooks.
pub const ModelEvent = struct {
    app: App,
    arena: Allocator,
    model: Model,
    type: EventType,
    failure: *Failure,
    err: ?anyerror = null,
};
pub const RecordEvent = struct {
    app: App,
    arena: Allocator,
    record: *Record,
    type: EventType,
    failure: *Failure,
    err: ?anyerror = null,
};
pub const CollectionEvent = struct {
    app: App,
    arena: Allocator,
    collection: *Collection,
    type: EventType,
    failure: *Failure,
    err: ?anyerror = null,
};

pub const SettingsReloadEvent = struct {
    app: App,
    arena: Allocator,
};

pub const BootstrapEvent = struct { app: App, arena: Allocator };
pub const ServeEvent = struct { app: App, arena: Allocator };
pub const TerminateEvent = struct { app: App, arena: Allocator, is_restart: bool = false };
pub const BackupEvent = struct {
    app: App,
    arena: Allocator,
    name: Bytes,
    /// Entries of the root of the data directory that are left alone.
    exclude: []const Bytes,
};
pub const MailerEvent = struct { app: App, arena: Allocator, message: *mailer.Message };
pub const MailerRecordEvent = struct {
    app: App,
    arena: Allocator,
    message: *mailer.Message,
    record: *Record,
    meta: json.Object = .empty,
};
pub const RealtimeMessageEvent = struct {
    app: App,
    arena: Allocator,
    client: *Client,
    message: *Message,
    /// The request of the connection, which Go's event embeds.
    request: ?*@import("../tools/router/Event.zig") = null,
};

/// A record that is about to be answered. Tagged with the id and the name of its collection.
pub const RecordEnrichEvent = struct {
    app: App,
    arena: Allocator,
    request_info: *const RequestInfo,
    record: *Record,
    /// Of the script plugin while one of its handlers runs with this event: the engine for the handlers inside it.
    script: ?*const anyopaque = null,
};

pub const BootstrapHook = hook_module.Hook(BootstrapEvent);
pub const ServeHook = hook_module.Hook(ServeEvent);
pub const TerminateHook = hook_module.Hook(TerminateEvent);
pub const BackupHook = hook_module.Hook(BackupEvent);
pub const MailerHook = hook_module.Hook(MailerEvent);
pub const MailerRecordHook = hook_module.Hook(MailerRecordEvent);
pub const RealtimeMessageHook = hook_module.Hook(RealtimeMessageEvent);
pub const FilesystemNewWriterHook = hook_module.Hook(Filesystem.NewWriterEvent);
pub const FilesystemDeleteHook = hook_module.Hook(Filesystem.DeleteEvent);
pub const ModelHook = hook_module.Hook(ModelEvent);
pub const SettingsReloadHook = hook_module.Hook(SettingsReloadEvent);
pub const RecordHook = hook_module.Hook(RecordEvent);
pub const RecordEnrichHook = hook_module.Hook(RecordEnrichEvent);
pub const CollectionHook = hook_module.Hook(CollectionEvent);

/// The names of Go in snake case. Bind through `tools/hook.zig`, with `TaggedHook` for tags.
pub const Hooks = struct {
    on_settings_reload: SettingsReloadHook,
    on_bootstrap: BootstrapHook,
    on_bootstrap_clear: BootstrapHook,
    on_serve: ServeHook,
    on_terminate: TerminateHook,
    on_backup_create: BackupHook,
    on_backup_restore: BackupHook,
    on_mailer_send: MailerHook,
    on_mailer_record_auth_alert_send: MailerRecordHook,
    on_mailer_record_password_reset_send: MailerRecordHook,
    on_mailer_record_verification_send: MailerRecordHook,
    on_mailer_record_email_change_send: MailerRecordHook,
    on_mailer_record_otp_send: MailerRecordHook,
    on_realtime_message_send: RealtimeMessageHook,
    on_filesystem_new_writer: FilesystemNewWriterHook,
    on_filesystem_delete: FilesystemDeleteHook,
    on_model_validate: ModelHook,
    on_model_create: ModelHook,
    on_model_create_execute: ModelHook,
    on_model_after_create_success: ModelHook,
    on_model_after_create_error: ModelHook,
    on_model_update: ModelHook,
    on_model_update_execute: ModelHook,
    on_model_after_update_success: ModelHook,
    on_model_after_update_error: ModelHook,
    on_model_delete: ModelHook,
    on_model_delete_execute: ModelHook,
    on_model_after_delete_success: ModelHook,
    on_model_after_delete_error: ModelHook,
    on_record_validate: RecordHook,
    on_record_create: RecordHook,
    on_record_create_execute: RecordHook,
    on_record_after_create_success: RecordHook,
    on_record_after_create_error: RecordHook,
    on_record_update: RecordHook,
    on_record_update_execute: RecordHook,
    on_record_after_update_success: RecordHook,
    on_record_after_update_error: RecordHook,
    on_record_delete: RecordHook,
    on_record_delete_execute: RecordHook,
    on_record_after_delete_success: RecordHook,
    on_record_after_delete_error: RecordHook,
    on_record_enrich: RecordEnrichHook,
    on_collection_validate: CollectionHook,
    on_collection_create: CollectionHook,
    on_collection_create_execute: CollectionHook,
    on_collection_after_create_success: CollectionHook,
    on_collection_after_create_error: CollectionHook,
    on_collection_update: CollectionHook,
    on_collection_update_execute: CollectionHook,
    on_collection_after_update_success: CollectionHook,
    on_collection_after_update_error: CollectionHook,
    on_collection_delete: CollectionHook,
    on_collection_delete_execute: CollectionHook,
    on_collection_after_delete_success: CollectionHook,
    on_collection_after_delete_error: CollectionHook,

    pub const operations = [_]Bytes{
        "validate",       "create",               "create_execute",       "after_create_success", "after_create_error",
        "update",         "update_execute",       "after_update_success", "after_update_error",   "delete",
        "delete_execute", "after_delete_success", "after_delete_error",
    };

    /// With the system hooks. `hooks` must not move afterwards.
    pub fn init(hooks: *Hooks, gpa: Allocator, io: std.Io) !void {
        inline for (@typeInfo(Hooks).@"struct".field_names) |name| @field(hooks, name) = .init(gpa, io);
        errdefer hooks.deinit();
        inline for (operations) |op| {
            _ = try @field(hooks, "on_model_" ++ op).bind(proxy(hooks, "record", op));
            _ = try @field(hooks, "on_model_" ++ op).bind(proxy(hooks, "collection", op));
        }
        // In the order of Go: handlers of the same priority run in the order of binding.
        try @import("settings_model.zig").bind(hooks);
        try @import("collection_model.zig").bind(hooks);
        try @import("record_model.zig").bind(hooks);
        try @import("record_model_superusers.zig").bind(hooks);
        try @import("external_auth_model.zig").bind(hooks);
        try @import("mfa_model.zig").bind(hooks);
        try @import("otp_model.zig").bind(hooks);
        try @import("auth_origin_model.zig").bind(hooks);
    }

    pub fn deinit(hooks: *Hooks) void {
        inline for (@typeInfo(Hooks).@"struct".field_names) |name| @field(hooks, name).deinit();
    }
};

/// Triggers `hook` with `final` as the last handler, which is Go's function argument of Trigger.
pub fn trigger(
    hook: anytype,
    arena: Allocator,
    event: anytype,
    tags: []const Bytes,
    context: anytype,
    comptime final: fn (@TypeOf(context), @TypeOf(event)) anyerror!void,
) anyerror!void {
    const Chain = std.meta.Child(@TypeOf(hook)).Chain;
    const Last = struct {
        fn call(ptr: ?*anyopaque, e: @TypeOf(event), _: *Chain) anyerror!void {
            const held: *@TypeOf(context) = @ptrCast(@alignCast(ptr.?));
            return final(held.*, e);
        }
    };
    var held = context;
    return hook.trigger(arena, event, tags, &.{.{ .call = Last.call, .ctx = &held }});
}

/// The system handler of a model hook that runs the hook of records or collections around the rest.
fn proxy(hooks: *Hooks, comptime kind: Bytes, comptime op: Bytes) ModelHook.Handler {
    const is_record = comptime std.mem.eql(u8, kind, "record");
    const Event = if (is_record) RecordEvent else CollectionEvent;
    const Impl = struct {
        const Next = struct { model_event: *ModelEvent, chain: *ModelHook.Chain };

        fn call(ptr: ?*anyopaque, me: *ModelEvent, chain: *ModelHook.Chain) anyerror!void {
            if (!std.mem.eql(u8, @tagName(me.model), kind)) return chain.next();
            const all: *Hooks = @ptrCast(@alignCast(ptr.?));
            var event: Event = undefined;
            event.app = me.app;
            event.arena = me.arena;
            event.type = me.type;
            event.failure = me.failure;
            event.err = me.err;
            @field(event, kind) = @field(me.model, kind);
            const tags = try me.model.tags(me.arena);
            defer toModel(me, &event);
            try trigger(&@field(all, "on_" ++ kind ++ "_" ++ op), me.arena, &event, tags, Next{ .model_event = me, .chain = chain }, next);
        }

        fn next(n: Next, event: *Event) anyerror!void {
            toModel(n.model_event, event);
            defer fromModel(event, n.model_event);
            return n.chain.next();
        }

        // What a handler changed goes to the other event, as with Go's sync functions. A record of a model
        // event is left as it is, as in Go; a collection is taken over both ways.
        fn toModel(me: *ModelEvent, event: *const Event) void {
            me.app = event.app;
            me.type = event.type;
            me.err = event.err;
            if (!is_record) me.model = .{ .collection = event.collection };
        }

        fn fromModel(event: *Event, me: *const ModelEvent) void {
            event.app = me.app;
            event.type = me.type;
            event.err = me.err;
            if (!is_record and me.model == .collection) event.collection = me.model.collection;
        }
    };
    return .{ .id = system_hook_id ++ kind, .priority = -99, .ctx = hooks, .call = Impl.call };
}

fn initAndDeinit(gpa: Allocator) !void {
    var hooks: Hooks = undefined;
    try hooks.init(gpa, std.testing.io);
    hooks.deinit();
}

test "the hooks free everything when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, initAndDeinit, .{});
}
