// PocketBase has no tests of core/notify_watcher.go.
const std = @import("std");
const notify = @import("notify_watcher.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const collections = @import("collections.zig");
const settings_query = @import("settings_query.zig");
const App = @import("App.zig");
const TestApp = @import("test_app.zig").TestApp;
const testing = std.testing;

// The watcher is asked by hand, so nothing here depends on time.
test "a change by another process is seen and loaded" {
    var t: TestApp = try .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const io = t.app.io();
    try settings_query.reload(t.app, arena);

    // A second app on the same directory stands for the second process.
    const other = try App.open(testing.allocator, io, t.app.shared.data_dir, .{ .max_readers = 2 });
    defer other.close();
    try other.reloadCollections();
    try settings_query.reload(other, arena);

    var mine = try notify.Watcher.init(io, t.app.shared.data_dir);
    defer mine.deinit(io);
    // Only a watching process tells the others.
    other.shared.notify.watcher = try notify.Watcher.init(io, t.app.shared.data_dir);

    const before = try t.app.collections();
    defer before.release();
    try testing.expect(before.find("notified") == null);

    var failure: events.Failure = .{};
    const c = try arena.create(@import("Collection.zig"));
    c.* = .{ .name = "notified" };
    try db.save(other, arena, .{ .collection = c }, &failure);

    const changes = mine.poll(io, &t.app.shared.notify.instance);
    try testing.expect(changes.collections);
    notify.apply(t.app, changes);
    const after = try t.app.collections();
    defer after.release();
    try testing.expect(after.find("notified") != null);
    try testing.expectEqual(notify.Changes{}, mine.poll(io, &t.app.shared.notify.instance));

    // Its own files are not for a process to act on.
    try testing.expectEqual(notify.Changes{}, other.shared.notify.watcher.?.poll(io, &other.shared.notify.instance));
}
