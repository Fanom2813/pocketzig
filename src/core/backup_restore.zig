// Ported from: core/backup_restore.go
//! Replaces the data directory with the content of a backup and restarts the process.
const std = @import("std");
const builtin = @import("builtin");
const random = @import("../tools/security/random.zig");
const extract = @import("../tools/archive/extract.zig").extract;
const events = @import("events.zig");
const backup = @import("backup.zig");
const backup_create = @import("backup_create.zig");
const bootstrap = @import("bootstrap.zig");
const App = @import("App.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Bytes = []const u8;

/// The root entries that stay where they are.
pub const default_exclude = [_]Bytes{ backup.local_dir_name, backup_create.temp_dir_name, ".autocert_cache", "lost+found" };

/// RestoreBackup: error.BackupNotFound ("missing or invalid backup file") when there is no backup `name`,
/// error.InvalidBackup when it holds no data.db. `App.Shared.restart` replaces the process; when it fails
/// the data directory is put back.
pub fn restoreBackup(app: App, arena: Allocator, name: Bytes) !void {
    try backup_create.setActive(app, name);
    defer backup_create.clearActive(app);

    var event: events.BackupEvent = .{ .app = app, .arena = arena, .name = name, .exclude = &default_exclude };
    try events.trigger(&app.hooks().on_backup_restore, arena, &event, &.{}, {}, restore);
}

fn restore(_: void, e: *events.BackupEvent) anyerror!void {
    if (builtin.os.tag == .windows) return error.RestoreUnsupported;
    const app = e.app;
    const io = app.io();
    const arena = e.arena;

    // Inside the data directory, so that renames stay on one device.
    const temp = try std.fs.path.join(arena, &.{ app.shared.data_dir, backup_create.temp_dir_name });
    try Dir.cwd().createDirPath(io, temp);

    var fs = try backup.newFilesystem(app, arena);
    defer fs.close();
    if (!(fs.exists(e.name) catch false)) return error.BackupNotFound;

    var suffix: [8]u8 = undefined;
    try random.randomString(io, &suffix, random.default_alphabet);
    const extracted = try std.fs.path.join(arena, &.{ temp, try arena.print("pb_restore_{s}", .{&suffix}) });
    defer Dir.cwd().deleteTree(io, extracted) catch {};
    if (s3Enabled(app)) {
        // Downloaded first: a zip is read from its end.
        const zip_path = try std.fs.path.join(arena, &.{ temp, try arena.print("pb_restore_zip{s}", .{&suffix}) });
        defer Dir.cwd().deleteFile(io, zip_path) catch {};
        {
            var buffer: [16 * 1024]u8 = undefined;
            var source = try fs.reader(arena, e.name, &buffer);
            defer source.close();
            const file = try Dir.cwd().createFile(io, zip_path, .{});
            defer file.close(io);
            var out_buffer: [16 * 1024]u8 = undefined;
            var out = file.writer(io, &out_buffer);
            _ = try source.interface().streamRemaining(&out.interface);
            try out.interface.flush();
        }
        try extract(app.shared.gpa, io, zip_path, extracted);
    } else {
        // Extracted where it is, without a copy.
        const zip_path = try std.fs.path.join(arena, &.{ app.shared.data_dir, backup.local_dir_name, std.fs.path.basename(e.name) });
        try extract(app.shared.gpa, io, zip_path, extracted);
    }
    Dir.cwd().access(io, try std.fs.path.join(arena, &.{ extracted, "data.db" }), .{}) catch return error.InvalidBackup;

    const move: Move = .{
        .arena = arena,
        .data = app.shared.data_dir,
        .extracted = extracted,
        .old = try std.fs.path.join(arena, &.{ temp, try arena.print("old_pb_data_{s}", .{&suffix}) }),
        .exclude = e.exclude,
    };
    // In transactions, so that nothing writes while the files are swapped.
    try app.runInTransaction(&move, Move.inTransaction);

    bootstrap.restart(app, arena) catch |err| {
        const back: Move = .{ .arena = arena, .data = move.data, .extracted = extracted, .old = move.old, .exclude = e.exclude, .revert = true };
        app.runInTransaction(&back, Move.inTransaction) catch |revert_error| {
            // Go panics: the data directory is half of each.
            std.debug.panic("failed to put the data directory back after {t}: {t}; the old data is in {s}", .{ err, revert_error, move.old });
        };
        return err;
    };
}

fn s3Enabled(app: App) bool {
    const snapshot = app.settings();
    defer snapshot.release();
    return snapshot.value.backups.s3.enabled;
}

const Move = struct {
    arena: Allocator,
    data: Bytes,
    extracted: Bytes,
    old: Bytes,
    exclude: []const Bytes,
    revert: bool = false,

    fn inTransaction(move: *const Move, app: App) anyerror!void {
        try app.auxRunInTransaction(move, apply);
    }

    fn apply(move: *const Move, app: App) anyerror!void {
        const io = app.io();
        if (move.revert) {
            try moveDirContent(move.arena, io, move.data, move.extracted, move.exclude);
            try moveDirContent(move.arena, io, move.old, move.data, move.exclude);
        } else {
            try moveDirContent(move.arena, io, move.data, move.old, move.exclude);
            moveDirContent(move.arena, io, move.extracted, move.data, move.exclude) catch |err| {
                try moveDirContent(move.arena, io, move.old, move.data, move.exclude);
                return err;
            };
        }
    }
};

/// osutils.MoveDirContent: moves the entries of `src`, without the `exclude`d ones, into `dest`, which is
/// created when missing. What was moved goes back when one fails.
pub fn moveDirContent(arena: Allocator, io: std.Io, src: Bytes, dest: Bytes, exclude: []const Bytes) !void {
    var from = try Dir.cwd().openDir(io, src, .{ .iterate = true });
    defer from.close(io);
    // The names first: renaming while iterating may skip entries.
    var names: std.ArrayList(Bytes) = .empty;
    var iterator = from.iterate();
    next: while (try iterator.next(io)) |entry| {
        for (exclude) |name| if (std.mem.eql(u8, name, entry.name)) continue :next;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    const created = if (Dir.cwd().createDir(io, dest, .default_dir)) true else |err| switch (err) {
        error.PathAlreadyExists => false,
        else => return err,
    };
    var to = try Dir.cwd().openDir(io, dest, .{});
    defer to.close(io);
    for (names.items, 0..) |name, i| {
        from.rename(name, to, name, io) catch |err| {
            for (names.items[0..i]) |moved| try to.rename(moved, from, moved, io);
            if (created) try Dir.cwd().deleteDir(io, dest);
            return err;
        };
    }
}

const testing = std.testing;
