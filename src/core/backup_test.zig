// Ported from: core/backup_test.go
const std = @import("std");
const backup = @import("backup.zig");
const createBackup = @import("backup_create.zig").createBackup;
const restoreBackup = @import("backup_restore.zig").restoreBackup;
const moveDirContent = @import("backup_restore.zig").moveDirContent;
const extract = @import("../tools/archive/extract.zig").extract;
const settings_query = @import("settings_query.zig");
const Snapshot = @import("settings_model.zig").Snapshot;
const TestApp = @import("test_app.zig").TestApp;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Bytes = []const u8;
const testing = std.testing;

/// The test data, with a file of the storage and a .gitignore as PocketBase's has.
fn testApp() !TestApp {
    var t = try TestApp.init();
    errdefer t.deinit();
    try t.tmp.dir.createDirPath(testing.io, "storage/c/r");
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "storage/c/r/a.txt", .data = "a" });
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitignore", .data = "*\n" });
    return t;
}

fn rootEntries(arena: Allocator, path: Bytes) ![]Bytes {
    var dir = try Dir.cwd().openDir(testing.io, path, .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    var names: std.ArrayList(Bytes) = .empty;
    while (try iterator.next(testing.io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    std.mem.sort(Bytes, names.items, {}, struct {
        fn less(_: void, a: Bytes, b: Bytes) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return names.items;
}

test "TestCreateBackup" {
    var t = try testApp();
    defer t.deinit();
    const arena = t.arena.allocator();
    var s = try settings_query.cloneCurrent(t.app, arena);
    s.meta.app_name = "test @! " ++ @as(*const [100]u8, &@splat('a'));
    t.app.shared.settings.publish(testing.io, try Snapshot.create(testing.allocator, &s));

    t.app.shared.active_backup.store(true, .release);
    try testing.expectError(error.BackupInProgress, createBackup(t.app, arena, "test.zip"));
    t.app.shared.active_backup.store(false, .release);

    // A generated name, a given one, and the given one again, which replaces it.
    for ([_]Bytes{ "", "custom", "custom" }) |name| try createBackup(t.app, arena, name);

    const backups = try std.fs.path.join(arena, &.{ t.app.shared.data_dir, backup.local_dir_name });
    const names = try rootEntries(arena, backups);
    try testing.expectEqual(4, names.len);
    try testing.expectEqualStrings("custom", names[0]);
    try testing.expectEqualStrings("custom.attrs", names[1]);
    const prefix = "pb_backup_test_" ++ @as(*const [45]u8, &@splat('a')) ++ "_";
    try testing.expect(std.mem.startsWith(u8, names[2], prefix) and std.mem.endsWith(u8, names[2], ".zip"));
    try testing.expect(std.mem.startsWith(u8, names[3], prefix) and std.mem.endsWith(u8, names[3], ".zip.attrs"));

    var buffer: [128]u8 = undefined;
    for ([_]Bytes{ names[0], names[2] }, 0..) |name, i| {
        const out = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/{s}/out{d}", .{ t.tmp.sub_path, ".pb_temp_to_delete", i });
        try extract(testing.allocator, testing.io, try std.fs.path.join(arena, &.{ backups, name }), out);
        const entries = try rootEntries(arena, out);
        try testing.expectEqual(4, entries.len);
        for ([_]Bytes{ ".gitignore", "auxiliary.db", "data.db", "storage" }, entries) |expected, actual| {
            try testing.expectEqualStrings(expected, actual);
        }
    }
}

const Restarts = struct {
    var count: usize = 0;
    var fail = false;

    fn replace(_: std.Io) anyerror!void {
        count += 1;
        if (fail) return error.Exec;
    }
};

fn exists(t: *TestApp, path: Bytes) bool {
    t.tmp.dir.access(testing.io, path, .{}) catch return false;
    return true;
}

test "TestRestoreBackup" {
    var t = try testApp();
    defer t.deinit();
    const arena = t.arena.allocator();
    try createBackup(t.app, arena, "initial");
    try createBackup(t.app, arena, "test");

    t.app.shared.active_backup.store(true, .release);
    try testing.expectError(error.BackupInProgress, restoreBackup(t.app, arena, "test"));
    t.app.shared.active_backup.store(false, .release);
    try testing.expectError(error.BackupNotFound, restoreBackup(t.app, arena, "missing"));

    // What changed after the backup is gone once it is restored, and back when the restart fails.
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "storage/c/r/later.txt", .data = "b" });
    try testing.expectError(error.RestartUnsupported, restoreBackup(t.app, arena, "test"));
    try testing.expect(exists(&t, "storage/c/r/later.txt"));
    t.app.shared.restart = Restarts.replace;
    Restarts.count = 0;
    Restarts.fail = true;
    try testing.expectError(error.Exec, restoreBackup(t.app, arena, "test"));
    try testing.expect(exists(&t, "storage/c/r/later.txt"));
    Restarts.fail = false;
    try restoreBackup(t.app, arena, "test");
    try testing.expectEqual(2, Restarts.count);
    try testing.expect(!exists(&t, "storage/c/r/later.txt"));
    try testing.expect(exists(&t, "storage/c/r/a.txt"));
    try testing.expect(exists(&t, "data.db"));
    try testing.expect(exists(&t, "backups/test"));
}

test "a zip without data.db is not restored" {
    var t = try testApp();
    defer t.deinit();
    const arena = t.arena.allocator();
    try t.tmp.dir.createDirPath(testing.io, "src");
    var buffers: [2][128]u8 = undefined;
    const src = try std.fmt.bufPrint(&buffers[0], ".zig-cache/tmp/{s}/src", .{t.tmp.sub_path});
    const zip = try std.fmt.bufPrint(&buffers[1], ".zig-cache/tmp/{s}/backups/empty.zip", .{t.tmp.sub_path});
    try @import("../tools/archive/create.zig").create(testing.allocator, testing.io, src, zip, &.{});
    try testing.expectError(error.InvalidBackup, restoreBackup(t.app, arena, "empty.zip"));
    try testing.expect(exists(&t, "data.db"));
}

test "moveDirContent puts back what it moved when an entry cannot be moved" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try tmp.dir.createDirPath(testing.io, "src/b");
    try tmp.dir.createDirPath(testing.io, "dest/b/full");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/skip", .data = "" });
    var buffers: [2][128]u8 = undefined;
    const src = try std.fmt.bufPrint(&buffers[0], ".zig-cache/tmp/{s}/src", .{tmp.sub_path});
    const dest = try std.fmt.bufPrint(&buffers[1], ".zig-cache/tmp/{s}/dest", .{tmp.sub_path});
    // "b" cannot replace a directory that is not empty.
    if (moveDirContent(arena.allocator(), testing.io, src, dest, &.{"skip"})) return error.TestExpectedError else |_| {}
    for ([_]Bytes{ "src/a", "src/b", "src/skip", "dest/b/full" }) |path| try tmp.dir.access(testing.io, path, .{});
}
