// Ported from: apis/file.go createThumb (its semaphore and singleflight group)
//! How thumbs are made: one at a time for each thumb, however many ask for it, and a bounded number at the
//! same time for the whole app.
const ThumbQueue = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// PB_THUMBS_MAX_WORKERS; 0 is the number of processors and two.
max_workers: usize = 0,
/// PB_THUMBS_MAX_WAIT in seconds: how long one waits for its turn.
max_wait: i64 = 60,
/// PB_THUMBS_MAX_SOURCE_PIXELS; 0 is 100 Mi.
max_pixels: u64 = 0,
mutex: std.Io.Mutex = .init,
/// Guarded by mutex: the thumbs being made, at most one for each request that runs.
jobs: std.ArrayList(*Job) = .empty,
turns: std.Io.Semaphore = .{},
started: bool = false,

const Job = struct {
    key: Bytes,
    done: std.Io.Event = .unset,
    /// Written by the one who makes the thumb, before `done`.
    failure: ?anyerror = null,
    /// Guarded by the mutex of the queue.
    users: usize = 1,
};

/// Only when nothing runs.
pub fn deinit(queue: *ThumbQueue, gpa: Allocator) void {
    std.debug.assert(queue.jobs.items.len == 0);
    queue.jobs.deinit(gpa);
}

/// Runs `make(context)` unless it already runs for `key`; then its outcome is that of this call too.
/// error.Timeout when there was no turn in time.
pub fn run(queue: *ThumbQueue, io: std.Io, gpa: Allocator, key: Bytes, context: anytype, comptime make: fn (@TypeOf(context)) anyerror!void) anyerror!void {
    try queue.mutex.lock(io);
    for (queue.jobs.items) |job| {
        if (!std.mem.eql(u8, job.key, key)) continue;
        job.users += 1;
        queue.mutex.unlock(io);
        defer queue.leave(io, gpa, job);
        try job.done.wait(io);
        return job.failure orelse {};
    }
    const job = queue.add(gpa, key) catch |err| {
        queue.mutex.unlock(io);
        return err;
    };
    queue.mutex.unlock(io);
    defer queue.leave(io, gpa, job);
    queue.inTurn(io, context, make) catch |err| {
        job.failure = err;
    };
    // Whoever comes now finds the thumb, or tries again.
    queue.mutex.lockUncancelable(io);
    for (queue.jobs.items, 0..) |other, i| if (other == job) {
        _ = queue.jobs.swapRemove(i);
        break;
    };
    queue.mutex.unlock(io);
    job.done.set(io);
    return job.failure orelse {};
}

/// The caller holds the mutex.
fn add(queue: *ThumbQueue, gpa: Allocator, key: Bytes) !*Job {
    if (!queue.started) {
        queue.turns.permits = if (queue.max_workers > 0) queue.max_workers else (std.Thread.getCpuCount() catch 1) + 2;
        queue.started = true;
    }
    const job = try gpa.create(Job);
    errdefer gpa.destroy(job);
    const own = try gpa.dupe(u8, key);
    errdefer gpa.free(own);
    job.* = .{ .key = own };
    try queue.jobs.append(gpa, job);
    return job;
}

fn leave(queue: *ThumbQueue, io: std.Io, gpa: Allocator, job: *Job) void {
    queue.mutex.lockUncancelable(io);
    job.users -= 1;
    const last = job.users == 0;
    queue.mutex.unlock(io);
    if (!last) return;
    gpa.free(job.key);
    gpa.destroy(job);
}

fn inTurn(queue: *ThumbQueue, io: std.Io, context: anytype, comptime make: fn (@TypeOf(context)) anyerror!void) anyerror!void {
    try queue.turns.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(queue.max_wait), .clock = .awake } });
    defer queue.turns.post(io);
    try make(context);
}

test "one job for each key and a bounded number of them" {
    const io = std.testing.io;
    var queue: ThumbQueue = .{ .max_workers = 1 };
    defer queue.deinit(std.testing.allocator);
    const Work = struct {
        made: std.atomic.Value(u32) = .init(0),
        entered: std.Io.Event = .unset,
        leave: std.Io.Event = .unset,
        fails: bool = false,

        fn make(work: *@This()) anyerror!void {
            _ = work.made.fetchAdd(1, .monotonic);
            work.entered.set(std.testing.io);
            try work.leave.wait(std.testing.io);
            if (work.fails) return error.Broken;
        }
        fn run(work: *@This(), q: *ThumbQueue, key: Bytes) anyerror!void {
            try q.run(std.testing.io, std.testing.allocator, key, work, make);
        }
    };
    var work: Work = .{ .fails = true };
    var first = try io.concurrent(Work.run, .{ &work, &queue, "a" });
    try work.entered.wait(io);
    var same = try io.concurrent(Work.run, .{ &work, &queue, "a" });
    // Until the second has joined the first.
    while (true) {
        try queue.mutex.lock(io);
        const users = queue.jobs.items[0].users;
        queue.mutex.unlock(io);
        if (users == 2) break;
        try std.Thread.yield();
    }
    // No turn is free and none is waited for.
    queue.max_wait = 0;
    var other: Work = .{};
    try std.testing.expectError(error.Timeout, other.run(&queue, "b"));
    work.leave.set(io);
    try std.testing.expectError(error.Broken, first.await(io));
    try std.testing.expectError(error.Broken, same.await(io));
    try std.testing.expectEqual(1, work.made.load(.monotonic));
    try std.testing.expectEqual(0, other.made.load(.monotonic));
    other.leave.set(io);
    try other.run(&queue, "b");
}

fn once(gpa: Allocator) !void {
    var queue: ThumbQueue = .{ .max_workers = 1 };
    defer queue.deinit(gpa);
    const Nothing = struct {
        fn make(_: void) anyerror!void {}
    };
    try queue.run(std.testing.io, gpa, "a", {}, Nothing.make);
}

test "the queue survives every failed allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, once, .{});
}
