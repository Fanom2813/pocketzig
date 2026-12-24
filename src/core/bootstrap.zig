// Partial port of: core/base.go (Bootstrap, ClearBootstrap, initDataDB, initAuxDB, Restart and the triggers of
// OnServe and OnTerminate. Missing: the app migrations, which the program that has them runs)
//! The life of an app: `bootstrap`, `serve`, then `deinit`, `terminate` or `restart`.
const std = @import("std");
const App = @import("App.zig");
const Pool = @import("../db/Pool.zig");
const LogWriter = @import("log_printer.zig").LogWriter;
const settings_query = @import("settings_query.zig");
const system = @import("../migrations/system.zig");
const base = @import("base.zig");
const events = @import("events.zig");
const http = @import("../tools/filesystem/s3/http.zig");
const backup_create = @import("backup_create.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// LocalTempDirName.
pub const temp_dir_name = backup_create.temp_dir_name;

const flush_id = "__pbAppLoggerFlushBeforeStop__";

pub const Options = struct {
    pool: Pool.Options = .{},
    /// Encrypts the stored settings. Borrowed for as long as the app.
    encryption_key: Bytes = "",
    dev: bool = false,
    /// What S3 is sent with.
    http: ?http.Client = null,
    /// Replaces the process with a fresh one.
    restart: ?App.Restart = null,
    /// Binds the hooks of the program, before OnBootstrap.
    bind: ?*const fn (App) anyerror!void = null,
};

/// An app that is ready to serve, with the task that writes its logs.
pub const Bootstrapped = struct {
    app: App,
    logger: *LogWriter,

    /// ClearBootstrap: stops the jobs, writes the logs that are left and closes the databases. Nothing of
    /// the app is left.
    pub fn deinit(b: Bootstrapped) void {
        clear(b.app);
        b.logger.deinit();
        b.app.close();
    }

    /// OnTerminate, then `deinit`, also when a handler fails or does not call next.
    pub fn terminate(b: Bootstrapped) void {
        var arena: std.heap.ArenaAllocator = .init(b.app.shared.gpa);
        defer arena.deinit();
        var event: events.TerminateEvent = .{ .app = b.app, .arena = arena.allocator() };
        events.trigger(&b.app.hooks().on_terminate, arena.allocator(), &event, &.{}, {}, struct {
            fn done(_: void, _: *events.TerminateEvent) anyerror!void {}
        }.done) catch |err| std.log.warn("OnTerminate failed: {t}", .{err});
        b.deinit();
    }
};

/// The hooks of OnBootstrapClear, which stop the jobs.
fn clear(app: App) void {
    var arena: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer arena.deinit();
    var event: events.BootstrapEvent = .{ .app = app, .arena = arena.allocator() };
    events.trigger(&app.hooks().on_bootstrap_clear, arena.allocator(), &event, &.{}, {}, struct {
        fn done(_: void, _: *events.BootstrapEvent) anyerror!void {}
    }.done) catch |err| std.log.warn("OnBootstrapClear failed: {t}", .{err});
    // Also when a handler failed or did not call next: nothing may run on a closed app.
    app.shared.notify.stop(app.io());
    app.cron().stop();
    app.cron().wait();
}

/// Opens the databases of `data_dir`, which is created when missing, runs the system migrations and
/// loads the collections and the settings, all inside OnBootstrap. `gpa` must be thread safe.
pub fn bootstrap(gpa: Allocator, io: std.Io, data_dir: Bytes, options: Options) !Bootstrapped {
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    const app = try App.open(gpa, io, data_dir, options.pool);
    errdefer app.close();
    app.shared.encryption_key = options.encryption_key;
    app.shared.http = options.http;
    app.shared.restart = options.restart;
    // Before the settings are read, which configure it.
    const logger = try LogWriter.init(app, .{ .dev = options.dev });
    errdefer logger.deinit();
    app.shared.logger = logger;
    _ = try app.hooks().on_terminate.bind(.{ .id = flush_id, .priority = -999, .ctx = logger, .call = flushLogs });
    if (options.bind) |bindUser| try bindUser(app);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var event: events.BootstrapEvent = .{ .app = app, .arena = arena.allocator() };
    errdefer clear(app);
    try events.trigger(&app.hooks().on_bootstrap, arena.allocator(), &event, &.{}, {}, load);

    try logger.start();
    @import("notify_watcher.zig").start(app);
    return .{ .app = app, .logger = logger };
}

fn load(_: void, e: *events.BootstrapEvent) anyerror!void {
    _ = try system.run(e.app, e.arena, &.{});
    try e.app.reloadCollections();
    try settings_query.reload(e.app, e.arena);
    // Leftovers, if any.
    const temp = try std.fs.path.join(e.arena, &.{ e.app.shared.data_dir, temp_dir_name });
    std.Io.Dir.cwd().deleteTree(e.app.io(), temp) catch {};
}

fn flushLogs(context: ?*anyopaque, _: *events.TerminateEvent, chain: *events.TerminateHook.Chain) anyerror!void {
    const logger: *LogWriter = @ptrCast(@alignCast(context.?));
    logger.flush();
    try chain.next();
}

/// OnServe: the jobs start, and `start`, which the server supplies, runs after the handlers.
pub fn serve(
    app: App,
    arena: Allocator,
    context: anytype,
    comptime start: fn (@TypeOf(context), *events.ServeEvent) anyerror!void,
) !void {
    var event: events.ServeEvent = .{ .app = app, .arena = arena };
    errdefer {
        app.cron().stop();
        app.cron().wait();
    }
    try events.trigger(&app.hooks().on_serve, arena, &event, &.{}, context, start);
}

/// Restart: OnTerminate, then the process is replaced. The databases stay open for the replacement to close,
/// so that the app goes on when it fails.
pub fn restart(app: App, arena: Allocator) !void {
    if (app.shared.restart == null) return error.RestartUnsupported;
    var event: events.TerminateEvent = .{ .app = app, .arena = arena, .is_restart = true };
    // Not `hasStarted`, which is true only once the first tick is due.
    const serving = app.cron().ticker != null;
    errdefer if (serving) app.cron().start() catch |err| std.log.warn("Failed to restart the cron: {t}", .{err});
    try events.trigger(&app.hooks().on_terminate, arena, &event, &.{}, {}, struct {
        fn replace(_: void, e: *events.TerminateEvent) anyerror!void {
            e.app.cron().stop();
            try e.app.shared.restart.?(e.app.io());
        }
    }.replace);
}

const testing = std.testing;
const collections = @import("collections.zig");
const TestApp = @import("test_app.zig").TestApp;

fn rows(arena: Allocator, app: App, aux: bool, sql: Bytes) ![]const Bytes {
    var lease = if (aux) try app.auxReader() else try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare(sql);
    defer statement.finish();
    var result: std.ArrayList(Bytes) = .empty;
    while (try statement.step()) try result.append(arena, try arena.dupe(u8, statement.column(0).text));
    return result.items;
}

fn expectRows(expected: []const Bytes, actual: []const Bytes) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expectEqualStrings(e, a);
}

test "an empty directory becomes PocketBase's database, and opening it again changes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/pb_data", .{tmp.sub_path});
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reference = try TestApp.init();
    defer reference.deinit();

    for (0..2) |_| {
        const b = try bootstrap(testing.allocator, testing.io, dir, .{ .pool = .{ .max_readers = 2 } });
        defer b.deinit();
        const app = b.app;
        try expectRows(&.{
            "1640988000_aux_init.go",
            "1640988000_init.go",
            "1717233556_v0.23_migrate.go",
            "1717233557_v0.23_migrate2.go",
            "1717233558_v0.23_migrate3.go",
            "1717233559_v0.23_migrate4.go",
            "1763020353_update_default_auth_alert_templates.go",
            "1778828400_normalize_indexes.go",
        }, try rows(arena, app, false, "SELECT file FROM _migrations ORDER BY file"));
        try expectRows(&.{ "_authOrigins", "_collections", "_externalAuths", "_mfas", "_migrations", "_otps", "_params", "_superusers", "users" }, try rows(arena, app, false, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name"));
        try expectRows(&.{"_logs"}, try rows(arena, app, true, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"));
        try expectRows(&.{ "idx_logs_created_hour", "idx_logs_level", "idx_logs_message" }, try rows(arena, app, true, "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%' ORDER BY name"));
        try expectRows(&.{"settings"}, try rows(arena, app, false, "SELECT id FROM _params"));

        // The system collections have the ids, fields and indexes of the ones in PocketBase's test data.
        for ([_]Bytes{ "_mfas", "_otps", "_externalAuths", "_authOrigins", "_superusers" }) |name| {
            const own = try collections.findByNameOrId(app, arena, name);
            const theirs = try collections.findByNameOrId(reference.app, arena, name);
            try testing.expectEqualStrings(theirs.id, own.id);
            try testing.expect(own.system);
            try testing.expectEqualStrings(try fieldList(arena, theirs), try fieldList(arena, own));
            try testing.expectEqual(theirs.indexes.items.len, own.indexes.items.len);
            // The test data keeps the layout, table names and index names of older versions.
            for (theirs.indexes.items, own.indexes.items) |e, a| {
                try testing.expectEqualStrings(try rebuilt(arena, e, name), try rebuilt(arena, a, name));
            }
        }
        const superusers = try collections.findByNameOrId(app, arena, "_superusers");
        try testing.expect((try superusers.getIndex(arena, "idx_tokenKey_pbc_3142635823")).len > 0);
        try testing.expect((try superusers.getIndex(arena, "idx_email_pbc_3142635823")).len > 0);
        const users = try collections.findByNameOrId(app, arena, "users");
        try testing.expectEqualStrings("_pb_users_auth_", users.id);
        try testing.expectEqual(86400, (try collections.findByNameOrId(app, arena, "_superusers")).auth.auth_token.duration);
    }
}

fn rebuilt(arena: Allocator, sql: Bytes, table_name: Bytes) !Bytes {
    const dbutils = @import("../tools/dbutils.zig");
    var index = try dbutils.parseIndex(arena, sql);
    index.table_name = table_name;
    index.index_name = "i";
    return index.build(arena);
}

/// "name:type:id" of each field, in the order of the names.
fn fieldList(arena: Allocator, c: *const @import("Collection.zig")) !Bytes {
    var all: std.ArrayList(Bytes) = .empty;
    for (c.fields.items()) |*f| {
        switch (f.*) {
            inline else => |*own| try all.append(arena, try arena.print("{s}:{t}:{s}", .{ own.name, f.*, own.id })),
        }
    }
    std.mem.sort(Bytes, all.items, {}, struct {
        fn less(_: void, a: Bytes, b: Bytes) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return std.mem.join(arena, " ", all.items);
}

test "the test data needs no migration" {
    var t = try TestApp.init();
    defer t.deinit();
    const applied = try system.run(t.app, t.arena.allocator(), &.{});
    try testing.expectEqual(0, applied.len);
}


const Order = struct {
    var seen: [16]u8 = undefined;
    var len: usize = 0;
    var fail_restart = false;

    fn note(c: u8) void {
        seen[len] = c;
        len += 1;
    }

    fn take() Bytes {
        defer len = 0;
        return seen[0..len];
    }

    fn bindAll(app: App) !void {
        _ = try app.hooks().on_bootstrap.bind(.{ .call = onBootstrap });
        _ = try app.hooks().on_serve.bind(.{ .call = onServe });
        _ = try app.hooks().on_terminate.bind(.{ .call = onTerminate });
        _ = try app.hooks().on_bootstrap_clear.bind(.{ .call = onClear });
    }

    fn onBootstrap(_: ?*anyopaque, e: *events.BootstrapEvent, chain: *events.BootstrapHook.Chain) anyerror!void {
        // Nothing is loaded before, all of it after.
        if (e.app.shared.cache.published.current.raw == null) note('b');
        try chain.next();
        note('B');
    }
    fn onServe(_: ?*anyopaque, e: *events.ServeEvent, chain: *events.ServeHook.Chain) anyerror!void {
        // Before the cron, whose handler comes last.
        note(if (e.app.cron().ticker != null) '!' else 's');
        try chain.next();
    }
    fn onTerminate(_: ?*anyopaque, e: *events.TerminateEvent, chain: *events.TerminateHook.Chain) anyerror!void {
        note(if (e.is_restart) 'r' else 't');
        try chain.next();
    }
    fn onClear(_: ?*anyopaque, _: *events.BootstrapEvent, chain: *events.BootstrapHook.Chain) anyerror!void {
        note('c');
        try chain.next();
    }
    fn start(_: void, e: *events.ServeEvent) anyerror!void {
        note(if (e.app.cron().ticker != null) 'S' else '!');
    }
    fn replace(_: std.Io) anyerror!void {
        note('x');
        if (fail_restart) return error.Exec;
    }
};

test "the life of an app: hooks in order, the jobs, restart and a stop that leaves nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    Order.len = 0;
    const b = try bootstrap(testing.allocator, testing.io, dir, .{ .bind = Order.bindAll, .restart = Order.replace });
    {
        // A failed expectation must still stop the tasks of the app.
        errdefer b.deinit();
        try testing.expectEqualStrings("bB", Order.take());
        const list = try b.app.cron().list(arena.allocator());
        defer for (list) |job| job.release();
        try testing.expectEqual(base.jobs.len, list.len);
        for (base.jobs, list) |expected, job| {
            try testing.expectEqualStrings(expected.id, job.id);
            try testing.expectEqualStrings(expected.schedule, job.expression);
            // Every job runs on an empty app.
            job.run();
        }
        try testing.expect(b.app.cron().ticker == null);
        try serve(b.app, arena.allocator(), {}, Order.start);
        try testing.expectEqualStrings("sS", Order.take());

        Order.fail_restart = true;
        try testing.expectError(error.Exec, restart(b.app, arena.allocator()));
        try testing.expect(b.app.cron().ticker != null);
        Order.fail_restart = false;
        try restart(b.app, arena.allocator());
        try testing.expectEqualStrings("rxrx", Order.take());
    }
    b.terminate();
    try testing.expectEqualStrings("tc", Order.take());
}

fn openAndClose(gpa: Allocator, dir: Bytes) !void {
    const b = try bootstrap(gpa, testing.io, dir, .{});
    defer b.deinit();
    // The stop only logs what its hooks fail with, so their one allocation is made here.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var event: events.BootstrapEvent = .{ .app = b.app, .arena = arena.allocator() };
    try events.trigger(&b.app.hooks().on_bootstrap_clear, arena.allocator(), &event, &.{}, {}, struct {
        fn done(_: void, _: *events.BootstrapEvent) anyerror!void {}
    }.done);
}

test "bootstrap frees everything when an allocation fails" {
    var t = try TestApp.init();
    defer t.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, openAndClose, .{t.app.shared.data_dir});
}
