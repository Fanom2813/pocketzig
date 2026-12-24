// Partial port of: core/base.go (registerBaseHooks, initLogger's and the database's cron jobs, and the jobs of
// mfa_model.go and otp_model.go. Missing: the hooks and fields of the features that are not ported)
//! What every app does by itself: PocketBase's jobs, and the cron that starts with serving and stops with
//! the app.
const std = @import("std");
const DateTime = @import("../tools/types/DateTime.zig");
const events = @import("events.zig");
const backup = @import("backup.zig");
const log_printer = @import("log_printer.zig");
const mfa_query = @import("mfa_query.zig");
const otp_query = @import("otp_query.zig");
const App = @import("App.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const cron_start_id = "__pbCronStart__";
pub const cron_stop_id = "__pbCronStop__";

pub const Job = struct { id: Bytes, schedule: Bytes, run: *const fn (?*anyopaque) void };

/// In the order PocketBase registers them, which the list of the API keeps.
pub const jobs = [_]Job{
    .{ .id = "__pbDBOptimize__", .schedule = "0 */12 * * *", .run = optimize },
    .{ .id = "__pbMFACleanup__", .schedule = "0 * * * *", .run = cleanMfas },
    .{ .id = "__pbOTPCleanup__", .schedule = "0 * * * *", .run = cleanOtps },
    .{ .id = "__pbLogsCleanup__", .schedule = "0 */6 * * *", .run = cleanLogs },
};

/// Adds the jobs and binds the system hooks of the life cycle.
pub fn bind(app: App) !void {
    for (jobs) |job| try app.cron().add(job.id, job.schedule, .{ .ctx = app.shared, .run = job.run }, null);
    const System = struct {
        fn startCron(_: ?*anyopaque, e: *events.ServeEvent, chain: *events.ServeHook.Chain) anyerror!void {
            try e.app.cron().start();
            try chain.next();
        }
        fn stopCron(_: ?*anyopaque, e: *events.BootstrapEvent, chain: *events.BootstrapHook.Chain) anyerror!void {
            e.app.cron().stop();
            e.app.cron().wait();
            try chain.next();
        }
    };
    _ = try app.hooks().on_serve.bind(.{ .id = cron_start_id, .priority = 999, .call = System.startCron });
    _ = try app.hooks().on_bootstrap_clear.bind(.{ .id = cron_stop_id, .priority = 999, .call = System.stopCron });
    try backup.bind(app);
}

fn appOf(context: ?*anyopaque) App {
    const shared: *App.Shared = @ptrCast(@alignCast(context.?));
    return .{ .shared = shared };
}

fn optimize(context: ?*anyopaque) void {
    const app = appOf(context);
    // The default mask and 0x10000, to check all tables and not only those queried recently.
    for ([_]Bytes{ "PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA optimize=0x1fffe" }) |sql| {
        app.exec(sql, &.{}, null) catch |err| std.log.warn("Failed to run periodic {s} for the main DB: {t}", .{ sql, err });
        app.auxExec(sql, &.{}, null) catch |err| std.log.warn("Failed to run periodic {s} for the auxiliary DB: {t}", .{ sql, err });
    }
}

fn cleanLogs(context: ?*anyopaque) void {
    const app = appOf(context);
    var arena: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer arena.deinit();
    log_printer.cleanup(app, arena.allocator(), &app.shared.logs_deleted) catch |err| {
        std.log.warn("Failed to delete old logs: {t}", .{err});
    };
}

fn cleanMfas(context: ?*anyopaque) void {
    const app = appOf(context);
    var arena: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer arena.deinit();
    mfa_query.deleteExpired(app, arena.allocator(), DateTime.now(app.io())) catch |err| {
        std.log.warn("Failed to delete expired MFA sessions: {t}", .{err});
    };
}

fn cleanOtps(context: ?*anyopaque) void {
    const app = appOf(context);
    var arena: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer arena.deinit();
    otp_query.deleteExpired(app, arena.allocator(), DateTime.now(app.io())) catch |err| {
        std.log.warn("Failed to delete expired OTP sessions: {t}", .{err});
    };
}
