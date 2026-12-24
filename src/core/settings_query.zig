// Ported from: core/settings_query.go
//! The `_params` table, and loading and saving the settings.
const std = @import("std");
const json = @import("../tools/json.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const encrypt = @import("../tools/security/encrypt.zig");
const expression = @import("../db/expression.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const settings = @import("settings_model.zig");
const App = @import("App.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// A row of `_params`. Its texts live where the caller keeps them.
pub const Param = struct {
    id: Bytes = "",
    last_saved_id: Bytes = "",
    created: DateTime = .{},
    updated: DateTime = .{},
    /// Raw JSON, or the encrypted settings.
    value: Bytes = "",

    pub fn model(p: *Param) events.Model {
        return .{ .custom = .from(p) };
    }
    pub fn tableName(_: *const Param) Bytes {
        return settings.params_table;
    }
    pub fn pk(p: *const Param) Bytes {
        return p.id;
    }
    pub fn lastSavedPk(p: *const Param) Bytes {
        return p.last_saved_id;
    }
    pub fn markAsNew(p: *Param) void {
        p.last_saved_id = "";
    }
    pub fn markAsNotNew(p: *Param) void {
        p.last_saved_id = p.id;
    }
    pub fn dbExport(p: *Param, _: App, arena: Allocator) ![]const expression.Field {
        var times: [2][48]u8 = undefined;
        return arena.dupe(expression.Field, &.{
            expression.field("id", p.id),
            expression.field("created", try arena.dupe(u8, p.created.string(&times[0]))),
            expression.field("updated", try arena.dupe(u8, p.updated.string(&times[1]))),
            expression.field("value", p.value),
        });
    }
};

/// Null when there is no such param. The texts are in `arena`.
pub fn findParam(app: App, arena: Allocator, id: Bytes) !?Param {
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare("SELECT `id`, `created`, `updated`, `value` FROM `_params` WHERE `id` = ? LIMIT 1");
    defer statement.finish();
    try statement.bind(1, .{ .text = id });
    if (!try statement.step()) return null;
    var texts: [4]Bytes = @splat("");
    for (&texts, 0..) |*text, i| switch (statement.column(i)) {
        .text, .blob => |x| text.* = try arena.dupe(u8, x),
        else => {},
    };
    return .{ .id = texts[0], .last_saved_id = texts[0], .created = .parse(texts[1]), .updated = .parse(texts[2]), .value = texts[3] };
}

/// The published settings, copied into `arena` to be edited.
pub fn cloneCurrent(app: App, arena: Allocator) !settings.Settings {
    const snapshot = app.settings();
    defer snapshot.release();
    return snapshot.value.clone(arena);
}

/// Validates and writes; the hooks then reload the app's settings.
pub fn save(app: App, arena: Allocator, s: *settings.Settings, failure: *events.Failure) !void {
    return db.save(app, arena, s.model(), failure);
}

/// ReloadSettings: publishes what is stored. Without stored settings it saves the current ones.
pub fn reload(app: App, arena: Allocator) anyerror!void {
    if (try findParam(app, arena, settings.params_key) == null) {
        var current = try cloneCurrent(app, arena);
        // Also when the row was deleted by hand after the start.
        current.markAsNew();
        var failure: events.Failure = .{};
        // It reloads again once it is saved.
        return save(app, arena, &current, &failure);
    }
    var event: events.SettingsReloadEvent = .{ .app = app, .arena = arena };
    try events.trigger(&app.hooks().on_settings_reload, arena, &event, &.{}, {}, load);
}

fn load(_: void, e: *events.SettingsReloadEvent) anyerror!void {
    const cache = &e.app.shared.settings;
    cache.loading.lockUncancelable(e.app.io());
    defer cache.loading.unlock(e.app.io());
    const param = try findParam(e.app, e.arena, settings.params_key) orelse return error.NoRows;
    var next = try cloneCurrent(e.app, e.arena);
    apply(&next, e.arena, param.value) catch |err| {
        if (err == error.OutOfMemory) return err;
        const key = e.app.shared.encryption_key;
        if (key.len == 0) return error.InvalidSettingsOrMissingEncryptionKey;
        try apply(&next, e.arena, try encrypt.decrypt(e.arena, param.value, key));
    };
    next.markAsNotNew();
    cache.publish(e.app.io(), try settings.Snapshot.create(e.app.shared.gpa, &next));
}

/// Changes `s` only when `raw` can be read as settings.
fn apply(s: *settings.Settings, arena: Allocator, raw: Bytes) !void {
    var next = s.*;
    try next.read(arena, try json.parse(arena, raw, .strict));
    s.* = next;
}

// Ported from: core/settings_query_test.go
const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;

/// TestApp.EventCalls, for the hooks these tests name.
const Calls = struct {
    create: usize = 0,
    create_execute: usize = 0,
    after_create_success: usize = 0,
    validate: usize = 0,
    update: usize = 0,
    reload: usize = 0,

    fn count(calls: *Calls, app: App) !void {
        const hooks = app.hooks();
        inline for (.{ "create", "create_execute", "after_create_success", "validate", "update" }) |name| {
            const Handler = struct {
                fn call(ptr: ?*anyopaque, _: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
                    const c: *Calls = @ptrCast(@alignCast(ptr.?));
                    @field(c, name) += 1;
                    return chain.next();
                }
            };
            _ = try @field(hooks, "on_model_" ++ name).bind(.{ .ctx = calls, .call = Handler.call });
        }
        const Reload = struct {
            fn call(ptr: ?*anyopaque, _: *events.SettingsReloadEvent, chain: *events.SettingsReloadHook.Chain) anyerror!void {
                const c: *Calls = @ptrCast(@alignCast(ptr.?));
                c.reload += 1;
                return chain.next();
            }
        };
        _ = try hooks.on_settings_reload.bind(.{ .ctx = calls, .call = Reload.call });
    }
};

fn deleteParams(app: App) !void {
    try app.exec("DELETE from _params;", &.{}, null);
}

fn setAppName(app: App, arena: Allocator, name: Bytes) !void {
    var s = try cloneCurrent(app, arena);
    s.meta.app_name = name;
    app.shared.settings.publish(app.io(), try settings.Snapshot.create(app.shared.gpa, &s));
}

fn expectAppName(app: App, expected: Bytes) !void {
    const snapshot = app.settings();
    defer snapshot.release();
    try testing.expectEqualStrings(expected, snapshot.value.meta.app_name);
}

test "TestReloadSettings" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try reload(t.app, arena);
    var calls: Calls = .{};
    try calls.count(t.app);
    try deleteParams(t.app);

    // The new settings are saved.
    try setAppName(t.app, arena, "test_name_after_delete");
    calls = .{};
    try reload(t.app, arena);
    try testing.expectEqual(Calls{ .create = 1, .create_execute = 1, .after_create_success = 1, .validate = 1, .reload = 1 }, calls);
    var param = (try findParam(t.app, arena, "settings")).?;
    try testing.expect(std.mem.find(u8, param.value, "test_name_after_delete") != null);

    // The stored entry changes; a reload writes nothing.
    param.value = "{\"meta\": {\"appName\":\"test_name_after_update\"}}";
    var failure: events.Failure = .{};
    try db.save(t.app, arena, param.model(), &failure);
    for (0..2) |_| {
        calls = .{};
        try reload(t.app, arena);
        try testing.expectEqual(Calls{ .reload = 1 }, calls);
    }
    try expectAppName(t.app, "test_name_after_update");
}

test "TestReloadSettingsWithEncryption" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try reload(t.app, arena);
    t.app.shared.encryption_key = &@as([32]u8, @splat('a'));
    var calls: Calls = .{};
    try calls.count(t.app);
    try deleteParams(t.app);

    try setAppName(t.app, arena, "test_name_after_delete");
    calls = .{};
    try reload(t.app, arena);
    try testing.expectEqual(Calls{ .create = 1, .create_execute = 1, .after_create_success = 1, .validate = 1, .reload = 1 }, calls);
    var param = (try findParam(t.app, arena, "settings")).?;
    try testing.expect(param.value.len > 0 and std.mem.find(u8, param.value, "test_name") == null);

    var changed = try cloneCurrent(t.app, arena);
    changed.meta.app_name = "test_name_after_update";
    var failure: events.Failure = .{};
    try save(t.app, arena, &changed, &failure);

    calls = .{};
    try reload(t.app, arena);
    try testing.expectEqual(Calls{ .reload = 1 }, calls);
    param = (try findParam(t.app, arena, "settings")).?;
    try testing.expect(param.value.len > 0 and std.mem.find(u8, param.value, "test_name") == null);
    try expectAppName(t.app, "test_name_after_update");

    // Without the key the stored settings can not be read.
    t.app.shared.encryption_key = "";
    try testing.expectError(error.InvalidSettingsOrMissingEncryptionKey, reload(t.app, arena));
    try expectAppName(t.app, "test_name_after_update");
}
