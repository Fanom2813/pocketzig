// Ported from: core/backup_create.go
//! A zip of the data directory, made while the app runs.
const std = @import("std");
const worker = @import("../tools/worker.zig");
const random = @import("../tools/security/random.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const File = @import("../tools/filesystem/file.zig");
const Filesystem = @import("../tools/filesystem/Filesystem.zig");
const ZipWriter = @import("../tools/archive/Writer.zig");
const archive = @import("../tools/archive/create.zig");
const events = @import("events.zig");
const backup = @import("backup.zig");
const App = @import("App.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Bytes = []const u8;

pub const temp_dir_name = ".pb_temp_to_delete";
const storage_dir_name = "storage";
const watcher_id = "__pbTempBackupFilesystemWatcher__";

/// The root entries that a backup leaves out.
pub const default_exclude = [_]Bytes{ backup.local_dir_name, temp_dir_name, ".notify", ".autocert_cache", "lost+found" };

/// The running backup, which hears about files that are removed or written meanwhile. Part of the app, so
/// that a handler that runs late finds nothing instead of freed memory.
pub const Watch = struct {
    /// Guards `active` and everything in it, the zip included.
    mutex: std.Io.Mutex = .init,
    active: ?*Session = null,
    /// Guards the name of the backup that is made or restored. Not `mutex`, which is held while files are
    /// copied.
    name_mutex: std.Io.Mutex = .init,
    name_buffer: [256]u8 = undefined,
    name_len: usize = 0,
};

/// Marks a backup or restore of `name` as running: one at a time (StoreKeyActiveBackup).
pub fn setActive(app: App, name: Bytes) error{BackupInProgress}!void {
    if (app.shared.active_backup.swap(true, .acq_rel)) return error.BackupInProgress;
    setActiveName(app, name);
}

pub fn clearActive(app: App) void {
    setActiveName(app, "");
    app.shared.active_backup.store(false, .release);
}

/// Whether the backup `name` is the one being made or restored. A longer name than a backup can have is
/// cut, on both sides.
pub fn isActive(app: App, name: Bytes) bool {
    const watch = &app.shared.backup_watch;
    watch.name_mutex.lockUncancelable(app.io());
    defer watch.name_mutex.unlock(app.io());
    return watch.name_len != 0 and std.mem.eql(u8, watch.name_buffer[0..watch.name_len], name[0..@min(name.len, watch.name_buffer.len)]);
}

fn setActiveName(app: App, name: Bytes) void {
    const watch = &app.shared.backup_watch;
    watch.name_mutex.lockUncancelable(app.io());
    defer watch.name_mutex.unlock(app.io());
    watch.name_len = @min(name.len, watch.name_buffer.len);
    @memcpy(watch.name_buffer[0..watch.name_len], name[0..watch.name_len]);
}

const Session = struct {
    app: App,
    zip: ZipWriter,
    data: Dir,
    arena: Allocator,
    /// What must not be copied (again): paths relative to the data directory.
    excluded: std.ArrayList(Bytes) = .empty,
    /// Whether removed or new files of the storage are still to be handled.
    removals: bool = false,
    writes: bool = false,

    fn exclude(s: *Session, path: Bytes) !void {
        try s.excluded.append(s.arena, try s.arena.dupe(u8, path));
    }

    fn isExcluded(s: *const Session, path: Bytes) bool {
        for (s.excluded.items) |prefix| if (archive.isBelow(path, prefix)) return true;
        return false;
    }

    // For `walk`.
    pub fn skip(s: *Session, name: Bytes) bool {
        s.app.shared.backup_watch.mutex.lockUncancelable(s.app.io());
        defer s.app.shared.backup_watch.mutex.unlock(s.app.io());
        return s.isExcluded(name);
    }

    pub fn file(s: *Session, name: Bytes) !void {
        const mutex = &s.app.shared.backup_watch.mutex;
        mutex.lockUncancelable(s.app.io());
        defer mutex.unlock(s.app.io());
        // It may have been copied or removed since the directory was read.
        if (s.isExcluded(name)) return;
        archive.addFile(s.app.io(), &s.zip, s.data, name, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
};

pub fn bind(shared: *App.Shared) !void {
    _ = try shared.hooks.on_filesystem_delete.bind(.{ .id = watcher_id, .priority = -99, .ctx = shared, .call = onDelete });
    _ = try shared.hooks.on_filesystem_new_writer.bind(.{ .id = watcher_id, .priority = -99, .ctx = shared, .call = onWrite });
}

/// A file that goes away while the backup runs is copied first.
fn onDelete(context: ?*anyopaque, e: *Filesystem.DeleteEvent, chain: *events.FilesystemDeleteHook.Chain) anyerror!void {
    const shared: *App.Shared = @ptrCast(@alignCast(context.?));
    {
        const watch = &shared.backup_watch;
        watch.mutex.lockUncancelable(shared.io);
        defer watch.mutex.unlock(shared.io);
        if (watch.active) |s| if (s.removals) copyBeforeDelete(s, e.file_key) catch |err| {
            std.log.warn("failed to copy {s} into the backup before its removal: {t}", .{ e.file_key, err });
        };
    }
    return chain.next();
}

fn copyBeforeDelete(s: *Session, key: Bytes) !void {
    const path = try std.fs.path.join(s.arena, &.{ storage_dir_name, key });
    if (s.isExcluded(path)) return;
    archive.addFile(s.app.io(), &s.zip, s.data, path, path) catch |err| switch (err) {
        error.IsDir => return,
        else => return err,
    };
    try s.exclude(path);
}

/// A file that is written while the backup runs is left out.
fn onWrite(context: ?*anyopaque, e: *Filesystem.NewWriterEvent, chain: *events.FilesystemNewWriterHook.Chain) anyerror!void {
    const shared: *App.Shared = @ptrCast(@alignCast(context.?));
    {
        const watch = &shared.backup_watch;
        watch.mutex.lockUncancelable(shared.io);
        defer watch.mutex.unlock(shared.io);
        // Marked even if the write fails; record files have random names.
        if (watch.active) |s| if (s.writes) try s.exclude(try std.fs.path.join(s.arena, &.{ storage_dir_name, e.file_key }));
    }
    return chain.next();
}

/// CreateBackup: an empty `name` is generated, and a backup of the same name is replaced. One backup or
/// restore runs at a time.
pub fn createBackup(app: App, arena: Allocator, name: Bytes) !void {
    try setActive(app, name);
    defer clearActive(app);

    var event: events.BackupEvent = .{ .app = app, .arena = arena, .name = name, .exclude = &default_exclude };
    const Final = struct {
        fn run(_: void, e: *events.BackupEvent) anyerror!void {
            if (e.name.len == 0) e.name = try backup.generateName(e.app, e.arena, "pb_backup_", DateTime.now(e.app.io()));
            std.log.debug("[{s}] zip archive started", .{e.name});

            // Inside the data directory, so that it is on the same device.
            var suffix: [6]u8 = undefined;
            try random.randomString(e.app.io(), &suffix, random.default_alphabet);
            const temp = try std.fs.path.join(e.arena, &.{ e.app.shared.data_dir, temp_dir_name });
            const path = try std.fs.path.join(e.arena, &.{ temp, try e.arena.print("pb_backup_{s}", .{&suffix}) });
            try Dir.cwd().createDirPath(e.app.io(), temp);
            defer Dir.cwd().deleteFile(e.app.io(), path) catch {};

            const run_io = worker.io(e.app.io());
            var task = try run_io.concurrent(createZip, .{ e, temp, path });
            try task.await(run_io);

            var fs = try backup.newFilesystem(e.app, e.arena);
            defer fs.close();
            var file: File = .{ .name = e.name, .original_name = e.name, .size = 0, .source = .{ .path = path } };
            try fs.uploadFile(&file, e.name);
            std.log.debug("[{s}] zip archive completed", .{e.name});
        }
    };
    try events.trigger(&app.hooks().on_backup_create, arena, &event, &.{}, {}, Final.run);
}

/// VACUUM INTO a file of the temp directory, which is added as `name` and removed.
fn copyDatabase(s: *Session, temp: Bytes, name: Bytes, aux: bool) !void {
    const path = try std.fs.path.join(s.arena, &.{ temp, name });
    const io = s.app.io();
    Dir.cwd().deleteFile(io, path) catch {};
    defer Dir.cwd().deleteFile(io, path) catch {};
    {
        var lease = if (aux) try s.app.auxReader() else try s.app.reader();
        defer lease.release();
        try lease.connection.exec("VACUUM INTO ?", &.{.{ .text = path }});
    }
    const mutex = &s.app.shared.backup_watch.mutex;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (aux) s.writes = true else s.removals = false;
    try archive.addFile(io, &s.zip, Dir.cwd(), path, name);
    try s.exclude(name);
    try s.exclude(try s.arena.print("{s}-wal", .{name}));
    try s.exclude(try s.arena.print("{s}-shm", .{name}));
}

fn createZip(e: *events.BackupEvent, temp: Bytes, zip_path: Bytes) !void {
    const app = e.app;
    const io = app.io();
    const file = try Dir.cwd().createFile(io, zip_path, .{});
    defer file.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var out = file.writer(io, &buffer);
    var data = try Dir.cwd().openDir(io, app.shared.data_dir, .{ .iterate = true });
    defer data.close(io);
    // The handlers allocate from it under the mutex, as does this task.
    var arena_state: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer arena_state.deinit();

    var session: Session = .{ .app = app, .zip = .init(app.shared.gpa, &out), .data = data, .arena = arena_state.allocator() };
    defer session.zip.deinit();
    for (e.exclude) |name| try session.exclude(name);
    // With the files in S3 the storage directory is not watched.
    const local = blk: {
        const snapshot = app.settings();
        defer snapshot.release();
        break :blk !snapshot.value.s3.enabled;
    };
    session.removals = local;

    const watch = &app.shared.backup_watch;
    watch.mutex.lockUncancelable(io);
    watch.active = &session;
    watch.mutex.unlock(io);
    defer {
        watch.mutex.lockUncancelable(io);
        watch.active = null;
        watch.mutex.unlock(io);
    }

    // Removed files are of interest until data.db is copied, new ones from then on.
    try copyDatabase(&session, temp, "data.db", false);
    if (!local) session.writes = false;
    try copyDatabase(&session, temp, "auxiliary.db", true);
    if (!local) session.writes = false;

    // So that what was written during the copies does not pile up in the WAL files.
    app.exec("PRAGMA wal_checkpoint(TRUNCATE)", &.{}, null) catch {};
    app.auxExec("PRAGMA wal_checkpoint(TRUNCATE)", &.{}, null) catch {};

    try archive.walk(app.shared.gpa, io, data, "", &session);

    watch.mutex.lockUncancelable(io);
    defer watch.mutex.unlock(io);
    watch.active = null;
    try session.zip.finish();
}

const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;
const record_files = @import("record_files.zig");

test "files removed or written during a backup: a removed one is copied first, a new one is left out" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    var fs = try record_files.newFilesystem(t.app, arena);
    defer fs.close();
    try fs.upload("a", "c/r/a.txt");

    const file = try t.tmp.dir.createFile(testing.io, "t.zip", .{});
    defer file.close(testing.io);
    var buffer: [1024]u8 = undefined;
    var out = file.writer(testing.io, &buffer);
    var data = try t.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer data.close(testing.io);
    var session: Session = .{ .app = t.app, .zip = .init(testing.allocator, &out), .data = data, .arena = arena, .removals = true, .writes = true };
    defer session.zip.deinit();
    t.app.shared.backup_watch.active = &session;
    defer t.app.shared.backup_watch.active = null;

    try fs.delete("c/r/a.txt");
    try fs.upload("b", "c/r/new.txt");
    try testing.expectEqual(1, session.zip.entries.items.len);
    try testing.expectEqualStrings("storage/c/r/a.txt", session.zip.entries.items[0].name);
    try testing.expect(session.isExcluded("storage/c/r/a.txt"));
    try testing.expect(session.isExcluded("storage/c/r/new.txt"));
    try testing.expect(!session.isExcluded("storage/c/r"));
}
