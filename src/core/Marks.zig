// Ported from: apis (the keys that sign-in keeps in app.Store() and removes with time.AfterFunc)
//! Short lived marks that every request sees: "this mail was just sent", or the name that Apple tells only once.
//! A mark ends at a moment that the caller gives, and there are at most `max` of them.
const std = @import("std");
const Self = @This();
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Past it the mark that ends first makes room.
pub const max = 10_000;

const Entry = struct { until: i96, value: []u8 };

mutex: std.Io.Mutex = .init,
/// Keys and values are owned.
map: std.StringArrayHashMapUnmanaged(Entry) = .empty,

pub fn deinit(self: *Self, gpa: Allocator) void {
    for (self.map.keys(), self.map.values()) |key, entry| {
        gpa.free(key);
        gpa.free(entry.value);
    }
    self.map.deinit(gpa);
}

fn removeAt(self: *Self, gpa: Allocator, index: usize) void {
    const key = self.map.keys()[index];
    const value = self.map.values()[index].value;
    self.map.swapRemoveAt(index);
    gpa.free(key);
    gpa.free(value);
}

/// Copies both. The mark is there until `until`, in the nanoseconds of the caller's clock.
pub fn put(self: *Self, gpa: Allocator, io: std.Io, key: Bytes, value: Bytes, now: i96, until: i96) Allocator.Error!void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const copy = try gpa.dupe(u8, value);
    errdefer gpa.free(copy);
    if (self.map.getPtr(key)) |entry| {
        gpa.free(entry.value);
        entry.* = .{ .until = until, .value = copy };
        return;
    }
    if (self.map.count() >= max) {
        var i = self.map.count();
        while (i > 0) {
            i -= 1;
            if (self.map.values()[i].until <= now) self.removeAt(gpa, i);
        }
        if (self.map.count() >= max) {
            var first: usize = 0;
            for (self.map.values(), 0..) |entry, at| {
                if (entry.until < self.map.values()[first].until) first = at;
            }
            self.removeAt(gpa, first);
        }
    }
    const owned = try gpa.dupe(u8, key);
    errdefer gpa.free(owned);
    try self.map.put(gpa, owned, .{ .until = until, .value = copy });
}

/// The value of a mark that has not ended, copied into `arena`.
pub fn get(self: *Self, io: std.Io, arena: Allocator, key: Bytes, now: i96) Allocator.Error!?Bytes {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const entry = self.map.get(key) orelse return null;
    if (entry.until <= now) return null;
    return try arena.dupe(u8, entry.value);
}

pub fn has(self: *Self, io: std.Io, key: Bytes, now: i96) bool {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const entry = self.map.get(key) orelse return false;
    return entry.until > now;
}

pub fn remove(self: *Self, gpa: Allocator, io: std.Io, key: Bytes) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.map.getIndex(key)) |index| self.removeAt(gpa, index);
}

fn fill(gpa: Allocator) !void {
    const io = std.testing.io;
    var marks: Self = .{};
    defer marks.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try marks.put(gpa, io, "a", "1", 0, 10);
    try marks.put(gpa, io, "a", "2", 0, 20);
    try marks.put(gpa, io, "b", "", 0, 5);
    try std.testing.expectEqualStrings("2", (try marks.get(io, arena.allocator(), "a", 19)).?);
    try std.testing.expect(try marks.get(io, arena.allocator(), "a", 20) == null);
    try std.testing.expect(marks.has(io, "b", 4));
    try std.testing.expect(!marks.has(io, "b", 5));
    marks.remove(gpa, io, "b");
    marks.remove(gpa, io, "none");
    try std.testing.expect(!marks.has(io, "b", 0));
}

test "marks end and are removed" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, fill, .{});
}

test "the map stays limited" {
    const gpa = std.testing.allocator;
    var marks: Self = .{};
    defer marks.deinit(gpa);
    var buffer: [16]u8 = undefined;
    for (0..max + 3) |i| {
        const key = try std.fmt.bufPrint(&buffer, "{d}", .{i});
        try marks.put(gpa, std.testing.io, key, "", 0, @intCast(i + 1)); // `i` is below max + 3.
    }
    try std.testing.expect(marks.map.count() == max);
    try std.testing.expect(!marks.has(std.testing.io, "0", 0));
    try std.testing.expect(marks.has(std.testing.io, "10002", 0));
}
