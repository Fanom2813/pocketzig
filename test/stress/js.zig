//! What a script handler costs for each record: 30 records of a list, a handler that reads two fields and sets one.
//! js <data dir with PocketBase's test data, to be changed> <dir for the hook file> [lists]
//! js <data dir> <dir> enrich : lists of 30 and 1,000 records through the enrich hooks, with 1 and 32 fibers.
const std = @import("std");
const pocketzig = @import("pocketzig");
const zio = @import("zio");
const jsvm = pocketzig.plugins.jsvm;
const App = pocketzig.core.App;
const Record = pocketzig.core.Record;
const Plugin = pocketzig.plugins.jsvm.Plugin;

const rows = 30;
const hook =
    \\onRecordValidate((e) => {
    \\    const r = e.record
    \\    r.set("title", r.getString("title") + r.getString("id"))
    \\    e.next()
    \\}, "demo2")
;

pub fn main(init: std.process.Init) !void {
    // The allocator of a release build; `init.gpa` of a safe build checks for leaks and is slow.
    const gpa = std.heap.smp_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.MissingArgument;
    if (args.len > 3 and std.mem.eql(u8, args[3], "enrich")) return enrichCase(gpa, io, args[1], args[2]);
    const lists = if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else 2000;

    const app = try App.open(gpa, io, args[1], .{});
    defer app.close();
    var setup: std.heap.ArenaAllocator = .init(gpa);
    defer setup.deinit();
    const collection = try pocketzig.core.collections.findByNameOrId(app, setup.allocator(), "demo2");

    var hooks_dir = try std.Io.Dir.cwd().createDirPathOpen(io, args[2], .{});
    defer hooks_dir.close(io);
    try hooks_dir.writeFile(io, .{ .sub_path = "bench.pb.js", .data = hook });

    try measure(app, "without a handler", collection, lists, null);
    // Counts what the plugin takes from the allocator; one thread uses it.
    var counter: std.testing.FailingAllocator = .init(gpa, .{});
    var plugin: Plugin = undefined;
    try plugin.init(counter.allocator(), app, .{ .hooks_dir = args[2] });
    defer plugin.deinit();
    // The first list makes the engine and compiles the handler.
    try measure(app, "the first list", collection, 1, &counter);
    try measure(app, "with the handler", collection, lists, &counter);
}

fn measure(app: App, name: []const u8, collection: anytype, lists: u32, counter: ?*std.testing.FailingAllocator) !void {
    const io = app.io();
    var request: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer request.deinit();
    const before = if (counter) |c| .{ c.allocations, c.allocated_bytes, c.allocated_bytes - c.freed_bytes } else .{ 0, 0, 0 };
    var arena_bytes: usize = 0;
    const start = std.Io.Timestamp.now(io, .awake);
    for (0..lists) |_| {
        defer _ = request.reset(.retain_capacity);
        const arena = request.allocator();
        for (0..rows) |_| {
            const record = try Record.init(arena, io, collection);
            record.id = "achvryl401bhse3";
            try record.set("title", .{ .text = "a title of a usual length" });
            const hook_of_app = &app.hooks().on_record_validate;
            const Event = std.meta.Child(@FieldType(@TypeOf(hook_of_app.*).Chain, "event"));
            var failure: std.meta.Child(@FieldType(Event, "failure")) = .{};
            var event: Event = .{ .app = app, .arena = arena, .record = record, .type = .validate, .failure = &failure };
            try hook_of_app.trigger(arena, &event, &.{ collection.name, collection.id }, &.{});
        }
        arena_bytes = @max(arena_bytes, request.queryCapacity());
    }
    const spent: u64 = @intCast(@max(0, start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds()));
    const records = @as(u64, lists) * rows;
    std.debug.print("{s}: {d} ns for each record, request arena {d} bytes for each record\n", .{ name, spent / records, arena_bytes / rows });
    if (counter) |c| std.debug.print("  plugin: {d:.2} allocations and {d} bytes allocated for each record, {d} bytes more held after\n", .{
        @as(f64, @floatFromInt(c.allocations - before[0])) / @as(f64, @floatFromInt(records)),
        (c.allocated_bytes - before[1]) / records,
        @as(i64, @intCast(c.allocated_bytes - c.freed_bytes)) - @as(i64, @intCast(before[2])),
    });
}

const enrich_hook =
    \\onRecordEnrich((e) => {
    \\    e.record.set("title", e.record.getString("title") + " by " + e.record.getString("author")); e.next()
    \\}, "demo2")
;

/// The stack left at the innermost and outermost level of the last list; the probe runs inside every level.
var stack_low: usize = std.math.maxInt(usize);
var stack_high: usize = 0;

const EnrichEvent = pocketzig.core.events.RecordEnrichEvent;

fn probeHandler(_: ?*anyopaque, _: *EnrichEvent, chain: *pocketzig.core.events.RecordEnrichHook.Chain) anyerror!void {
    if (jsvm.stackLeft()) |left| {
        stack_low = @min(stack_low, left);
        stack_high = @max(stack_high, left);
    }
    try chain.next();
}

fn enrichCase(gpa: std.mem.Allocator, outer_io: std.Io, data_dir: []const u8, dir: []const u8) !void {
    var hooks_dir = try std.Io.Dir.cwd().createDirPathOpen(outer_io, dir, .{});
    defer hooks_dir.close(outer_io);
    try hooks_dir.writeFile(outer_io, .{ .sub_path = "bench.pb.js", .data = enrich_hook });
    const runtime = try zio.Runtime.init(gpa, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const app = try App.open(gpa, io, data_dir, .{});
    defer app.close();
    // What the same lists cost with no handler, to take from the numbers below.
    for ([_]usize{ 30, 1000 }) |size| {
        const lists: usize = if (size == 30) 200 else 10;
        try runFibers(app, size, 1, 2);
        var counter = try Instructions.start();
        try runFibers(app, size, 1, lists);
        std.debug.print("{d} records, no handler: {d} instructions per record\n", .{ size, counter.stop() / (size * lists) });
    }
    var plugin: Plugin = undefined;
    try plugin.init(gpa, app, .{ .hooks_dir = dir });
    defer plugin.deinit();
    _ = try app.hooks().on_record_enrich.bind(.{ .priority = 1000, .call = probeHandler });

    for ([_]usize{ 30, 1000 }) |size| for ([_]usize{ 1, 32 }) |fibers| {
        const lists: usize = if (size == 30) 200 else 10;
        try runFibers(app, size, fibers, 2); // warm-up
        const made = plugin.pool.made;
        stack_low = std.math.maxInt(usize);
        stack_high = 0;
        var counter = try Instructions.start();
        try runFibers(app, size, fibers, lists);
        const spent = counter.stop();
        std.debug.print("{d} records, {d} fibers: {d} instructions per record, engines made after warm-up {d}, stack per level {d} bytes, lowest stack left {d}\n", .{
            size,                     fibers, spent / (size * fibers * lists), plugin.pool.made - made,
            (stack_high - stack_low) / (size - 1), stack_low,
        });
    };
}

fn runFibers(app: App, size: usize, fibers: usize, lists: usize) !void {
    const io = app.io();
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    var failed: std.atomic.Value(u32) = .init(0);
    for (0..fibers) |_| try group.concurrent(io, enrichLists, .{ app, size, lists, &failed });
    try group.await(io);
    if (failed.load(.monotonic) != 0) return error.EnrichFailed;
}

fn enrichLists(app: App, size: usize, lists: usize, failed: *std.atomic.Value(u32)) std.Io.Cancelable!void {
    enrichOften(app, size, lists) catch |err| {
        std.debug.print("enrich failed: {t}\n", .{err});
        _ = failed.fetchAdd(1, .monotonic);
    };
}

fn enrichOften(app: App, size: usize, lists: usize) !void {
    var request: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer request.deinit();
    for (0..lists) |_| {
        defer _ = request.reset(.retain_capacity);
        const arena = request.allocator();
        var snapshot = try app.collections();
        defer snapshot.release();
        const collection = try pocketzig.core.collections.findByNameOrId(app, arena, "demo2");
        const records = try arena.alloc(*Record, size);
        for (records) |*record| {
            record.* = try Record.init(arena, app.io(), collection);
            try record.*.set("title", .{ .text = "a title of a usual length" });
        }
        var info: pocketzig.core.RequestInfo = .{};
        try jsvm.record_enrich.enrichRecords(.{ .app = app, .arena = arena, .collections = snapshot, .request_info = &info }, records, &.{});
    }
}

/// The instructions of this process in user space, of all its threads started after.
const Instructions = struct {
    fd: i32,

    fn start() !Instructions {
        const linux = std.os.linux;
        var attr: linux.perf_event_attr = .{
            .type = .HARDWARE,
            .config = @intFromEnum(linux.PERF.COUNT.HW.INSTRUCTIONS),
            .flags = .{ .inherit = true, .exclude_kernel = true, .exclude_hv = true },
        };
        const result = linux.perf_event_open(&attr, 0, -1, -1, 0);
        if (linux.errno(result) != .SUCCESS) return error.NoCounter;
        return .{ .fd = @intCast(result) }; // a file descriptor
    }

    fn stop(counter: *Instructions) u64 {
        var value: u64 = 0;
        _ = std.os.linux.read(counter.fd, std.mem.asBytes(&value), @sizeOf(u64));
        _ = std.os.linux.close(counter.fd);
        return value;
    }
};
