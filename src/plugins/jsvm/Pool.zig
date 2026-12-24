// Ported from: plugins/jsvm/pool.go
//! Engines that handlers lease, each for one call. A handler is added as its source text before the first lease
//! and compiled once in each engine that runs it.
//!
//! `State` is what the bindings keep for each engine. It has `Context`, `init(state: *State, context: Context,
//! engine: *Engine) !void`, which binds the globals, and `deinit(state: *State, engine: *Engine) void`.
const std = @import("std");
const Engine = @import("engine.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

pub const Options = struct {
    /// Handlers of depth 0 that run at once. Each of them and each handler inside one has an engine of its own.
    max: u32 = 16,
    /// Engines that `trim` leaves when nothing runs. Until then all are kept, because a new one costs much more than a call.
    idle: u32 = 4,
    /// Handlers that run inside one another at most, as when a hook saves a record that has the same hook.
    max_depth: u8 = 16,
    engine: Engine.Options = .{},
};

pub fn Pool(comptime State: type) type {
    return struct {
        const Self = @This();

        const Source = struct { source: Bytes, filename: [:0]const u8 };

        const Slot = struct {
            engine: *Engine,
            state: State,
            /// By handler; undefined until the handler first runs here.
            functions: std.ArrayList(Engine.Value) = .empty,
            next: ?*Slot = null,
            /// The round of `trim` in which it was last given back.
            used: u32 = 0,
        };

        /// One engine for the caller alone until `release`.
        pub const Lease = struct {
            pool: *Self,
            slot: *Slot,
            /// 0 for a handler that no handler called.
            depth: u8,

            pub fn engine(lease: Lease) *Engine {
                return lease.slot.engine;
            }

            pub fn state(lease: Lease) *State {
                return &lease.slot.state;
            }

            /// The function of a handler, lent.
            pub fn function(lease: Lease, handler: u32) anyerror!Engine.Value {
                const slot = lease.slot;
                if (handler >= slot.functions.items.len) {
                    try slot.functions.appendNTimes(lease.pool.gpa, .undef, lease.pool.sources.items.len - slot.functions.items.len);
                }
                if (slot.functions.items[handler].isUndefined()) {
                    const source = lease.pool.sources.items[handler];
                    slot.functions.items[handler] = try slot.engine.compileFunction(source.source, source.filename);
                }
                return slot.functions.items[handler];
            }

            pub fn release(lease: Lease) void {
                lease.pool.giveBack(lease.slot, lease.depth);
            }
        };

        gpa: Allocator,
        io: Io,
        options: Options,
        context: State.Context,
        /// Owns the texts of `sources`.
        arena: std.heap.ArenaAllocator,
        /// Not changed after the first lease.
        sources: std.ArrayList(Source) = .empty,
        /// Set when the server stops: running scripts end.
        stopping: std.atomic.Value(bool) = .init(false),
        mutex: Io.Mutex = .init,
        freed: Io.Condition = .init,
        /// Guarded by `mutex`, like the two counts.
        first_idle: ?*Slot = null,
        idle_count: u32 = 0,
        /// How often `trim` was called.
        round: u32 = 0,
        /// Leases of depth 0.
        /// The engines made so far.
        made: u32 = 0,
        outer: u32 = 0,

        /// `gpa` must be thread safe. The pool must not move once it has been leased from.
        pub fn init(gpa: Allocator, io: Io, context: State.Context, options: Options) Self {
            return .{ .gpa = gpa, .io = io, .options = options, .context = context, .arena = .init(gpa) };
        }

        /// Every lease must have been released.
        pub fn deinit(pool: *Self) void {
            while (pool.first_idle) |slot| {
                pool.first_idle = slot.next;
                pool.destroy(slot);
            }
            pool.sources.deinit(pool.gpa);
            pool.arena.deinit();
        }

        /// The number to lease the handler by. Only before the first lease.
        pub fn add(pool: *Self, source: Bytes, filename: Bytes) Allocator.Error!u32 {
            const arena = pool.arena.allocator();
            const index = std.math.cast(u32, pool.sources.items.len) orelse return error.OutOfMemory;
            try pool.sources.append(pool.gpa, .{
                .source = try arena.dupe(u8, source),
                .filename = try arena.dupeSentinel(u8, filename, 0),
            });
            return index;
        }

        /// An engine of its own for a handler that runs at `depth`. At the limit a handler of depth 0 waits for one;
        /// a deeper one never waits, as the engines it would wait for may wait for it.
        pub fn acquire(pool: *Self, depth: u8) anyerror!Lease {
            if (depth >= pool.options.max_depth) return error.HandlersTooDeep;
            const room = try pool.options.engine.room(depth);
            const idle = try pool.take(depth);
            errdefer if (depth == 0) pool.leaveOuter();
            const slot = idle orelse try pool.create(room);
            slot.engine.enter(room);
            slot.engine.interrupt = &pool.stopping;
            return .{ .pool = pool, .slot = slot, .depth = depth };
        }

        /// Counts a lease of depth 0, after waiting for one to end if there are `max`, and gives an idle slot if
        /// there is one.
        fn take(pool: *Self, depth: u8) Io.Cancelable!?*Slot {
            try pool.mutex.lock(pool.io);
            defer pool.mutex.unlock(pool.io);
            if (depth == 0) {
                while (pool.outer >= pool.options.max) try pool.freed.wait(pool.io, &pool.mutex);
                pool.outer += 1;
            }
            const slot = pool.first_idle orelse return null;
            pool.first_idle = slot.next;
            pool.idle_count -= 1;
            return slot;
        }

        fn leaveOuter(pool: *Self) void {
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            pool.outer -= 1;
            pool.freed.signal(pool.io);
        }

        fn create(pool: *Self, room: usize) anyerror!*Slot {
            _ = @atomicRmw(u32, &pool.made, .Add, 1, .monotonic);
            const slot = try pool.gpa.create(Slot);
            errdefer pool.gpa.destroy(slot);
            const engine = try Engine.init(pool.gpa, pool.options.engine);
            errdefer engine.deinit();
            slot.* = .{ .engine = engine, .state = undefined };
            engine.enter(room);
            try slot.state.init(pool.context, engine);
            return slot;
        }

        /// Keeps the slot or destroys it.
        fn giveBack(pool: *Self, slot: *Slot, depth: u8) void {
            slot.engine.leave();
            const kept = pool.keep(slot);
            if (depth == 0) pool.leaveOuter();
            if (!kept) pool.destroy(slot);
        }

        fn keep(pool: *Self, slot: *Slot) bool {
            // What scripts keep in globals grows an engine; one that took half of its limit is not kept.
            if (slot.engine.broken or slot.engine.allocated >= pool.options.engine.memory_limit / 2) return false;
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            slot.used = pool.round;
            slot.next = pool.first_idle;
            pool.first_idle = slot;
            pool.idle_count += 1;
            return true;
        }

        /// Destroys the engines that nobody used in the last `rounds` calls, except the `idle` ones used last.
        pub fn trim(pool: *Self, rounds: u32) void {
            var unused = pool.takeUnused(rounds);
            while (unused) |slot| {
                unused = slot.next;
                pool.destroy(slot);
            }
        }

        fn takeUnused(pool: *Self, rounds: u32) ?*Slot {
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            pool.round +%= 1;
            // The one used last is first, so all after the first unused one are unused too.
            var link = &pool.first_idle;
            var kept: u32 = 0;
            while (link.*) |slot| : (kept += 1) {
                if (kept >= pool.options.idle and pool.round -% slot.used > rounds) break;
                link = &slot.next;
            }
            pool.idle_count = kept;
            defer link.* = null;
            return link.*;
        }

        fn destroy(pool: *Self, slot: *Slot) void {
            for (slot.functions.items) |function| slot.engine.free(function);
            slot.functions.deinit(pool.gpa);
            slot.state.deinit(slot.engine);
            slot.engine.deinit();
            pool.gpa.destroy(slot);
        }
    };
}

const testing = std.testing;
const zio = @import("zio");

/// What the tests bind: `wait()`, `nested(n)` and `whoami()`.
const TestState = struct {
    const Context = *Shared;
    const Shared = struct {
        pool: *Pool(TestState) = undefined,
        most: std.atomic.Value(u32) = .init(0),
        engines: std.atomic.Value(u32) = .init(0),
    };

    shared: *Shared,
    depth: u8 = 0,

    fn init(state: *TestState, shared: *Shared, engine: *Engine) !void {
        state.* = .{ .shared = shared };
        engine.user = state;
        const global = engine.global();
        defer engine.free(global);
        try engine.setFunction(global, "wait", wait);
        try engine.setFunction(global, "nested", nested);
        const now = shared.engines.fetchAdd(1, .monotonic) + 1;
        _ = shared.most.fetchMax(now, .monotonic);
    }

    fn deinit(state: *TestState, _: *Engine) void {
        _ = state.shared.engines.fetchSub(1, .monotonic);
    }

    fn wait(_: *Engine.Call) !void {
        try zio.yield();
    }

    /// Runs handler 0 in another engine, as a save in a hook does.
    fn nested(call: *Engine.Call, value: i64) !i64 {
        const state: *TestState = @ptrCast(@alignCast(call.engine.user.?)); // set by `init`
        const lease = try state.shared.pool.acquire(state.depth + 1);
        defer lease.release();
        lease.state().depth = lease.depth;
        const result = try lease.engine().call(try lease.function(0), .undef, &.{.integer(value)});
        defer lease.engine().free(result);
        return lease.engine().toInt(result);
    }
};

/// Keeps `value` in a global over waits and nested handlers and gives it back.
const echo_handler =
    \\(value) => { globalThis.current = value; for (let i = 0; i < 5; i++) { wait(); if (current !== value) return -1 } return current }
;
const outer_handler =
    \\(value) => { globalThis.current = value; wait(); const inner = nested(value + 1000); return current === value && inner === value + 1000 ? value : -1 }
;

fn worker(pool: *Pool(TestState), first: i64) anyerror!void {
    for (0..10) |round| {
        const value = first * 100 + @as(i64, @intCast(round));
        const lease = try pool.acquire(0);
        defer lease.release();
        lease.state().depth = 0; // The engine may have run a nested handler before.
        const result = try lease.engine().call(try lease.function(@intCast(round % 2)), .undef, &.{.integer(value)});
        defer lease.engine().free(result);
        try testing.expectEqual(value, try lease.engine().toInt(result));
    }
}

test "many fibers, few engines, no mixing of state" {
    const runtime = try zio.Runtime.init(testing.allocator, .{ .executors = .exact(4) });
    defer runtime.deinit();
    const loop = runtime.io();
    var shared: TestState.Shared = .{};
    var pool: Pool(TestState) = .init(testing.allocator, loop, &shared, .{ .max = 3, .idle = 2 });
    defer pool.deinit();
    shared.pool = &pool;
    try testing.expectEqual(0, try pool.add(echo_handler, "echo.js"));
    try testing.expectEqual(1, try pool.add(outer_handler, "outer.js"));

    var tasks: [40]Io.Future(anyerror!void) = undefined;
    for (&tasks, 0..) |*task, i| task.* = try loop.concurrent(worker, .{ &pool, @as(i64, @intCast(i)) });
    for (&tasks) |*task| try task.await(loop);
    // Three of depth 0 and at most one inside each of them.
    const made = shared.most.load(.monotonic);
    try testing.expect(made <= 6);
    // All are kept until nobody used them for some rounds.
    pool.trim(1);
    try testing.expectEqual(made, shared.engines.load(.monotonic));
    try testing.expectEqual(made, pool.idle_count);
    pool.trim(1);
    try testing.expectEqual(2, shared.engines.load(.monotonic));
    try testing.expectEqual(2, pool.idle_count);
    try worker(&pool, 41);
    try testing.expectEqual(2, pool.idle_count);
    try testing.expectEqual(0, pool.outer);
}

test "handlers in handlers are limited and a stopping pool ends scripts" {
    var shared: TestState.Shared = .{};
    var pool: Pool(TestState) = .init(testing.allocator, testing.io, &shared, .{ .max = 1, .max_depth = 4 });
    defer pool.deinit();
    shared.pool = &pool;
    _ = try pool.add("(value) => nested(value)", "self.js");
    _ = try pool.add("() => { while (true) {} }", "loop.js");

    const lease = try pool.acquire(0);
    defer lease.release();
    try testing.expectError(error.HandlersTooDeep, lease.engine().call(try lease.function(0), .undef, &.{.integer(1)}));
    pool.stopping.store(true, .monotonic);
    try testing.expectError(error.Interrupted, lease.engine().call(try lease.function(1), .undef, &.{}));
}

fn oneLease(gpa: Allocator) !void {
    var shared: TestState.Shared = .{};
    var pool: Pool(TestState) = .init(gpa, testing.io, &shared, .{ .idle = 1 });
    defer pool.deinit();
    shared.pool = &pool;
    const handler = try pool.add("(a) => a", "a.js");
    const lease = try pool.acquire(0);
    defer lease.release();
    _ = try lease.function(handler);
}

test "a pool frees everything when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, oneLease, .{});
}

test "an engine that ran out of memory is dropped" {
    var shared: TestState.Shared = .{};
    var pool: Pool(TestState) = .init(testing.allocator, testing.io, &shared, .{ .engine = .{ .memory_limit = 8 << 20 } });
    defer pool.deinit();
    shared.pool = &pool;
    const hoard = try pool.add("(n) => { if (!n) return 1; const all = []; for (;;) all.push(new Array(1000).fill(1)) }", "test.js");
    {
        const lease = try pool.acquire(0);
        defer lease.release();
        try testing.expectError(error.OutOfMemory, lease.engine().call(try lease.function(hoard), .undef, &.{.integer(1)}));
    }
    try testing.expectEqual(0, shared.engines.load(.monotonic));
    const lease = try pool.acquire(0);
    defer lease.release();
    const result = try lease.engine().call(try lease.function(hoard), .undef, &.{.integer(0)});
    lease.engine().free(result);
}
