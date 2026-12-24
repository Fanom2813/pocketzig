// Partial port of: core/base.go (missing: the hooks outside core/events.zig, mailer, filesystem,
// the other options of the config; they come with their features)
// Ported from: core/db_tx.go
//! The app: a handle that is passed by value. In a transaction it is another handle on the same `Shared`,
//! and everything that reads or writes goes to the transaction.
const std = @import("std");
const Pool = @import("../db/Pool.zig");
const sqlite = @import("../db/sqlite.zig");
const DbValue = @import("../db/value.zig").Value;
const collections_module = @import("collections.zig");
const settings_model = @import("settings_model.zig");
const backup_create = @import("backup_create.zig");
const notify_watcher = @import("notify_watcher.zig");
const Cron = @import("../tools/cron.zig").Cron;
const events = @import("events.zig");
const http = @import("../tools/filesystem/s3/http.zig");
const Broker = @import("../tools/subscriptions/Broker.zig");
const ThumbQueue = @import("../tools/filesystem/ThumbQueue.zig");
const db = @import("db.zig");
const Hooks = events.Hooks;
const Failure = events.Failure;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

const Marks = @import("Marks.zig");

const App = @This();

pub const Store = @import("../tools/store.zig").Store(*Entry);

/// A reader may still hold the value after another request replaces its key.
pub const Entry = struct {
    refs: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator,
    value: @import("../tools/json.zig").Value = .null,

    pub fn init(gpa: Allocator) !*Entry {
        const entry = try gpa.create(Entry);
        entry.* = .{ .arena = .init(gpa) };
        return entry;
    }

    pub fn retain(entry: *Entry) void {
        _ = entry.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(entry: *Entry) void {
        if (entry.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = entry.arena.child_allocator;
        entry.arena.deinit();
        gpa.destroy(entry);
    }
};

pub fn store(app: App) *Store {
    return &app.shared.store;
}

/// What lives as long as the server.
pub const Shared = struct {
    gpa: Allocator,
    io: Io,
    /// Owned.
    data_dir: Bytes,
    data: *Pool,
    aux: *Pool,
    cache: collections_module.Cache = .{},
    hooks: Hooks,
    /// The published settings: the defaults until `settings_query.reload`.
    settings: settings_model.Cache,
    /// The key of the stored settings, or empty. Borrowed: it must live as long as the app.
    encryption_key: Bytes = "",
    /// What S3 is sent with, set by whoever starts the server. Without it S3 fails with error.NoHttpClient.
    /// What it points to must live as long as the app.
    http: ?http.Client = null,
    /// The clients of the realtime connections.
    subscriptions: Broker,
    /// How thumbs are made; its limits are the PB_THUMBS_ variables, set by whoever starts the server.
    thumbs: ThumbQueue = .{},
    /// The jobs of the app; started by `bootstrap.serve`.
    cron: Cron,
    store: Store,
    encryption_env: Bytes = "",
    /// Replaces the process with a fresh one, after a restore. Filled in by the program.
    restart: ?Restart = null,
    /// Borrowed while bootstrapped. Jobs stop before the writer is freed.
    logger: ?*@import("log_printer.zig").LogWriter = null,
    /// Set while a backup is made or restored.
    active_backup: std.atomic.Value(bool) = .init(false),
    /// What the running backup needs to hear from the filesystem.
    backup_watch: backup_create.Watch = .{},
    /// For the log cleanup job, which vacuums after many deletes.
    logs_deleted: std.atomic.Value(i64) = .init(0),
    /// Tells and hears of changes by other processes; `bootstrap` starts it.
    notify: notify_watcher.State = .{},
    /// What the scripts free when they were idle for long. Called each minute.
    idle_scripts: IdleWork = .{},
    /// Gives memory that is free back to the system, which the allocator does only while it is used. Called each minute.
    return_memory: ?*const fn () void = null,
    /// What sign-in remembers for a short time.
    marks: Marks = .{},
    /// Go's IsDev, set by whoever starts the server.
    dev: bool = false,
    /// What fetches an address that a user chose (the avatar of an OAuth2 account). Set by whoever starts the
    /// server: it must refuse loopback, private, link local and multicast addresses. Without it nothing is fetched.
    safe_http: ?http.Client = null,
    /// The stylesheet of the Admin UI, a file under `/_/`, for the pages of the sign-in redirect. "" without the UI.
    ui_stylesheet: Bytes = "",
};

pub const IdleWork = struct {
    mutex: Io.Mutex = .init,
    context: ?*anyopaque = null,
    run: ?*const fn (context: *anyopaque) void = null,

    /// Waits for a call that runs, so what `context` had may be freed afterwards.
    pub fn set(work: *IdleWork, io_: Io, context: ?*anyopaque, run: ?*const fn (*anyopaque) void) void {
        work.mutex.lockUncancelable(io_);
        defer work.mutex.unlock(io_);
        work.context = context;
        work.run = run;
    }

    pub fn call(work: *IdleWork, io_: Io) void {
        work.mutex.lockUncancelable(io_);
        defer work.mutex.unlock(io_);
        if (work.run) |run| run(work.context.?);
    }
};

pub const Restart = *const fn (io: Io) anyerror!void;

shared: *Shared,
isolated_hooks: ?*Hooks = null,
/// Go's UnsafeWithoutHooks, scoped to the app copy used by RecordUpsert.drySubmit.
without_hooks: bool = false,
tx: ?*Pool.Transaction = null,
aux_tx: ?*Pool.Transaction = null,
/// The innermost open transaction, which the after hooks wait for, and the app around it.
current: ?*Pool.Transaction = null,
outer: ?*const App = null,
/// The collections as the data transaction sees them, once it changed them.
tx_collections: ?*?*collections_module.Snapshot = null,
/// Where a transaction of this app writes what its "after" hooks failed with. The model hooks set it to the
/// failure of the save or delete.
report: ?*Failure = null,
/// What the "after" hooks of the innermost transaction failed with.
after_errors: ?*AfterErrors = null,

/// The joined messages of failed "after" hooks.
pub const AfterErrors = struct {
    /// In `arena`, which is the one of the last event that added to it.
    message: Bytes = "",
    arena: ?Allocator = null,
    /// The first ApiError that one of them threw, in the arena of its event.
    api: ?*const @import("../tools/router/ApiError.zig") = null,

    pub fn add(errors: *AfterErrors, arena: Allocator, message: Bytes) Allocator.Error!void {
        const before = errors.message;
        errors.message = if (before.len == 0)
            try std.mem.concat(arena, u8, &.{ "transaction afterFunc errors: ", message })
        else
            try std.mem.concat(arena, u8, &.{ before, "\n", message });
        errors.arena = arena;
    }
};

/// Opens data.db and auxiliary.db of `data_dir`, which must exist. `gpa` must be thread safe.
pub fn open(gpa: Allocator, io_: Io, data_dir: Bytes, options: Pool.Options) !App {
    const shared = try gpa.create(Shared);
    errdefer gpa.destroy(shared);
    const dir = try gpa.dupe(u8, data_dir);
    errdefer gpa.free(dir);
    const data = try openPool(gpa, io_, dir, "data.db", options);
    errdefer data.deinit();
    var aux_options = options;
    aux_options.idle_readers = 3; // DefaultAuxMaxIdleConns
    const aux = try openPool(gpa, io_, dir, "auxiliary.db", aux_options);
    errdefer aux.deinit();
    var cache = try settings_model.Cache.init(gpa);
    errdefer cache.deinit();
    shared.* = .{ .gpa = gpa, .io = io_, .data_dir = dir, .data = data, .aux = aux, .hooks = undefined, .settings = cache, .cron = .init(gpa, io_), .store = .init(gpa, io_), .subscriptions = .init(gpa, io_) };
    try shared.hooks.init(gpa, io_);
    errdefer shared.hooks.deinit();
    // The binds below add jobs.
    errdefer shared.store.deinit();
    errdefer shared.cron.deinit();
    try backup_create.bind(shared);
    // As in PocketBase, every app has its jobs and system hooks, started or not.
    try @import("base.zig").bind(.{ .shared = shared });
    try notify_watcher.bind(shared);
    return .{ .shared = shared };
}

fn openPool(gpa: Allocator, io_: Io, dir: Bytes, name: Bytes, options: Pool.Options) !*Pool {
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    return Pool.init(gpa, io_, path, options);
}

/// Every record, lease and snapshot must be given back first.
pub fn close(app: App) void {
    const shared = app.shared;
    const gpa = shared.gpa;
    shared.notify.stop(shared.io);
    // Waits for the running jobs, which use everything below.
    shared.store.deinit();
    shared.cron.deinit();
    shared.hooks.deinit();
    // The auth states of the clients hold snapshots of the collections.
    shared.subscriptions.deinit();
    shared.cache.publish(shared.io, null);
    shared.thumbs.deinit(shared.gpa);
    shared.marks.deinit(shared.gpa);
    shared.settings.deinit();
    shared.data.deinit();
    shared.aux.deinit();
    gpa.free(shared.data_dir);
    gpa.destroy(shared);
}

pub fn hooks(app: App) *Hooks {
    return app.isolated_hooks orelse &app.shared.hooks;
}

/// Like Go's initHooks, without model proxies or application handlers.
pub fn unsafeWithoutHooks(app: App, arena: Allocator) !App {
    var copy = app;
    const empty = try arena.create(Hooks);
    inline for (@typeInfo(Hooks).@"struct".field_names) |name| @field(empty, name) = .init(arena, app.io());
    copy.isolated_hooks = empty;
    return copy;
}

pub fn cron(app: App) *Cron {
    return &app.shared.cron;
}

pub fn isTransactional(app: App) bool {
    return app.current != null;
}

pub fn io(app: App) Io {
    return app.shared.io;
}

/// The settings as they are now. `release` the snapshot; a request takes it once and keeps it.
pub fn settings(app: App) *settings_model.Snapshot {
    return app.shared.settings.acquire();
}

/// A connection for reading: the one of the transaction, or one of the pool until `release`.
pub const Lease = struct {
    connection: *sqlite.Connection,
    pool: ?*Pool,

    pub fn release(self: *Lease) void {
        if (self.pool) |pool| pool.release(self.connection);
    }
};

pub fn reader(app: App) !Lease {
    return lease(app.shared.data, app.tx);
}

pub fn auxReader(app: App) !Lease {
    return lease(app.shared.aux, app.aux_tx);
}

fn lease(pool: *Pool, tx: ?*Pool.Transaction) !Lease {
    if (tx) |t| return .{ .connection = t.connection(), .pool = null };
    return .{ .connection = try pool.acquire(), .pool = pool };
}

/// One write on the data database: in the transaction, or on its own with the lock retries.
pub fn exec(app: App, sql: Bytes, values: []const DbValue, diagnostic: ?*sqlite.Diagnostic) !void {
    return execOn(app.shared.data, app.tx, sql, values, diagnostic);
}

pub fn auxExec(app: App, sql: Bytes, values: []const DbValue, diagnostic: ?*sqlite.Diagnostic) !void {
    return execOn(app.shared.aux, app.aux_tx, sql, values, diagnostic);
}

fn execOn(pool: *Pool, current: ?*Pool.Transaction, sql: Bytes, values: []const DbValue, diagnostic: ?*sqlite.Diagnostic) !void {
    const tx = current orelse {
        _ = try pool.write(sql, values, diagnostic);
        return;
    };
    tx.exec(sql, values) catch |err| {
        if (diagnostic) |d| d.* = tx.connection().last_error;
        return err;
    };
}

/// The cached collections, loaded on first use. `release` the snapshot; a request takes it once and keeps it.
pub fn collections(app: App) !*collections_module.Snapshot {
    const cache = &app.shared.cache;
    if (app.tx_collections) |slot| if (slot.*) |s| return s.acquire();
    if (cache.get()) |s| return s;
    // Inside a transaction it may hold changes that are not committed, so it is not shared.
    if (app.tx != null) return collections_module.load(app);
    cache.loading.lockUncancelable(app.io());
    defer cache.loading.unlock(app.io());
    if (cache.get()) |s| return s; // another caller was faster
    const s = try collections_module.load(app);
    cache.publish(app.io(), s.acquire());
    return s;
}

/// ReloadCachedCollections. In a data transaction only the transaction sees the result, until it ends.
pub fn reloadCollections(app: App) !void {
    const slot = app.tx_collections orelse return collections_module.reload(app);
    const next = try collections_module.load(app);
    if (slot.*) |old| old.release();
    slot.* = next;
}

/// Runs `func` with an app whose reads and writes are in one transaction, which commits when `func` succeeds.
/// A nested call joins the outer transaction.
pub fn runInTransaction(app: App, context: anytype, comptime func: fn (@TypeOf(context), App) anyerror!void) !void {
    if (app.tx != null) return func(context, app);
    return transaction(app, false, context, func);
}

pub fn auxRunInTransaction(app: App, context: anytype, comptime func: fn (@TypeOf(context), App) anyerror!void) !void {
    if (app.aux_tx != null) return func(context, app);
    return transaction(app, true, context, func);
}

fn transaction(app: App, aux: bool, context: anytype, comptime func: fn (@TypeOf(context), App) anyerror!void) !void {
    const Run = struct {
        app: App,
        aux: bool,
        context: @TypeOf(context),
        changed: ?*collections_module.Snapshot = null,
        after: AfterErrors = .{},
        failed: ?anyerror = null,

        fn run(r: *@This(), tx: *Pool.Transaction) anyerror!void {
            var inner = r.app;
            inner.current = tx;
            inner.outer = &r.app;
            inner.after_errors = &r.after;
            if (r.aux) {
                inner.aux_tx = tx;
            } else {
                inner.tx = tx;
                inner.tx_collections = &r.changed;
            }
            // The first callback, so that the after hooks find the new collections.
            try tx.onComplete(.{ .context = r, .func = publish });
            return func(r.context, inner);
        }

        fn publish(ptr: ?*anyopaque, tx_error: ?anyerror) anyerror!void {
            const r: *@This() = @ptrCast(@alignCast(ptr.?));
            r.failed = tx_error;
            const changed = r.changed orelse return;
            r.changed = null;
            changed.release();
            try collections_module.reload(r.app);
        }
    };
    var run: Run = .{ .app = app, .aux = aux, .context = context };
    const pool = if (aux) app.shared.aux else app.shared.data;
    pool.runInTransaction(null, &run, Run.run) catch |err| {
        // errors.Join of the transaction's error and those of the hooks that ran after it.
        if (app.report) |report| try reportAfter(report, run.after, run.failed);
        return err;
    };
}

/// Without `failed` the transaction itself went through and only the hooks failed.
fn reportAfter(report: *Failure, after: AfterErrors, failed: ?anyerror) Allocator.Error!void {
    const arena = after.arena orelse return;
    if (failed) |err| {
        report.api = report.api orelse after.api;
        report.message = try std.mem.concat(arena, u8, &.{ try db.describe(arena, err, report.*), "\n", after.message });
    } else {
        report.* = .{ .message = after.message, .api = after.api };
    }
}

fn openAndClose(gpa: Allocator, dir: Bytes) !void {
    const app = try App.open(gpa, std.testing.io, dir, .{ .max_readers = 1 });
    app.close();
}

test "open frees everything when an allocation fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, openAndClose, .{dir});
}
