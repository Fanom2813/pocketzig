// Ported from: tests/app.go (only NewTestApp: a copy of the test data; missing: the event counters and mail mocks)
const std = @import("std");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const testing = std.testing;

/// An app on a copy of PocketBase's test data, with an arena for the test. `deinit` removes all of it.
pub const TestApp = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    app: App,

    pub fn init() !TestApp {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var source = try std.Io.Dir.cwd().openDir(testing.io, ".reference/pocketbase/tests/data", .{});
        defer source.close(testing.io);
        for ([_][]const u8{ "data.db", "auxiliary.db" }) |name| {
            try std.Io.Dir.copyFile(source, name, tmp.dir, name, testing.io, .{});
        }
        var buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        const app = try App.open(testing.allocator, testing.io, path, .{ .max_readers = 4 });
        return .{ .tmp = tmp, .arena = .init(testing.allocator), .app = app };
    }

    pub fn deinit(t: *TestApp) void {
        t.app.close();
        t.arena.deinit();
        t.tmp.cleanup();
    }

    /// The collection as the cache has it, copied so that it lives as long as the test.
    pub fn collection(t: *TestApp, name_or_id: []const u8) !*const Collection {
        const found = try @import("collections.zig").findByNameOrId(t.app, t.arena.allocator(), name_or_id);
        return found;
    }
};
