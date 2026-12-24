//! A shared object that many readers take without a lock and a writer replaces.
const std = @import("std");

/// `T` counts its users: `acquire(*T) *T` and `release(*T) void`.
pub fn Published(comptime T: type) type {
    return struct {
        const Self = @This();

        current: std.atomic.Value(?*T) = .init(null),
        /// Readers between loading `current` and acquiring it, on two sides so that a writer never waits for newcomers.
        readers: [2]std.atomic.Value(usize) = @splat(.init(0)),
        side: std.atomic.Value(usize) = .init(0),
        writer: std.Io.Mutex = .init,

        /// The object of this moment, for the caller to release.
        pub fn acquire(p: *Self) ?*T {
            const side = p.side.load(.seq_cst) & 1;
            _ = p.readers[side].fetchAdd(1, .seq_cst);
            defer _ = p.readers[side].fetchSub(1, .seq_cst);
            return if (p.current.load(.seq_cst)) |object| object.acquire() else null;
        }

        /// Takes over the caller's reference of `next`.
        pub fn publish(p: *Self, io: std.Io, next: ?*T) void {
            p.writer.lockUncancelable(io);
            defer p.writer.unlock(io);
            const old = p.current.swap(next, .seq_cst) orelse return;
            // A reader may have loaded `old` and not acquired it yet: wait until each side was seen empty.
            for (0..2) |_| {
                const side = p.side.fetchAdd(1, .seq_cst) & 1;
                while (p.readers[side].load(.seq_cst) != 0) std.Thread.yield() catch {};
            }
            old.release();
        }
    };
}
