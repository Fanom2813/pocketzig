// Ported from: core/notify_watcher.go
//! How processes on one data directory hear of each other's changes, e.g. a server and the superuser command: after
//! a change of the settings or of a collection the process makes and removes an empty file in `.notify`, and the
//! others load anew what its name says. PocketBase has this and no more: a change of records needs nothing, and raw
//! SQL on `_collections` or `_params` is noticed by nobody.
//!
//! Go watches with fsnotify. Here a task asks every `interval` whether something happened: on Linux by reading
//! inotify without blocking, which works with every Io, elsewhere by the time of the directory, which does not tell
//! the name, so both are loaded anew, also after the process's own changes.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const events = @import("events.zig");
const settings_query = @import("settings_query.zig");
const settings_model = @import("settings_model.zig");
const App = @import("App.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

const log = std.log.scoped(.notify);

pub const dir_name = ".notify";
const settings_prefix = "settings";
const collections_prefix = "collections";
const interval: Io.Duration = .fromMilliseconds(100);
const hook_id = "__pbNotifyWatcherSystemHook__";
const inotify = builtin.os.tag == .linux;

pub const Changes = struct { settings: bool = false, collections: bool = false };

/// What a process keeps: its name in the file names and its watching task.
pub const State = struct {
    /// "@" and ten random letters.
    instance: [11]u8 = @splat('@'),
    watcher: ?Watcher = null,
    task: ?Io.Future(void) = null,

    /// Ends the watching. Safe to call when it never started.
    pub fn stop(state: *State, io: Io) void {
        if (state.task) |*task| task.cancel(io);
        state.task = null;
        if (state.watcher) |*w| w.deinit(io);
        state.watcher = null;
    }
};

pub const Watcher = struct {
    dir: Io.Dir,
    fd: if (inotify) linux.fd_t else void,
    seen: i96 = 0,

    /// Watches `.notify` of `data_dir`, which is created when missing.
    pub fn init(io: Io, data_dir: Bytes) !Watcher {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buffer, "{s}/" ++ dir_name, .{data_dir}, 0);
        try Io.Dir.cwd().createDirPath(io, path);
        var dir = try Io.Dir.cwd().openDir(io, path, .{});
        errdefer dir.close(io);
        if (!inotify) return .{ .dir = dir, .fd = {}, .seen = (try dir.stat(io)).mtime.nanoseconds };

        const made = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(made) != .SUCCESS) return error.WatcherUnavailable;
        // A descriptor fits `fd_t`.
        const fd: linux.fd_t = @intCast(made);
        errdefer _ = linux.close(fd);
        if (linux.errno(linux.inotify_add_watch(fd, path, linux.IN.CREATE)) != .SUCCESS) return error.WatcherUnavailable;
        return .{ .dir = dir, .fd = fd };
    }

    pub fn deinit(w: *Watcher, io: Io) void {
        if (inotify) _ = linux.close(w.fd);
        w.dir.close(io);
    }

    /// What the others changed since the last call. Does not wait.
    pub fn poll(w: *Watcher, io: Io, instance: Bytes) Changes {
        var changes: Changes = .{};
        if (!inotify) {
            const now = (w.dir.stat(io) catch return changes).mtime.nanoseconds;
            if (now != w.seen) changes = .{ .settings = true, .collections = true };
            w.seen = now;
            return changes;
        }
        var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const read = linux.read(w.fd, &buffer, buffer.len);
            // Nothing more, or a failure that the next call meets again.
            if (linux.errno(read) != .SUCCESS or read == 0) return changes;
            var at: usize = 0;
            while (at < read) {
                // The kernel writes whole events, each padded to their alignment.
                const event: *const linux.inotify_event = @ptrCast(@alignCast(buffer[at..].ptr));
                at += @sizeOf(linux.inotify_event) + event.len;
                const name = event.getName() orelse continue;
                if (std.mem.endsWith(u8, name, instance)) continue;
                if (std.mem.startsWith(u8, name, settings_prefix ++ "@")) changes.settings = true;
                if (std.mem.startsWith(u8, name, collections_prefix ++ "@")) changes.collections = true;
            }
        }
    }
};

/// Loads what another process changed. Failures are only logged.
pub fn apply(app: App, changes: Changes) void {
    if (changes.settings) {
        var arena: std.heap.ArenaAllocator = .init(app.shared.gpa);
        defer arena.deinit();
        settings_query.reload(app, arena.allocator()) catch |err| log.warn("Failed to reload app settings after notify: {t}", .{err});
    }
    if (changes.collections) {
        app.reloadCollections() catch |err| log.warn("Failed to reload cached collections after notify: {t}", .{err});
    }
}

fn run(app: App) void {
    const io = app.io();
    const state = &app.shared.notify;
    while (true) {
        // Only `State.stop` cancels.
        io.sleep(interval, .awake) catch return;
        if (state.watcher) |*w| apply(app, w.poll(io, &state.instance));
    }
}

/// Starts watching. A failure is logged and the process goes on without, as in Go.
pub fn start(app: App) void {
    const io = app.io();
    const state = &app.shared.notify;
    state.stop(io);
    state.watcher = Watcher.init(io, app.shared.data_dir) catch |err| {
        log.warn("Notify dir watcher failure: {t}", .{err});
        return;
    };
    state.task = io.concurrent(run, .{app}) catch |err| blk: {
        log.warn("Notify dir watcher failure: {t}", .{err});
        break :blk null;
    };
}

/// The hooks that tell the others. They say nothing before `start`.
pub fn bind(shared: *App.Shared) !void {
    const source: std.Random.IoSource = .{ .io = shared.io };
    try @import("../tools/security/random.zig").pseudorandomString(source.interface(), shared.notify.instance[1..], @import("../tools/security/random.zig").default_alphabet);
    const params: []const Bytes = &.{settings_model.params_table};
    const hooks = &shared.hooks;
    _ = try hooks.on_model_after_create_success.bind(.{ .id = hook_id, .priority = 999, .tags = params, .ctx = shared, .call = onParams });
    _ = try hooks.on_model_after_update_success.bind(.{ .id = hook_id, .priority = 999, .tags = params, .ctx = shared, .call = onParams });
    _ = try hooks.on_collection_after_create_success.bind(.{ .id = hook_id, .priority = 999, .ctx = shared, .call = onCollection });
    _ = try hooks.on_collection_after_update_success.bind(.{ .id = hook_id, .priority = 999, .ctx = shared, .call = onCollection });
    _ = try hooks.on_collection_after_delete_success.bind(.{ .id = hook_id, .priority = 999, .ctx = shared, .call = onCollection });
}

fn onParams(context: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    try chain.next();
    // The context of `bind`.
    const shared: *App.Shared = @ptrCast(@alignCast(context.?));
    if (std.mem.eql(u8, e.model.pk(), settings_model.params_key)) tell(shared, settings_prefix);
}

fn onCollection(context: ?*anyopaque, _: *events.CollectionEvent, chain: *events.CollectionHook.Chain) anyerror!void {
    try chain.next();
    // The context of `bind`.
    const shared: *App.Shared = @ptrCast(@alignCast(context.?));
    tell(shared, collections_prefix);
}

fn tell(shared: *App.Shared, prefix: Bytes) void {
    if (shared.notify.watcher == null) return;
    const dir = shared.notify.watcher.?.dir; // checked above
    var buffer: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&buffer, "{s}{s}", .{ prefix, &shared.notify.instance }) catch return;
    dir.writeFile(shared.io, .{ .sub_path = name, .data = "" }) catch |err| {
        log.warn("Failed to write watcher file {s}: {t}", .{ name, err });
        return;
    };
    dir.deleteFile(shared.io, name) catch {};
}

test {
    _ = @import("notify_watcher_test.zig");
}
