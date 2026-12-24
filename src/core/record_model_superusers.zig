// Partial port of: core/record_model_superusers.go (missing: the mail hook of password resets, goes with mails)
const std = @import("std");
const events = @import("events.zig");
const db = @import("db.zig");
const record_query = @import("record_query.zig");
const collections = @import("collections.zig");
const App = @import("App.zig");
const Record = @import("Record.zig");
const RecordEvent = events.RecordEvent;
const RecordHook = events.RecordHook;
const CollectionEvent = events.CollectionEvent;
const CollectionHook = events.CollectionHook;

pub const collection_name = "_superusers";
pub const default_installer_email = "__pbinstaller@example.com";

pub fn isSuperuser(record: *const Record) bool {
    return std.mem.eql(u8, record.collection.name, collection_name);
}

const tags: []const []const u8 = &.{collection_name};

pub fn bind(hooks: *events.Hooks) !void {
    _ = try hooks.on_record_delete.bind(.{ .id = "pbSuperusersRecordDelete", .priority = -99, .tags = tags, .call = onDelete });
    for ([_]*RecordHook{ &hooks.on_record_create_execute, &hooks.on_record_update_execute }) |hook| {
        _ = try hook.bind(.{ .id = "pbSuperusersRecordSaveExec", .priority = -99, .tags = tags, .call = onSaveExecute });
    }
    for ([_]*CollectionHook{ &hooks.on_collection_create_execute, &hooks.on_collection_update_execute }) |hook| {
        _ = try hook.bind(.{ .id = "pbSuperusersCollectionSaveExec", .priority = 99, .tags = tags, .call = onCollectionSaveExecute });
    }
}

fn onDelete(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    const Run = struct {
        e: *RecordEvent,
        chain: *RecordHook.Chain,

        fn run(r: @This(), app: App) anyerror!void {
            r.e.app = app;
            const total = try record_query.countRecords(app, r.e.arena, r.e.record.collection, &.{});
            if (total == 1) {
                r.e.failure.message = "You can't delete the only existing superuser";
                return error.BadRequest;
            }
            return r.chain.next();
        }
    };
    const original = e.app;
    defer e.app = original;
    try original.runInTransaction(Run{ .e = e, .chain = chain }, Run.run);
}

fn onSaveExecute(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    try e.record.setVerified(true);
    try chain.next();

    if (e.type != .create or std.mem.eql(u8, try e.record.email(), default_installer_email)) return;
    // Failures are not those of this save. Go logs them.
    const installer = record_query.findFirstRecordByData(e.app, e.arena, e.record.collection, "email", .{ .text = default_installer_email }) catch return;
    var failure: events.Failure = .{};
    db.delete(e.app, e.arena, .{ .record = installer }, &failure) catch {};
}

fn onCollectionSaveExecute(_: ?*anyopaque, e: *CollectionEvent, chain: *CollectionHook.Chain) anyerror!void {
    const c = e.collection;
    c.name = collection_name;
    // No OAuth2, so that no superuser is made by signing in.
    c.auth.oauth2.enabled = false;
    c.auth.oauth2.providers = &.{};
    c.auth.password_auth.enabled = true;
    if (c.auth.otp.enabled) c.auth.mfa.enabled = true;
    return chain.next();
}
