// Ported from: tools/hook/event.go, hook.go, tagged.go
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Tags = []const Bytes;
fn matches(filter: Tags, tags: Tags) bool {
    if (filter.len == 0) return true;
    for (filter) |f| for (tags) |t| {
        if (std.mem.eql(u8, f, t)) return true;
    };
    return false;
}

fn dupeTags(gpa: Allocator, tags: Tags) Allocator.Error!Tags {
    const result = try gpa.alloc(Bytes, tags.len);
    errdefer gpa.free(result);
    var n: usize = 0;
    errdefer for (result[0..n]) |tag| gpa.free(tag);
    for (tags) |tag| {
        result[n] = try gpa.dupe(u8, tag);
        n += 1;
    }
    return result;
}

pub fn Hook(comptime EventType: type) type {
    return struct {
        const Self = @This();
        pub const Handler = struct {
            id: Bytes = "",
            priority: i32 = 0,
            ctx: ?*anyopaque = null,
            call: *const fn (?*anyopaque, *EventType, *Chain) anyerror!void,
            tags: Tags = &.{},
            fn less(_: void, left: Handler, right: Handler) bool {
                return left.priority < right.priority;
            }
        };
        pub const Chain = struct {
            event: *EventType,
            bound: []const Handler,
            extra: []const Handler,
            tags: Tags,
            continuation: ?*const fn (*EventType) anyerror!void = null,
            pub fn next(self: *Chain) anyerror!void {
                while (self.bound.len != 0 or self.extra.len != 0) {
                    const list = if (self.bound.len != 0) &self.bound else &self.extra;
                    const h = &list.*[0];
                    list.* = list.*[1..];
                    if (matches(h.tags, self.tags)) return h.call(h.ctx, self.event, self);
                }
                if (self.continuation) |callback| try callback(self.event);
            }
        };
        /// What triggers run: a copy of the handlers that never changes, freed with its last reference.
        const Snapshot = struct {
            refs: std.atomic.Value(usize) = .init(1),
            arena: std.heap.ArenaAllocator,
            handlers: []const Handler,

            fn retain(self: *Snapshot) *Snapshot {
                _ = self.refs.fetchAdd(1, .monotonic);
                return self;
            }
            fn release(self: *Snapshot) void {
                if (self.refs.fetchSub(1, .acq_rel) != 1) return;
                const gpa = self.arena.child_allocator;
                self.arena.deinit();
                gpa.destroy(self);
            }
        };

        /// Must be thread safe: the last trigger that runs a snapshot frees it.
        allocator: Allocator,
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        /// Guarded by mutex.
        handlers: std.ArrayList(Handler) = .empty,
        count: std.atomic.Value(usize) = .init(0),
        /// Built from `handlers` by the first trigger after a change, so that unbinding never has to allocate.
        current: std.atomic.Value(?*Snapshot) = .init(null),
        /// Triggers between loading `current` and retaining it, on two sides so that a writer never waits for newcomers.
        readers: [2]std.atomic.Value(usize) = @splat(.init(0)),
        side: std.atomic.Value(usize) = .init(0),

        pub fn init(allocator: Allocator, io: std.Io) Self {
            return .{ .allocator = allocator, .io = io };
        }
        pub fn deinit(self: *Self) void {
            self.unbindAll();
            self.handlers.deinit(self.allocator);
        }
        pub fn length(self: *Self) usize {
            return self.count.load(.acquire);
        }
        /// Drops the snapshot after a change. The caller holds the mutex.
        fn invalidate(self: *Self) void {
            self.count.store(self.handlers.items.len, .release);
            const old = self.current.swap(null, .seq_cst) orelse return;
            // A trigger may have loaded `old` and not retained it yet: wait until each side was seen empty.
            for (0..2) |_| {
                const side = self.side.fetchAdd(1, .seq_cst) & 1;
                while (self.readers[side].load(.seq_cst) != 0) std.Thread.yield() catch {};
            }
            old.release();
        }
        /// The handlers as they are now, retained. No lock and no copy unless they changed since the last trigger.
        fn acquire(self: *Self) Allocator.Error!?*Snapshot {
            if (self.length() == 0) return null;
            {
                const side = self.side.load(.seq_cst) & 1;
                _ = self.readers[side].fetchAdd(1, .seq_cst);
                defer _ = self.readers[side].fetchSub(1, .seq_cst);
                if (self.current.load(.seq_cst)) |snapshot| return snapshot.retain();
            }
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.current.load(.seq_cst)) |snapshot| return snapshot.retain();
            if (self.handlers.items.len == 0) return null;
            const snapshot = try self.copy();
            self.current.store(snapshot, .seq_cst);
            return snapshot.retain();
        }
        fn copy(self: *Self) Allocator.Error!*Snapshot {
            const snapshot = try self.allocator.create(Snapshot);
            errdefer self.allocator.destroy(snapshot);
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            errdefer arena.deinit();
            const handlers = try arena.allocator().dupe(Handler, self.handlers.items);
            for (handlers) |*handler| {
                handler.id = "";
                handler.tags = try dupeTags(arena.allocator(), handler.tags);
            }
            snapshot.* = .{ .arena = arena, .handlers = handlers };
            return snapshot;
        }
        fn index(self: *Self, id: Bytes) ?usize {
            for (self.handlers.items, 0..) |h, i| if (std.mem.eql(u8, id, h.id)) return i;
            return null;
        }
        fn freeTags(self: *Self, tags: Tags) void {
            for (tags) |tag| self.allocator.free(tag);
            self.allocator.free(tags);
        }
        fn release(self: *Self, handler: Handler) void {
            self.freeTags(handler.tags);
            self.allocator.free(handler.id);
        }
        /// ID is hook-owned until unbound. A borrowed ctx must outlive in-flight triggers.
        pub fn bind(self: *Self, handler: Handler) !Bytes {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            var h = handler;
            var buf: [20]u8 = undefined;
            if (h.id.len == 0) {
                const source: std.Random.IoSource = .{ .io = self.io };
                const random = @import("security/random.zig");
                while (true) {
                    try random.pseudorandomString(source.interface(), &buf, random.default_alphabet);
                    if (self.index(&buf) == null) break;
                }
                h.id = &buf;
            }
            h.tags = try dupeTags(self.allocator, handler.tags);
            errdefer self.freeTags(h.tags);
            if (self.index(h.id)) |i| {
                self.freeTags(self.handlers.items[i].tags);
                h.id = self.handlers.items[i].id;
                self.handlers.items[i] = h;
            } else {
                h.id = try self.allocator.dupe(u8, h.id);
                errdefer self.allocator.free(h.id);
                try self.handlers.append(self.allocator, h);
            }
            std.mem.sort(Handler, self.handlers.items, {}, Handler.less);
            self.invalidate();
            return h.id;
        }
        /// Triggers that already run keep the handlers they started with.
        pub fn unbind(self: *Self, ids: Tags) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (ids) |id| {
                if (self.index(id)) |i| self.release(self.handlers.orderedRemove(i));
            }
            self.invalidate();
        }
        pub fn unbindAll(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.handlers.items) |h| self.release(h);
            self.handlers.clearRetainingCapacity();
            self.invalidate();
        }
        /// The allocator is not used: a trigger allocates only to publish a change.
        pub fn trigger(self: *Self, _: Allocator, event: *EventType, tags: Tags, extra: []const Handler) anyerror!void {
            const kept = try self.keep();
            defer kept.release();
            try kept.trigger(event, tags, extra);
        }
        /// The handlers as they are now, for one who triggers many times in a row.
        pub fn keep(self: *Self) Allocator.Error!Kept {
            return .{ .snapshot = try self.acquire() };
        }
        pub const Kept = struct {
            snapshot: ?*Snapshot,
            pub fn trigger(kept: Kept, event: *EventType, tags: Tags, extra: []const Handler) anyerror!void {
                var chain: Chain = .{ .event = event, .tags = tags, .bound = if (kept.snapshot) |held| held.handlers else &.{}, .extra = extra };
                try chain.next();
            }
            pub fn release(kept: Kept) void {
                if (kept.snapshot) |held| held.release();
            }
        };
    };
}
pub fn TaggedHook(comptime EventType: type) type {
    return struct {
        base: *Hook(EventType),
        tags: Tags,
        pub fn canTriggerOn(self: @This(), tags: Tags) bool {
            return matches(self.tags, tags);
        }
        pub fn bind(self: @This(), handler: Hook(EventType).Handler) !Bytes {
            var h = handler;
            h.tags = self.tags;
            return self.base.bind(h);
        }
    };
}

const Trace = struct {
    const TraceHook = Hook(Trace);
    buf: [64]u8 = undefined,
    n: usize = 0,
    fn handler(comptime label: Bytes, priority: i32) TraceHook.Handler {
        return .{ .priority = priority, .call = struct {
            fn record(_: ?*anyopaque, trace: *Trace, chain: *TraceHook.Chain) anyerror!void {
                @memcpy(trace.buf[trace.n..][0..label.len], label);
                trace.n += label.len;
                if (!std.mem.eql(u8, label, "9")) try chain.next();
                if (std.mem.eql(u8, label, "7")) return error.Test;
            }
        }.record };
    }
};
test "priority, replacement, one-offs, error propagation and unbind" {
    const allocator = std.testing.allocator;
    var hook_instance = Hook(Trace).init(allocator, std.testing.io);
    defer hook_instance.deinit();
    hook_instance.unbindAll();
    var trace: Trace = .{};
    try hook_instance.trigger(allocator, &trace, &.{}, &.{});
    try std.testing.expect(hook_instance.length() == 0);
    _ = try hook_instance.bind(Trace.handler("1", 0));
    _ = try hook_instance.bind(Trace.handler("2", 0));
    try std.testing.expect(hook_instance.length() == 2);
    try hook_instance.trigger(allocator, &trace, &.{}, &.{});
    trace.n = 0;
    var replacement = Trace.handler("3'", 0);
    replacement.id = try hook_instance.bind(Trace.handler("3", 0));
    _ = try hook_instance.bind(replacement);
    _ = try hook_instance.bind(Trace.handler("4", -2));
    _ = try hook_instance.bind(Trace.handler("5", -1));
    _ = try hook_instance.bind(Trace.handler("6", 0));
    _ = try hook_instance.bind(Trace.handler("7", 0));
    try std.testing.expect(hook_instance.length() == 7);
    try std.testing.expectError(error.Test, hook_instance.trigger(allocator, &trace, &.{}, &.{ Trace.handler("8", 0), Trace.handler("9", 0), Trace.handler("10", 0) }));
    try std.testing.expectEqualStrings("45123'6789", trace.buf[0..trace.n]);
    hook_instance.unbindAll();
    try std.testing.expect(hook_instance.length() == 0);
    const zero = try hook_instance.bind(Trace.handler("0", 0));
    const one = try hook_instance.bind(Trace.handler("1", 0));
    _ = try hook_instance.bind(Trace.handler("2", 0));
    _ = try hook_instance.bind(Trace.handler("3", 0));
    hook_instance.unbind(&.{"missing"});
    try std.testing.expect(hook_instance.length() == 4);
    hook_instance.unbind(&.{ one, zero });
    try std.testing.expect(hook_instance.length() == 2);
    trace.n = 0;
    try hook_instance.trigger(allocator, &trace, &.{}, &.{Trace.handler("4", 0)});
    try std.testing.expectEqualStrings("234", trace.buf[0..trace.n]);
    hook_instance.unbindAll();
    try std.testing.expect(hook_instance.length() == 0);
}
test "TaggedHook" {
    const allocator = std.testing.allocator;
    var hook_instance = Hook(Trace).init(allocator, std.testing.io);
    defer hook_instance.deinit();
    _ = try hook_instance.bind(Trace.handler("f0", 0));
    inline for (.{ "a", "b", "c" }, 0..) |prefix, i| {
        const tagged: TaggedHook(Trace) = .{ .base = &hook_instance, .tags = if (i == 0) &.{} else &.{ prefix ++ "1", prefix ++ "2" } };
        _ = try tagged.bind(Trace.handler(prefix ++ "1", 0));
        _ = try tagged.bind(Trace.handler(prefix ++ "2", -@as(i32, i + 1)));
    }
    for ([_]Tags{ &.{}, &.{"missing"}, &.{"b2"}, &.{"c1"}, &.{ "b1", "c2" } }, [_]Bytes{ "a2f0a1", "a2f0a1", "b2a2f0a1b1", "c2a2f0a1c1", "c2b2a2f0a1b1c1" }) |tags, expected| {
        var trace: Trace = .{};
        try hook_instance.trigger(allocator, &trace, tags, &.{});
        try std.testing.expectEqualStrings(expected, trace.buf[0..trace.n]);
    }
}

test "unbind from a callback affects only subsequent triggers" {
    const TraceHook = Hook(Trace);
    const allocator = std.testing.allocator;
    var hook_instance = TraceHook.init(allocator, std.testing.io);
    defer hook_instance.deinit();
    const remove = struct {
        fn call(ptr: ?*anyopaque, _: *Trace, chain: *TraceHook.Chain) anyerror!void {
            const base: *TraceHook = @ptrCast(@alignCast(ptr.?));
            base.unbindAll();
            try chain.next();
        }
    }.call;
    _ = try hook_instance.bind(.{ .call = remove, .ctx = &hook_instance });
    _ = try hook_instance.bind(Trace.handler("2", 0));
    var trace: Trace = .{};
    try hook_instance.trigger(allocator, &trace, &.{}, &.{});
    try hook_instance.trigger(allocator, &trace, &.{}, &.{});
    try std.testing.expectEqualStrings("2", trace.buf[0..trace.n]);
}

test "EventNext and propagation through three handlers" {
    const allocator = std.testing.allocator;
    var trace: Trace = .{};
    var chain: Hook(Trace).Chain = .{ .event = &trace, .tags = &.{}, .bound = &.{}, .extra = &.{} };
    try chain.next();
    try std.testing.expect(trace.n == 0);
    chain.continuation = struct {
        fn record(event: *Trace) !void {
            event.buf[event.n] = '1';
            event.n += 1;
        }
    }.record;
    try chain.next();
    try chain.next();
    try std.testing.expectEqualStrings("11", trace.buf[0..trace.n]);
    var hook = Hook(Trace).init(allocator, std.testing.io);
    defer hook.deinit();
    _ = try hook.bind(Trace.handler("1", 0));
    _ = try hook.bind(Trace.handler("7", 0));
    _ = try hook.bind(Trace.handler("3", 0));
    trace.n = 0;
    try std.testing.expectError(error.Test, hook.trigger(allocator, &trace, &.{}, &.{}));
    try std.testing.expectEqualStrings("173", trace.buf[0..trace.n]);
}

test "concurrent bind unbind and trigger" {
    const Race = struct {
        hook: Hook(Trace),
        start: bool = false,
        failed: bool = false,
        fn worker(self: *@This(), writer: bool) void {
            while (!@atomicLoad(bool, &self.start, .acquire)) std.Thread.yield() catch {};
            self.run(writer) catch @atomicStore(bool, &self.failed, true, .release);
        }
        fn run(self: *@This(), writer: bool) !void {
            var handler = Trace.handler("1", -1);
            handler.id = "temporary";
            handler.tags = &.{"a"};
            for (0..1000) |_| {
                if (writer) {
                    _ = try self.hook.bind(handler);
                    self.hook.unbind(&.{"temporary"});
                } else {
                    var trace: Trace = .{};
                    try self.hook.trigger(std.testing.allocator, &trace, &.{"a"}, &.{Trace.handler("2", 0)});
                    const result = trace.buf[0..trace.n];
                    if (!std.mem.eql(u8, result, "2") and !std.mem.eql(u8, result, "12")) return error.BadSnapshot;
                }
            }
        }
    };
    var race: Race = .{ .hook = .init(std.testing.allocator, std.testing.io) };
    defer race.hook.deinit();
    var threads: [4]std.Thread = undefined;
    var count: usize = 0;
    {
        defer {
            @atomicStore(bool, &race.start, true, .release);
            for (threads[0..count]) |thread| thread.join();
        }
        for (&threads, 0..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{}, Race.worker, .{ &race, index < 2 });
            count += 1;
        }
    }
    try std.testing.expect(!@atomicLoad(bool, &race.failed, .acquire));
    try std.testing.expect(race.hook.length() == 0);
}

test "triggers share the handlers, and unbinding needs no memory" {
    var memory: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const gpa = memory.allocator();
    var hook = Hook(Trace).init(gpa, std.testing.io);
    defer hook.deinit();
    const first = try hook.bind(Trace.handler("1", 0));
    _ = try hook.bind(Trace.handler("2", 0));
    var trace: Trace = .{};
    try hook.trigger(gpa, &trace, &.{}, &.{});
    memory.fail_index = memory.alloc_index;
    try hook.trigger(gpa, &trace, &.{}, &.{});
    try std.testing.expectEqualStrings("1212", trace.buf[0..trace.n]);
    hook.unbind(&.{first});
    try std.testing.expect(hook.length() == 1);
    try std.testing.expectError(error.OutOfMemory, hook.trigger(gpa, &trace, &.{}, &.{}));
    memory.fail_index = std.math.maxInt(usize);
    trace.n = 0;
    try hook.trigger(gpa, &trace, &.{}, &.{});
    try std.testing.expectEqualStrings("2", trace.buf[0..trace.n]);
}

test "handlers bind and unbind while several threads trigger" {
    const Shared = struct {
        const TraceHook = Hook(Trace);
        hook: TraceHook,
        calls: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),

        fn temporary(_: ?*anyopaque, _: *Trace, chain: *TraceHook.Chain) anyerror!void {
            try chain.next();
        }
        fn permanent(ctx: ?*anyopaque, _: *Trace, chain: *TraceHook.Chain) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const n = self.calls.fetchAdd(1, .monotonic);
            if (n % 2 == 0) {
                _ = try self.hook.bind(.{ .id = "temporary", .priority = -1, .call = temporary, .tags = &.{"a"} });
            } else self.hook.unbind(&.{"temporary"});
            try chain.next();
        }
        fn worker(self: *@This()) void {
            for (0..500) |_| {
                var trace: Trace = .{};
                self.hook.trigger(std.testing.allocator, &trace, &.{"a"}, &.{}) catch self.failed.store(true, .monotonic);
            }
        }
    };
    var shared: Shared = .{ .hook = .init(std.testing.allocator, std.testing.io) };
    defer shared.hook.deinit();
    _ = try shared.hook.bind(.{ .id = "permanent", .call = Shared.permanent, .ctx = &shared });
    var threads: [4]std.Thread = undefined;
    var count: usize = 0;
    {
        defer for (threads[0..count]) |thread| thread.join();
        for (&threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, Shared.worker, .{&shared});
            count += 1;
        }
    }
    try std.testing.expect(!shared.failed.load(.monotonic));
    try std.testing.expectEqual(2000, shared.calls.load(.monotonic));
}

test "binding and triggering free all they take when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var hook = Hook(Trace).init(gpa, std.testing.io);
            defer hook.deinit();
            var handler = Trace.handler("1", 0);
            handler.tags = &.{ "a", "b" };
            const id = try hook.bind(handler);
            _ = try hook.bind(Trace.handler("2", 0));
            var trace: Trace = .{};
            try hook.trigger(gpa, &trace, &.{"a"}, &.{});
            handler.id = id;
            _ = try hook.bind(handler);
            try hook.trigger(gpa, &trace, &.{"a"}, &.{});
        }
    }.run, .{});
}
