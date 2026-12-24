//! Where slow work runs. zio starts `io.concurrent` as a fiber, and a fiber that computes for long holds up all others of its
//! thread. Password hashes, images and other long work is therefore started with the `Io` of this file: on zio it uses worker threads.
const std = @import("std");
const zio = @import("zio");

/// The same event loop, but `concurrent` and `async` run on a worker thread. Any other `Io` is returned as it is.
pub fn io(caller: std.Io) std.Io {
    const runtime = zio.Runtime.fromIo(caller) orelse return caller;
    return runtime.blockingIo();
}

test "other fibers go on while a password is hashed" {
    const bcrypt = @import("security/bcrypt.zig");
    const runtime = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(1) });
    defer runtime.deinit();
    const loop = runtime.io();

    const Hashing = struct {
        fn run(i: std.Io, done: *std.atomic.Value(bool)) anyerror!void {
            defer done.store(true, .release);
            const hashed = try bcrypt.hash(i, "secret", 8);
            if (!try bcrypt.verify(i, "secret", &hashed)) return error.WrongHash;
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var task = try loop.concurrent(Hashing.run, .{ loop, &done });
    var turns: usize = 0;
    while (!done.load(.acquire)) : (turns += 1) try zio.yield();
    try task.await(loop);
    // A blocked thread would give two or three turns.
    try std.testing.expect(turns > 100);
}
