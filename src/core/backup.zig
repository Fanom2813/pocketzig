// Ported from: core/backup.go
//! The name of a backup, the filesystem that keeps them, and the job that makes them on a schedule.
const std = @import("std");
const inflector = @import("../tools/inflector.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const Filesystem = @import("../tools/filesystem/Filesystem.zig");
const events = @import("events.zig");
const backup_create = @import("backup_create.zig");
const system_alert = @import("system_alert.zig");
const App = @import("App.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const local_dir_name = "backups";
pub const job_id = "__pbAutoBackup__";
pub const auto_prefix = "@auto_pb_backup_";

/// generateBackupName, in `arena`.
pub fn generateName(app: App, arena: Allocator, prefix: Bytes, now: DateTime) !Bytes {
    const snapshot = app.settings();
    defer snapshot.release();
    var name: Bytes = try inflector.snakecase(arena, snapshot.value.meta.app_name);
    name = name[0..@min(name.len, 50)];
    var buffer: [48]u8 = undefined;
    const text = now.string(&buffer);
    // "2006-01-02 15:04:05.000Z" as 20060102150405.
    return arena.print("{s}{s}_{s}{s}{s}{s}{s}{s}.zip", .{
        prefix, name, text[0..4], text[5..7], text[8..10], text[11..13], text[14..16], text[17..19],
    });
}

/// NewBackupsFilesystem. Its path lives in `arena`.
pub fn newFilesystem(app: App, arena: Allocator) !Filesystem {
    const snapshot = app.settings();
    defer snapshot.release();
    const s3 = snapshot.value.backups.s3;
    if (s3.enabled) return .openS3(arena, app.shared.gpa, app.io(), app.shared.http orelse return error.NoHttpClient, .{
        .bucket = s3.bucket,
        .region = s3.region,
        .endpoint = s3.endpoint,
        .access_key = s3.access_key,
        .secret_key = s3.secret,
        .use_path_style = s3.force_path_style,
    });
    return .openLocal(app.io(), try std.fs.path.join(arena, &.{ app.shared.data_dir, local_dir_name }));
}

/// Keeps the job in step with the settings.
pub fn bind(app: App) !void {
    const Load = struct {
        fn afterBootstrap(_: ?*anyopaque, e: *events.BootstrapEvent, chain: *events.BootstrapHook.Chain) anyerror!void {
            try chain.next();
            try loadJob(e.app);
        }
        fn afterReload(_: ?*anyopaque, e: *events.SettingsReloadEvent, chain: *events.SettingsReloadHook.Chain) anyerror!void {
            try chain.next();
            try loadJob(e.app);
        }
    };
    _ = try app.hooks().on_bootstrap.bind(.{ .id = job_id, .call = Load.afterBootstrap });
    _ = try app.hooks().on_settings_reload.bind(.{ .id = job_id, .call = Load.afterReload });
}

pub fn loadJob(app: App) !void {
    const snapshot = app.settings();
    defer snapshot.release();
    const schedule = snapshot.value.backups.cron;
    if (schedule.len == 0) return app.cron().remove(job_id);
    // The settings are validated, so a bad expression was written by hand.
    app.cron().add(job_id, schedule, .{ .ctx = app.shared, .run = runJob }, null) catch |err| switch (err) {
        error.InvalidExpression => std.log.warn("[Backup cron] invalid expression {s}", .{schedule}),
        else => return err,
    };
}

fn runJob(context: ?*anyopaque) void {
    const shared: *App.Shared = @ptrCast(@alignCast(context.?));
    const app: App = .{ .shared = shared };
    autoBackup(app, DateTime.now(app.io()));
}

/// Makes a backup, then removes the automatic ones beyond `cronMaxKeep`. Failures are logged, and a
/// failed backup is mailed to the superusers.
pub fn autoBackup(app: App, now: DateTime) void {
    var arena_state: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const name = generateName(app, arena, auto_prefix, now) catch |err| {
        std.log.warn("[Backup cron] Failed to name the backup: {t}", .{err});
        return;
    };
    backup_create.createBackup(app, arena, name) catch |err| {
        std.log.warn("[Backup cron] Failed to create backup {s}: {t}", .{ name, err });
        alert(app, arena, err) catch |alert_error| {
            std.log.warn("[Backup cron] Failed to send backup error alerts for {s}: {t}", .{ name, alert_error });
        };
    };
    removeOld(app, arena) catch |err| std.log.warn("[Backup cron] Failed to remove old backups: {t}", .{err});
}

fn alert(app: App, arena: Allocator, cause: anyerror) !void {
    const details = try arena.print("Failed to create/upload automated backup. Raw error:\n{t}", .{cause});
    try system_alert.sendToAllSuperusers(app, arena, "Autobackup failure", details);
}

fn removeOld(app: App, arena: Allocator) !void {
    const max_keep = blk: {
        const snapshot = app.settings();
        defer snapshot.release();
        break :blk snapshot.value.backups.cron_max_keep;
    };
    if (max_keep <= 0) return; // no limit
    var fs = try newFilesystem(app, arena);
    defer fs.close();
    const files = try arena.dupe(Filesystem.Entry, try fs.list(arena, auto_prefix));
    const keep = std.math.cast(usize, max_keep) orelse return;
    if (keep >= files.len) return;
    std.mem.sort(Filesystem.Entry, files, {}, struct {
        fn newer(_: void, a: Filesystem.Entry, b: Filesystem.Entry) bool {
            return a.mod_time > b.mod_time;
        }
    }.newer);
    for (files[keep..]) |file| {
        fs.delete(file.key) catch |err| std.log.warn("[Backup cron] Failed to remove {s}: {t}", .{ file.key, err });
    }
}

const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;

test "backup names, the job of the settings and the limit of automatic backups" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try @import("settings_query.zig").reload(t.app, arena);
    var s = try @import("settings_query.zig").cloneCurrent(t.app, arena);
    s.meta.app_name = "test @! ";
    s.backups.cron_max_keep = 2;
    s.backups.cron = "0 1 * * *";
    t.app.shared.settings.publish(t.app.io(), try @import("settings_model.zig").Snapshot.create(t.app.shared.gpa, &s));
    try testing.expectEqualStrings("pb_backup_test_20260102030405.zip", try generateName(t.app, arena, "pb_backup_", .parse("2026-01-02 03:04:05.678Z")));

    const jobs = t.app.cron().total();
    try loadJob(t.app);
    try testing.expectEqual(jobs + 1, t.app.cron().total());

    for ([_]Bytes{ "2026-01-01 00:00:00.000Z", "2026-01-02 00:00:00.000Z", "2026-01-03 00:00:00.000Z" }) |date| {
        autoBackup(t.app, .parse(date));
    }
    var fs = try newFilesystem(t.app, arena);
    defer fs.close();
    try testing.expectEqual(2, (try fs.list(arena, auto_prefix)).len);

    s.backups.cron = "";
    t.app.shared.settings.publish(t.app.io(), try @import("settings_model.zig").Snapshot.create(t.app.shared.gpa, &s));
    try loadJob(t.app);
    try testing.expectEqual(jobs, t.app.cron().total());
}

const Alerts = struct {
    var count: usize = 0;

    fn take(_: ?*anyopaque, e: *events.MailerEvent, _: *events.MailerHook.Chain) anyerror!void {
        try testing.expect(std.mem.find(u8, e.message.subject, "system alert] Autobackup failure") != null);
        try testing.expect(std.mem.find(u8, e.message.html, "Failed to create/upload automated backup. Raw error:\nBackupInProgress") != null);
        count += 1;
    }
};

test "a failed automatic backup is mailed to every superuser" {
    var t = try TestApp.init();
    defer t.deinit();
    _ = try t.app.hooks().on_mailer_send.bind(.{ .call = Alerts.take });
    var lease = try t.app.reader();
    const superusers: usize = blk: {
        defer lease.release();
        const statement = try lease.connection.prepare("SELECT count(*) FROM _superusers");
        defer statement.finish();
        try testing.expect(try statement.step());
        break :blk @intCast(statement.column(0).integer);
    };
    t.app.shared.active_backup.store(true, .release);
    Alerts.count = 0;
    autoBackup(t.app, .parse("2026-01-02 03:04:05.000Z"));
    try testing.expect(superusers > 0);
    try testing.expectEqual(superusers, Alerts.count);
}
