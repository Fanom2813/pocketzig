// Ported from: core/log_printer.go
// Partial port of: core/base.go (initLogger. Missing: the cron job is `cleanup`, which the caller schedules)
//! The app's logger: what is logged waits in a bounded queue for a background task that writes it to
//! `_logs`. Logging never waits for the database; with a full queue the log is dropped.
const std = @import("std");
const worker = @import("../tools/worker.zig");
const logger = @import("../tools/logger.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const App = @import("App.zig");
const json = @import("../tools/json.zig");
const log_model = @import("log_model.zig");
const Log = log_model.Log;
const log_query = @import("log_query.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// The writer task is woken at this many logs, and otherwise every `interval`.
const batch_size = 200;
const max_queued = 10_000;
const interval: std.Io.Duration = .fromSeconds(3);
/// getLoggerMinLevel in dev mode: everything.
const dev_level = -99999;
const system_id = "__pbAppLoggerOnSettingsReload__";

pub const Options = struct {
    dev: bool = false,
    /// Where logs are printed in dev mode.
    print: *const fn (io: std.Io, log: *const logger.Log) void = printLog,
};

pub const LogWriter = struct {
    app: App,
    options: Options,
    batch: logger.Batch,
    wake: std.Io.Event = .unset,
    stopping: std.atomic.Value(bool) = .init(false),
    task: std.Io.Group = .init,

    /// `app` must outlive it, and `deinit` it before the app is closed. `start` runs the writer task.
    pub fn init(app: App, options: Options) !*LogWriter {
        const gpa = app.shared.gpa;
        const w = try gpa.create(LogWriter);
        errdefer gpa.destroy(w);
        w.* = .{
            .app = app,
            .options = options,
            // Never full, so a log call never writes.
            .batch = .init(gpa, app.io(), .{ .batch_size = std.math.maxInt(usize), .ctx = w, .before_add = beforeAdd, .write = write }),
        };
        w.setLevel();
        _ = try app.hooks().on_settings_reload.bind(.{ .id = system_id, .priority = -999, .ctx = w, .call = settingsReloaded });
        return w;
    }

    pub fn start(w: *LogWriter) std.Io.ConcurrentError!void {
        try w.task.concurrent(w.app.io(), run, .{w});
    }

    /// Stops the task and writes what is left.
    pub fn deinit(w: *LogWriter) void {
        w.stopping.store(true, .release);
        w.wake.set(w.app.io());
        w.task.await(w.app.io()) catch {};
        w.app.hooks().on_settings_reload.unbind(&.{system_id});
        w.flush();
        w.batch.deinit();
        w.app.shared.gpa.destroy(w);
    }

    pub fn handler(w: *LogWriter) logger.Handler {
        return w.batch.handler();
    }

    /// A lost log is not worth failing what logged it.
    pub fn log(w: *LogWriter, level: logger.Level, message: Bytes, attrs: []const logger.Attr) void {
        if (w.options.dev) return w.batch.handler().handle(level, message, attrs) catch {};
        w.logEncoded(level, message, attrs) catch {};
    }

    /// Nothing prints the attributes, so the queue has only their text: thousands of logs can wait.
    fn logEncoded(w: *LogWriter, level: logger.Level, message: Bytes, attrs: []const logger.Attr) !void {
        if (!w.batch.enabled(level)) return;
        const gpa = w.app.shared.gpa;
        var buffer: [4096]u8 = undefined;
        var first: std.heap.BufferFirstAllocator = .init(&buffer, gpa);
        var scratch_arena: std.heap.ArenaAllocator = .init(first.allocator());
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();
        var object: json.Object = .empty;
        for (attrs) |attr| {
            if (attr.key.len == 0 and attr.value == .null) continue;
            try object.put(scratch, attr.key, attr.value);
        }
        const data = try log_model.encode(scratch, .{ .object = object });
        const text = try @import("../tools/text.zig").clean(scratch, message);

        var entry: logger.Log = .{
            .arena = .init(gpa),
            .time = std.Io.Timestamp.now(w.app.io(), .real),
            .message = undefined,
            .level = level,
            .attrs = .null,
        };
        errdefer entry.arena.deinit();
        const kept = try entry.arena.allocator().alloc(u8, text.len + data.len);
        @memcpy(kept[0..text.len], text);
        @memcpy(kept[text.len..], data);
        entry.message = kept[0..text.len];
        entry.encoded = kept[text.len..];
        if (!beforeAdd(w, &entry)) return entry.arena.deinit();
        // The batch has no limit of its own.
        _ = try w.batch.enqueue(entry);
    }

    /// Writes the queued logs now, in the caller.
    pub fn flush(w: *LogWriter) void {
        w.batch.writeAll() catch |err| std.log.warn("Failed to write logs: {t}", .{err});
    }

    fn run(w: *LogWriter) std.Io.Cancelable!void {
        const io = w.app.io();
        var trimmed = std.Io.Timestamp.now(io, .awake);
        while (true) {
            w.wake.waitTimeout(io, .{ .duration = .{ .raw = interval, .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
            w.wake.reset();
            // Thousands of inserts in one transaction would hold up all requests of this thread.
            if (worker.io(io).concurrent(flush, .{w})) |started| {
                var writing = started;
                writing.await(io);
            } else |_| w.flush();
            if (w.stopping.load(.acquire)) return;
            // This is the task that is awake anyway. As in Go, connections that were idle for 3 minutes are closed.
            const now = std.Io.Timestamp.now(io, .awake);
            if (trimmed.durationTo(now).toSeconds() < 60) continue;
            trimmed = now;
            for ([_]*@import("../db/Pool.zig"){ w.app.shared.data, w.app.shared.aux }) |pool| pool.trim(3) catch {};
            w.app.shared.idle_scripts.call(io);
            if (w.app.shared.return_memory) |give_back| give_back();
        }
    }

    fn beforeAdd(ptr: ?*anyopaque, entry: *logger.Log) bool {
        const w: *LogWriter = @ptrCast(@alignCast(ptr.?));
        const io = w.app.io();
        const settings = w.app.settings();
        defer settings.release();
        if (w.options.dev) {
            w.options.print(io, entry);
            // The handler takes every level in dev mode.
            if (@backingInt(entry.level) < settings.value.logs.min_level) return false;
        }
        if (settings.value.logs.max_days <= 0) return false;
        w.batch.mutex.lockUncancelable(io);
        const queued = w.batch.logs.items.len;
        w.batch.mutex.unlock(io);
        if (queued >= max_queued) return false;
        if (queued + 1 >= batch_size) w.wake.set(io);
        return true;
    }

    fn write(ptr: ?*anyopaque, entries: []const logger.Log) anyerror!void {
        const w: *LogWriter = @ptrCast(@alignCast(ptr.?));
        const snapshot = w.app.settings();
        defer snapshot.release();
        if (snapshot.value.logs.max_days == 0) return;

        // Until the transaction has ended, for its after hooks.
        var arena: std.heap.ArenaAllocator = .init(w.app.shared.gpa);
        defer arena.deinit();
        const Context = struct {
            arena: Allocator,
            entries: []const logger.Log,

            fn save(c: @This(), app: App) anyerror!void {
                for (c.entries) |entry| {
                    const model = try c.arena.create(Log);
                    const id = try db.generateDefaultRandomId(app.io());
                    model.* = .{
                        .id = try c.arena.dupe(u8, &id),
                        .level = @backingInt(entry.level),
                        .message = entry.message,
                        .data = entry.attrs,
                        .encoded = entry.encoded,
                        .created = .{ .ns = entry.time.nanoseconds },
                    };
                    var failure: events.Failure = .{};
                    db.auxSave(app, c.arena, model.model(), &failure) catch |err| {
                        std.log.warn("Failed to write log \"{s}\": {t} {s}", .{ entry.message, err, failure.message });
                    };
                }
            }
        };
        try w.app.auxRunInTransaction(Context{ .arena = arena.allocator(), .entries = entries }, Context.save);
    }

    fn setLevel(w: *LogWriter) void {
        const level: i64 = if (w.options.dev) dev_level else blk: {
            const snapshot = w.app.settings();
            defer snapshot.release();
            break :blk snapshot.value.logs.min_level;
        };
        w.batch.setLevel(@fromBackingInt(std.math.cast(i32, level) orelse std.math.maxInt(i32)));
    }

    /// The new level, and the logs that the new settings no longer keep.
    fn settingsReloaded(ptr: ?*anyopaque, e: *events.SettingsReloadEvent, chain: *events.SettingsReloadHook.Chain) anyerror!void {
        try chain.next();
        const w: *LogWriter = @ptrCast(@alignCast(ptr.?));
        w.setLevel();
        const snapshot = e.app.settings();
        defer snapshot.release();
        const logs = snapshot.value.logs;
        const before = DateTime.now(e.app.io()).addDate(0, 0, std.math.cast(i32, 0 -| logs.max_days) orelse std.math.minInt(i32));
        var buffer: [48]u8 = undefined;
        e.app.auxExec("DELETE FROM `_logs` WHERE `created` <= ? OR `level` < ?", &.{
            .{ .text = before.string(&buffer) }, .{ .integer = logs.min_level },
        }, null) catch |err| w.log(.warn, "Failed to cleanup old logs", &.{.{ .key = "error", .value = .{ .string = @errorName(err) } }});
        // No logs are kept: give the disk space back.
        if (logs.max_days == 0) e.app.auxExec("VACUUM", &.{}, null) catch |err| {
            w.log(.warn, "Failed to VACUUM aux database", &.{.{ .key = "error", .value = .{ .string = @errorName(err) } }});
        };
    }
};

/// What the "__pbLogsCleanup__" job does, every six hours ("0 */6 * * *"). `deleted` counts since the last VACUUM.
pub fn cleanup(app: App, arena: Allocator, deleted: *std.atomic.Value(i64)) !void {
    const max_days = blk: {
        const snapshot = app.settings();
        defer snapshot.release();
        break :blk snapshot.value.logs.max_days;
    };
    const old = try log_query.count(app, arena, &.{});
    try log_query.deleteOld(app, DateTime.now(app.io()).addDate(0, 0, std.math.cast(i32, 0 -| max_days) orelse std.math.minInt(i32)));
    const removed = @max(old - try log_query.count(app, arena, &.{}), 0);
    if (deleted.fetchAdd(removed, .monotonic) + removed >= 50000) {
        deleted.store(0, .monotonic);
        try app.auxExec("VACUUM", &.{}, null);
    }
    // Keeps the WAL file from growing after a large delete.
    try app.auxExec("PRAGMA wal_checkpoint(TRUNCATE)", &.{}, null);
}

/// Prints to stderr, with colors on a terminal. The data is written as JSON, where Go writes a Go map.
pub fn printLog(io: std.Io, entry: *const logger.Log) void {
    var buffer: [512]u8 = undefined;
    const locked = io.lockStderr(&buffer, null) catch return;
    defer io.unlockStderr();
    printTo(locked.terminal(), entry) catch {};
}

fn printTo(terminal: std.Io.Terminal, entry: *const logger.Log) !void {
    const out = terminal.writer;
    const color: std.Io.Terminal.Color, const label: Bytes = switch (entry.level) {
        .debug => .{ .bright_black, "DEBUG " },
        .info => .{ .white, "INFO " },
        .warn => .{ .yellow, "WARN " },
        .err => .{ .red, "ERROR " },
        else => .{ .cyan, "" },
    };
    try terminal.setColor(.bold);
    try terminal.setColor(color);
    if (label.len > 0) try out.writeAll(label) else try out.print("[{d}] ", .{@backingInt(entry.level)});
    try terminal.setColor(.reset);
    try terminal.setColor(if (entry.level == .debug or entry.level == .info) .white else color);
    try out.writeAll(entry.message);
    try terminal.setColor(.reset);
    try out.writeByte('\n');

    const data = entry.attrs;
    if (data != .object or data.object.count() == 0) return;
    const request = if (data.object.get("type")) |t| t == .string and std.mem.eql(u8, t.string, "request") else false;
    var scratch: [4096]u8 = undefined;
    var allocator: std.heap.FixedBufferAllocator = .init(&scratch);
    if (request) {
        var padding: usize = 0;
        for ([_]Bytes{ "error", "details" }) |key| {
            const value = data.object.get(key) orelse continue;
            if (value == .null) continue;
            try terminal.setColor(.bright_red);
            try out.splatByteAll(' ', padding);
            try out.writeAll("└─ ");
            if (value == .string) try out.writeAll(value.string) else try value.writeOrdered(allocator.allocator(), out, true);
            try terminal.setColor(.reset);
            try out.writeByte('\n');
            padding += 3;
        }
    } else {
        try terminal.setColor(.bright_black);
        try out.writeAll("└─ ");
        try data.writeOrdered(allocator.allocator(), out, true);
        try terminal.setColor(.reset);
        try out.writeByte('\n');
    }
}

// Ported from: core/log_printer_test.go
const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;
const settings_query = @import("settings_query.zig");

const Seen = struct {
    var printed: [4]i32 = undefined;
    var printed_len: usize = 0;

    persisted: [4]i64 = undefined,
    persisted_len: usize = 0,

    fn print(_: std.Io, entry: *const logger.Log) void {
        if (printed_len < printed.len) printed[printed_len] = @backingInt(entry.level);
        printed_len += 1;
    }

    fn saved(ptr: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
        const seen: *Seen = @ptrCast(@alignCast(ptr.?));
        if (e.model == .custom and std.mem.eql(u8, e.model.tableName(), "_logs")) {
            const model: *Log = @ptrCast(@alignCast(e.model.custom.ptr));
            seen.persisted[seen.persisted_len] = model.level;
            seen.persisted_len += 1;
        }
        return chain.next();
    }
};

test "TestBaseAppLoggerLevelDevPrint" {
    const level = 4;
    for ([_]bool{ true, false }) |dev| {
        var t = try TestApp.init();
        defer t.deinit();
        const arena = t.arena.allocator();
        try settings_query.reload(t.app, arena);
        const writer = try LogWriter.init(t.app, .{ .dev = dev, .print = Seen.print });
        defer writer.deinit();

        var s = try settings_query.cloneCurrent(t.app, arena);
        s.logs.min_level = level;
        var failure: events.Failure = .{};
        try settings_query.save(t.app, arena, &s, &failure);

        var seen: Seen = .{};
        _ = try t.app.hooks().on_model_after_create_success.bind(.{ .ctx = &seen, .call = Seen.saved });
        Seen.printed_len = 0;
        for ([_]i32{ level - 1, level, level + 1 }) |l| writer.log(@fromBackingInt(l), "test", &.{});
        writer.flush();

        try testing.expectEqualSlices(i64, &.{ level, level + 1 }, seen.persisted[0..seen.persisted_len]);
        try testing.expectEqualSlices(i32, if (dev) &.{ level - 1, level, level + 1 } else &.{}, Seen.printed[0..Seen.printed_len]);
    }
}

test "the queue is bounded and the task writes it on deinit" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try log_query.stubLogs(t.app);
    {
        const writer = try LogWriter.init(t.app, .{});
        defer writer.deinit();
        for (0..max_queued + 5) |_| writer.log(.info, "x", &.{});
        try testing.expectEqual(max_queued, writer.batch.logs.items.len);
        writer.batch.mutex.lockUncancelable(testing.io);
        for (writer.batch.logs.items[3..]) |entry| entry.arena.deinit();
        writer.batch.logs.shrinkRetainingCapacity(3);
        writer.batch.mutex.unlock(testing.io);
        writer.wake.reset();
        try writer.start();
    }
    try testing.expectEqual(5, try log_query.count(t.app, arena, &.{}));
}
