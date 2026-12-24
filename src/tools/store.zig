// Partial port of: tools/store/store.go (missing: UnmarshalJSON, MarshalJSON; only string keys, the only kind PocketBase needs)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Go's ShrinkThreshold: after this many removals the map memory is rebuilt.
pub const shrink_threshold = 200;

fn Target(comptime V: type) type {
    return switch (@typeInfo(V)) {
        .pointer => |p| p.child,
        else => V,
    };
}

/// Values of a type with public `retain` and `release` methods (pointers to reference counted objects) are shared safely:
/// the store holds its own reference, and every value it returns is retained for the caller, who must release it.
/// Any other value is copied, and what it points to stays owned by whoever put it.
fn counted(comptime V: type) bool {
    return switch (@typeInfo(Target(V))) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(Target(V), "retain") and @hasDecl(Target(V), "release"),
        else => false,
    };
}

/// A concurrent map from strings to `V`. Keys are copied and owned by the store.
pub fn Store(comptime V: type) type {
    return struct {
        const Self = @This();
        const Map = std.StringArrayHashMapUnmanaged(V);
        /// `key` lives in the arena given to `getAll`.
        pub const Entry = struct { key: Bytes, value: V };

        gpa: Allocator,
        io: std.Io,
        lock: std.Io.RwLock = .init,
        map: Map = .empty,
        deleted: usize = 0,

        pub fn init(gpa: Allocator, io: std.Io) Self {
            return .{ .gpa = gpa, .io = io };
        }

        pub fn deinit(self: *Self) void {
            self.free(&self.map);
        }

        fn retain(value: V) void {
            if (comptime counted(V)) {
                var copy = value;
                if (@typeInfo(V) == .pointer) copy.retain() else Target(V).retain(&copy);
            }
        }

        fn release(value: V) void {
            if (comptime counted(V)) {
                var copy = value;
                if (@typeInfo(V) == .pointer) copy.release() else Target(V).release(&copy);
            }
        }

        fn free(self: *Self, map: *Map) void {
            for (map.keys(), map.values()) |key, value| {
                self.gpa.free(key);
                release(value);
            }
            map.deinit(self.gpa);
        }

        /// Adds or replaces an entry of `map`; the map takes over the reference of `value` on success.
        /// Returns the replaced value, which the caller releases.
        fn put(self: *Self, map: *Map, key: Bytes, value: V) !?V {
            if (map.getPtr(key)) |slot| {
                const old = slot.*;
                slot.* = value;
                return old;
            }
            const owned = try self.gpa.dupe(u8, key);
            errdefer self.gpa.free(owned);
            try map.put(self.gpa, owned, value);
            return null;
        }

        /// Replaces the whole content with `entries`.
        pub fn reset(self: *Self, entries: []const Entry) !void {
            var next: Map = .empty;
            errdefer self.free(&next);
            for (entries) |entry| {
                const old = try self.put(&next, entry.key, entry.value);
                retain(entry.value);
                if (old) |value| release(value);
            }
            self.lock.lockUncancelable(self.io);
            var previous = self.map;
            self.map = next;
            self.deleted = 0;
            self.lock.unlock(self.io);
            self.free(&previous);
        }

        pub fn length(self: *Self) usize {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            return self.map.count();
        }

        pub fn removeAll(self: *Self) void {
            self.lock.lockUncancelable(self.io);
            var previous = self.map;
            self.map = .empty;
            self.deleted = 0;
            self.lock.unlock(self.io);
            self.free(&previous);
        }

        pub fn remove(self: *Self, key: Bytes) void {
            self.lock.lockUncancelable(self.io);
            const removed = self.map.fetchSwapRemove(key);
            self.deleted += 1;
            if (self.deleted >= shrink_threshold) {
                // The map does not give memory back by itself.
                if (self.map.clone(self.gpa)) |smaller| {
                    self.map.deinit(self.gpa);
                    self.map = smaller;
                    self.deleted = 0;
                } else |_| {}
            }
            self.lock.unlock(self.io);
            if (removed) |entry| {
                self.gpa.free(entry.key);
                release(entry.value);
            }
        }

        pub fn has(self: *Self, key: Bytes) bool {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            return self.map.contains(key);
        }

        /// Go's Get and GetOk.
        pub fn get(self: *Self, key: Bytes) ?V {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            const value = self.map.get(key) orelse return null;
            retain(value);
            return value;
        }

        pub fn getAll(self: *Self, arena: Allocator) ![]Entry {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            const result = try arena.alloc(Entry, self.map.count());
            for (self.map.keys(), self.map.values(), result) |key, value, *entry| {
                entry.* = .{ .key = try arena.dupe(u8, key), .value = value };
            }
            for (self.map.values()) |value| retain(value);
            return result;
        }

        pub fn keys(self: *Self, arena: Allocator) ![]const Bytes {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            const result = try arena.alloc(Bytes, self.map.count());
            for (self.map.keys(), result) |key, *copy| copy.* = try arena.dupe(u8, key);
            return result;
        }

        pub fn values(self: *Self, arena: Allocator) ![]V {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            const result = try arena.dupe(V, self.map.values());
            for (result) |value| retain(value);
            return result;
        }

        pub fn set(self: *Self, key: Bytes, value: V) !void {
            self.lock.lockUncancelable(self.io);
            const old = self.put(&self.map, key, value) catch |err| {
                self.lock.unlock(self.io);
                return err;
            };
            retain(value);
            self.lock.unlock(self.io);
            if (old) |previous| release(previous);
        }

        /// `make` receives the current value and returns the new one with a reference that the store takes over
        /// (retain the old one to keep it). It runs under the lock and must not use this store.
        pub fn setFunc(self: *Self, key: Bytes, ctx: anytype, make: fn (@TypeOf(ctx), ?V) anyerror!V) !void {
            var old: ?V = null;
            {
                self.lock.lockUncancelable(self.io);
                defer self.lock.unlock(self.io);
                const value = try make(ctx, self.map.get(key));
                errdefer release(value);
                old = try self.put(&self.map, key, value);
            }
            if (old) |previous| release(previous);
        }

        /// `make` is as in `setFunc` and runs at most once for a missing key.
        pub fn getOrSet(self: *Self, key: Bytes, ctx: anytype, make: fn (@TypeOf(ctx)) anyerror!V) !V {
            if (self.get(key)) |value| return value;
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            if (self.map.get(key)) |value| {
                retain(value);
                return value;
            }
            const value = try make(ctx);
            errdefer release(value);
            _ = try self.put(&self.map, key, value);
            retain(value);
            return value;
        }

        /// Sets the value unless the key is new and the store already has `max` elements.
        pub fn setIfLessThanLimit(self: *Self, key: Bytes, value: V, max: usize) !bool {
            var old: ?V = null;
            {
                self.lock.lockUncancelable(self.io);
                defer self.lock.unlock(self.io);
                if (self.map.count() >= max and !self.map.contains(key)) return false;
                old = try self.put(&self.map, key, value);
                retain(value);
            }
            if (old) |previous| release(previous);
            return true;
        }
    };
}

const testing = std.testing;
const Ints = Store(i64);

fn filled(entries: []const Ints.Entry) !Ints {
    var s = Ints.init(testing.allocator, testing.io);
    errdefer s.deinit();
    try s.reset(entries);
    return s;
}

test "New and Reset copy the data" {
    var data = [_]Ints.Entry{ .{ .key = "test1", .value = 1 }, .{ .key = "test2", .value = 2 } };
    var s = try filled(&data);
    defer s.deinit();
    try s.set("test3", 3);
    s.remove("test1");
    try testing.expectEqualStrings("test1", data[0].key);
    try testing.expectEqual(1, data[0].value);
    try testing.expect(!s.has("test1"));
    try testing.expectEqual(2, s.get("test2").?);
    try testing.expectEqual(3, s.get("test3").?);

    try s.reset(&.{.{ .key = "test4", .value = 4 }});
    try s.set("test5", 5);
    try testing.expect(!s.has("test2"));
    try testing.expectEqual(4, s.get("test4").?);
    try testing.expectEqual(5, s.get("test5").?);
    try testing.expectEqual(2, s.length());
}

test "RemoveAll, Remove, Has, Get" {
    var s = try filled(&.{ .{ .key = "test1", .value = 0 }, .{ .key = "test2", .value = 1 } });
    defer s.deinit();
    try testing.expect(s.has("test1"));
    try testing.expect(s.has("test2"));
    try testing.expect(!s.has("missing"));
    try testing.expectEqual(0, s.get("test1").?);
    try testing.expectEqual(1, s.get("test2").?);
    try testing.expectEqual(null, s.get("missing"));
    for ([_]Bytes{ "test1", "missing" }) |key| {
        s.remove(key);
        try testing.expect(!s.has(key));
    }
    s.removeAll();
    try testing.expect(!s.has("test2"));
    try testing.expectEqual(0, s.length());
}

test "GetAll, Keys, Values are copies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var s = try filled(&.{ .{ .key = "a", .value = 1 }, .{ .key = "b", .value = 2 } });
    defer s.deinit();
    const all = try s.getAll(arena.allocator());
    for (all) |*entry| entry.value = 100;
    const again = try s.getAll(arena.allocator());
    try testing.expectEqual(2, again.len);
    for (again) |entry| try testing.expectEqual(@as(i64, if (entry.key[0] == 'a') 1 else 2), entry.value);
    const names = try s.keys(arena.allocator());
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings("a", names[0]);
    try testing.expectEqualStrings("b", names[1]);
    try testing.expectEqualSlices(i64, &.{ 1, 2 }, try s.values(arena.allocator()));
}

const Add = struct {
    fn two(_: void, old: ?i64) anyerror!i64 {
        try testing.expectEqual(null, old);
        return 2;
    }
    fn one(_: void, old: ?i64) anyerror!i64 {
        try testing.expectEqual(2, old.?);
        return old.? + 1;
    }
    fn value(v: i64) anyerror!i64 {
        return v;
    }
};

test "Set, SetFunc, GetOrSet" {
    var s = try filled(&.{ .{ .key = "test1", .value = 0 }, .{ .key = "test2", .value = 1 }, .{ .key = "test3", .value = 3 } });
    defer s.deinit();
    try s.set("test4", 7);
    try testing.expectEqual(7, s.get("test4").?);
    try s.setFunc("count", {}, Add.two);
    try testing.expectEqual(2, s.get("count").?);
    try s.setFunc("count", {}, Add.one);
    try testing.expectEqual(3, s.get("count").?);
    const cases = [_]struct { Bytes, i64, i64 }{ .{ "test2", 20, 1 }, .{ "test3", 2, 3 }, .{ "test_new", 20, 20 }, .{ "test_new", 50, 20 } };
    for (cases) |case| try testing.expectEqual(case[2], try s.getOrSet(case[0], case[1], Add.value));
}

test "SetIfLessThanLimit" {
    var s = Ints.init(testing.allocator, testing.io);
    defer s.deinit();
    const cases = [_]struct { Bytes, i64, bool }{ .{ "test1", 1, true }, .{ "test2", 2, true }, .{ "test3", 3, false }, .{ "test2", 4, true } };
    for (cases) |case| {
        try testing.expectEqual(case[2], try s.setIfLessThanLimit(case[0], case[1], 2));
        if (case[2]) try testing.expectEqual(case[1], s.get(case[0]).?) else try testing.expect(!s.has(case[0]));
    }
}

test "Shrink" {
    var s = Ints.init(testing.allocator, testing.io);
    defer s.deinit();
    var buf: [16]u8 = undefined;
    for (0..1000) |i| try s.set(try std.fmt.bufPrint(&buf, "{d}", .{i}), @intCast(i));
    try testing.expectEqual(1000, s.length());
    for (0..shrink_threshold) |i| s.remove(try std.fmt.bufPrint(&buf, "{d}", .{i}));
    try testing.expectEqual(1000 - shrink_threshold, s.length());
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (try s.getAll(arena.allocator())) |entry| {
        try testing.expect(try std.fmt.parseInt(usize, entry.key, 10) >= shrink_threshold);
    }
}

const Shared = struct {
    refs: usize = 1,
    pub fn retain(self: *Shared) void {
        _ = @atomicRmw(usize, &self.refs, .Add, 1, .monotonic);
    }
    pub fn release(self: *Shared) void {
        _ = @atomicRmw(usize, &self.refs, .Sub, 1, .acq_rel);
    }
};

const Keep = struct {
    fn old(v: *Shared, current: ?*Shared) anyerror!*Shared {
        const result = current orelse v;
        result.retain();
        return result;
    }
    fn make(v: *Shared) anyerror!*Shared {
        v.retain();
        return v;
    }
};

test "counted values are retained and released" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var a: Shared = .{};
    var b: Shared = .{};
    var s = Store(*Shared).init(testing.allocator, testing.io);
    defer s.deinit();
    try s.set("a", &a);
    try s.set("a", &a);
    try testing.expectEqual(2, a.refs);
    s.get("a").?.release();
    for (try s.values(arena.allocator())) |v| v.release();
    for (try s.getAll(arena.allocator())) |e| e.value.release();
    try s.setFunc("a", &b, Keep.old);
    try testing.expectEqual(2, a.refs);
    try s.set("a", &b);
    try testing.expectEqual(1, a.refs);
    (try s.getOrSet("c", &a, Keep.make)).release();
    try testing.expectEqual(2, a.refs);
    try testing.expect(try s.setIfLessThanLimit("c", &b, 2));
    try testing.expectEqual(1, a.refs);
    try s.reset(&.{ .{ .key = "x", .value = &a }, .{ .key = "x", .value = &a } });
    try testing.expectEqual(2, a.refs);
    try testing.expectEqual(1, b.refs);
    s.remove("x");
    try testing.expectEqual(1, a.refs);
    try s.set("y", &a);
    s.removeAll();
    try testing.expectEqual(1, a.refs);
}

fn useStore(gpa: Allocator) !void {
    var s = Ints.init(gpa, testing.io);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try s.reset(&.{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 2 }, .{ .key = "b", .value = 3 } });
    try s.set("c", 4);
    try s.set("c", 5);
    _ = try s.getOrSet("d", {}, struct {
        fn make(_: void) anyerror!i64 {
            return 6;
        }
    }.make);
    try s.setFunc("e", {}, struct {
        fn make(_: void, _: ?i64) anyerror!i64 {
            return 7;
        }
    }.make);
    _ = try s.setIfLessThanLimit("f", 8, 100);
    s.remove("a");
    _ = try s.getAll(arena.allocator());
    _ = try s.keys(arena.allocator());
    _ = try s.values(arena.allocator());
}

test "survives every failed allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, useStore, .{});
}
