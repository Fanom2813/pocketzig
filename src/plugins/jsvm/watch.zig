// Partial port of: plugins/jsvm/jsvm.go (watchHooks on Linux only)
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Bytes = []const u8;
const App = @import("../../core/App.zig");
const worker = @import("../../tools/worker.zig");

pub const Watch = struct {
    task: Io.Future(void),
    wake: i32,

    pub fn stop(w: *Watch, io: Io) void {
        if (@import("builtin").os.tag != .linux) return;
        const one: u64 = 1;
        // A worker may be in poll when the owning fiber is canceled.
        while (linux.errno(linux.write(w.wake, std.mem.asBytes(&one), @sizeOf(u64))) == .INTR) {}
        w.task.cancel(io);
        _ = linux.close(w.wake);
    }
};

pub fn start(app: App, path: Bytes) ?Watch {
    if (@import("builtin").os.tag != .linux) return null;
    const wake = std.math.cast(i32, linux.eventfd(0, linux.EFD.CLOEXEC)) orelse {
        std.debug.print("Unable to init hooks watcher: eventfd failed\n", .{});
        return null;
    };
    const task = app.io().concurrent(run, .{ app, path, wake }) catch |err| {
        _ = linux.close(wake);
        std.debug.print("Unable to init hooks watcher: {t}\n", .{err});
        return null;
    };
    return .{ .task = task, .wake = wake };
}

fn eligible(name: Bytes) bool {
    return !std.mem.startsWith(u8, name, ".") and !std.mem.eql(u8, name, "node_modules");
}

const Entry = struct { id: i32, path: Bytes };
const Watches = struct {
    fd: i32,
    dirs: std.ArrayList(Entry) = .empty,

    fn add(w: *Watches, arena: std.mem.Allocator, path: [:0]const u8) !void {
        const in = linux.IN;
        const result = linux.inotify_add_watch(w.fd, path.ptr, in.CREATE | in.MODIFY | in.ATTRIB |
            in.MOVE | in.MOVE_SELF | in.DELETE | in.DELETE_SELF | in.ONLYDIR);
        if (linux.errno(result) != .SUCCESS) return error.AddWatchFailed;
        try w.dirs.append(arena, .{ .id = std.math.cast(i32, result) orelse return error.InvalidWatch, .path = path });
    }

    fn init(arena: std.mem.Allocator, io: Io, path: Bytes) !?Watches {
        const root = Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (!eligible(std.fs.path.basename(root))) return null;
        const dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        const raw = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        const fd = std.math.cast(i32, raw) orelse return error.InotifyFailed;
        errdefer _ = linux.close(fd);
        var watches: Watches = .{ .fd = fd };
        try watches.add(arena, root);
        var walker = try dir.walkSelectively(arena);
        defer walker.deinit();
        defer while (walker.stack.items.len != 0) walker.leave(io);
        while (true) {
            const entry = walker.next(io) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied => continue,
                else => return err,
            } orelse break;
            if (entry.kind != .directory or !eligible(entry.basename)) continue;
            walker.enter(io, entry) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied => continue,
                else => return err,
            };
            try watches.add(arena, try std.fs.path.joinZ(arena, &.{ root, entry.path }));
        }
        return watches;
    }

    fn latest(w: Watches, buffer: []u8, path: []u8) !?Bytes {
        const n = linux.read(w.fd, buffer.ptr, buffer.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return null,
            else => return error.ReadFailed,
        }
        if (n == 0 or n > buffer.len) return error.ReadFailed;
        var rest = buffer[0..n];
        var last: ?Bytes = null;
        const size = @sizeOf(linux.inotify_event);
        while (rest.len >= size) {
            const event = std.mem.bytesToValue(linux.inotify_event, rest[0..size]);
            rest = rest[size..];
            if (event.len > rest.len) return error.InvalidEvent;
            const name = std.mem.sliceTo(rest[0..event.len], 0);
            rest = rest[event.len..];
            if (event.mask & linux.IN.Q_OVERFLOW != 0) return error.QueueOverflow;
            if (event.mask & linux.IN.IGNORED != 0) continue;
            for (w.dirs.items) |dir| {
                if (event.wd != dir.id) continue;
                const slash: Bytes = if (name.len == 0) "" else "/";
                if (dir.path.len + slash.len + name.len > path.len) return error.NameTooLong;
                var pos: usize = 0;
                for ([_]Bytes{ dir.path, slash, name }) |part| {
                    @memcpy(path[pos..][0..part.len], part);
                    pos += part.len;
                }
                last = path[0..pos];
                break;
            }
        }
        return last;
    }
};

const Ready = enum { stop, change, timeout };

fn wait(fd: i32, wake: i32, timeout: i32) !Ready {
    var fds = [_]linux.pollfd{
        .{ .fd = wake, .events = linux.POLL.IN },
        .{ .fd = fd, .events = linux.POLL.IN },
    };
    while (true) {
        const n = linux.poll(&fds, fds.len, timeout);
        switch (linux.errno(n)) {
            .INTR => continue,
            .SUCCESS => {},
            else => return error.PollFailed,
        }
        if (n == 0) return .timeout;
        if (fds[0].revents != 0) return .stop;
        if (fds[1].revents & linux.POLL.IN != 0) return .change;
        return error.WatchClosed;
    }
}

fn run(app: App, path: Bytes, wake: i32) void {
    monitor(app, path, wake) catch |err| {
        if (err != error.Canceled) std.debug.print("Unable to init hooks watcher: {t}\n", .{err});
    };
}

fn monitor(app: App, path: Bytes, wake: i32) !void {
    const io = app.io();
    var arena: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer arena.deinit();
    const pool = worker.io(io);
    var setup = try pool.concurrent(Watches.init, .{ arena.allocator(), io, path });
    const watches = (try setup.await(pool)) orelse return;
    defer _ = linux.close(watches.fd);
    var buffer: [16384]u8 = undefined;
    var name: [Io.Dir.max_path_bytes + 256]u8 = undefined;
    var changed: Bytes = "";
    while (true) {
        // Only the worker blocks. No deadline until the first change.
        var pending = try pool.concurrent(wait, .{ watches.fd, wake, @as(i32, if (changed.len == 0) -1 else 50) });
        switch (try pending.await(pool)) {
            .stop => return,
            .change => {
                if (watches.latest(&buffer, &name) catch |err| {
                    std.debug.print("Watch error: {t}\n", .{err});
                    return;
                }) |file| changed = file;
                continue;
            },
            .timeout => {},
        }
        try io.checkCancel();
        std.debug.print("File {s} changed, restarting...\n", .{changed});
        changed = "";
        var attempt: std.heap.ArenaAllocator = .init(app.shared.gpa);
        defer attempt.deinit();
        @import("../../core/bootstrap.zig").restart(app, attempt.allocator()) catch |err|
            std.debug.print("Failed to restart the app: {t}\n", .{err});
    }
}

test "watchHooks skips hidden directories and node_modules" {
    try std.testing.expect(!eligible(".git"));
    try std.testing.expect(!eligible("node_modules"));
    try std.testing.expect(eligible("lib"));
}

test "watchHooks observes helper files but skips hidden directories and node_modules" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Bytes{ "lib", ".git", "node_modules" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    const path = try a.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    const watches = (try Watches.init(a, io, path)) orelse return error.MissingWatch;
    defer _ = linux.close(watches.fd);
    const wake = std.math.cast(i32, linux.eventfd(0, linux.EFD.CLOEXEC)) orelse return error.EventFdFailed;
    defer _ = linux.close(wake);
    var buffer: [4096]u8 = undefined;
    var name_buffer: [Io.Dir.max_path_bytes + 256]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/a", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/b", .data = "b" });
    try std.testing.expect(try watches.latest(&buffer, &name_buffer) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/helper.json", .data = "{}" });
    try std.testing.expectEqual(Ready.change, try wait(watches.fd, wake, 1000));
    const changed = try watches.latest(&buffer, &name_buffer) orelse return error.MissingEvent;
    try std.testing.expect(std.mem.endsWith(u8, changed, "/lib/helper.json"));
    const one: u64 = 1;
    try std.testing.expectEqual(@sizeOf(u64), linux.write(wake, std.mem.asBytes(&one), @sizeOf(u64)));
    try std.testing.expectEqual(Ready.stop, try wait(watches.fd, wake, 1000));
}
