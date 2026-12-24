// Ported from: tools/subscriptions/broker.go
//! The registered subscription clients by their id. Every client returned here is retained for the caller.
const std = @import("std");
const Store = @import("../store.zig").Store;
const Client = @import("Client.zig");
const Message = @import("Message.zig");
const Self = @This();
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

store: Store(*Client),

pub fn init(gpa: Allocator, io: std.Io) Self {
    return .{ .store = .init(gpa, io) };
}

/// Discards the clients that are still registered.
pub fn deinit(self: *Self) void {
    self.store.lock.lockUncancelable(self.store.io);
    for (self.store.map.values()) |client| client.discard();
    self.store.lock.unlock(self.store.io);
    self.store.deinit();
}

pub fn clients(self: *Self, arena: Allocator) ![]*Client {
    return self.store.values(arena);
}

/// The clients in slices of at most `size`, which must not be 0.
pub fn chunkedClients(self: *Self, arena: Allocator, size: usize) ![]const []*Client {
    var rest = try self.store.values(arena);
    errdefer release(rest);
    const chunks = try arena.alloc([]*Client, try std.math.divCeil(usize, rest.len, size));
    for (chunks) |*chunk| {
        chunk.* = rest[0..@min(size, rest.len)];
        rest = rest[chunk.len..];
    }
    return chunks;
}

/// Releases clients given by `clients` or one chunk of `chunkedClients`.
pub fn release(list: []const *Client) void {
    for (list) |client| client.release();
}

pub fn totalClients(self: *Self) usize {
    return self.store.length();
}

/// The caller releases the client.
pub fn clientById(self: *Self, id: Bytes) error{ClientNotFound}!*Client {
    return self.store.get(id) orelse error.ClientNotFound;
}

/// The broker keeps its own reference.
pub fn register(self: *Self, client: *Client) !void {
    try self.store.set(client.id(), client);
}

/// Discards and removes the client, if it is registered.
pub fn unregister(self: *Self, id: Bytes) void {
    const client = self.store.get(id) orelse return;
    defer client.release();
    client.discard();
    self.store.remove(id);
}

const testing = std.testing;

fn add(broker: *Self) !*Client {
    const client = try Client.create(testing.allocator, testing.io);
    defer client.release();
    try broker.register(client);
    return client;
}

test "Broker" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Self = .init(testing.allocator, testing.io);
    defer b.deinit();
    try testing.expectEqual(0, b.totalClients());
    try testing.expectEqual(0, (try b.clients(arena.allocator())).len);
    try testing.expectEqual(0, (try b.chunkedClients(arena.allocator(), 2)).len);

    const a = try add(&b);
    const other = try add(&b);
    const third = try add(&b);
    try testing.expectEqual(3, b.totalClients());
    const copy = try b.clients(arena.allocator());
    release(copy);
    copy[0] = third;
    try testing.expectEqual(3, b.totalClients());

    const chunks = try b.chunkedClients(arena.allocator(), 2);
    defer for (chunks) |chunk| release(chunk);
    try testing.expectEqual(2, chunks.len);
    try testing.expectEqual(2, chunks[0].len);
    try testing.expectEqual(1, chunks[1].len);

    const found = try b.clientById(a.id());
    try testing.expectEqual(a, found);
    found.release();
    try testing.expectError(error.ClientNotFound, b.clientById("missing"));

    a.retain();
    defer a.release();
    b.unregister(a.id());
    b.unregister("missing");
    try testing.expect(a.isDiscarded());
    try testing.expectError(error.ClientNotFound, b.clientById(a.id()));
    (try b.clientById(other.id())).release();
}

const Race = struct {
    broker: Self,
    received: std.atomic.Value(usize) = .init(0),

    fn send(race: *Race) void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for (0..50) |_| {
            // Not at the end of the loop, where the deferred release would still read the list.
            _ = arena.reset(.retain_capacity);
            const message = Message.create(testing.allocator, "topic", "data") catch return;
            defer message.release();
            const list = race.broker.clients(arena.allocator()) catch return;
            defer release(list);
            for (list) |client| {
                const subs = client.subscriptions(arena.allocator(), &.{"topic?"}) catch return;
                if (subs.len > 0) client.send(message);
                client.subscribe(&.{"topic?options={}"}) catch return;
                client.subscribe(&.{"topic"}) catch return;
            }
        }
    }

    fn read(race: *Race, client: *Client) void {
        defer client.release();
        while (client.receive(.none) catch return) |message| {
            std.debug.assert(std.mem.eql(u8, message.data, "data"));
            message.release();
            _ = race.received.fetchAdd(1, .monotonic);
        }
    }

    fn leave(race: *Race, ids: []const [40]u8) void {
        for (ids) |id| race.broker.unregister(&id);
    }
};

test "many threads send, read and discard" {
    var race: Race = .{ .broker = .init(testing.allocator, testing.io) };
    defer race.broker.deinit();
    var ids: [32][40]u8 = undefined;
    var readers: [32]std.Thread = undefined;
    for (&ids, &readers, 0..) |*id, *reader, i| {
        const client = try add(&race.broker);
        id.* = client.id_bytes;
        try client.subscribe(&.{"topic"});
        // Some are too slow for their small queue.
        if (i % 8 == 0) client.max_messages = 2;
        client.retain();
        reader.* = try std.Thread.spawn(.{}, Race.read, .{ &race, client });
    }
    var senders: [4]std.Thread = undefined;
    for (&senders) |*sender| sender.* = try std.Thread.spawn(.{}, Race.send, .{&race});
    const leaver = try std.Thread.spawn(.{}, Race.leave, .{ &race, ids[0..16] });
    for (senders) |sender| sender.join();
    leaver.join();
    race.leave(ids[16..]);
    for (readers) |reader| reader.join();
    try testing.expectEqual(0, race.broker.totalClients());
    try testing.expect(race.received.load(.monotonic) <= 32 * 4 * 50);
}

fn useBroker(gpa: Allocator) !void {
    var broker: Self = .init(gpa, testing.io);
    defer broker.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const client = try Client.create(gpa, testing.io);
    defer client.release();
    try broker.register(client);
    try client.subscribe(&.{ "a?options={\"query\":{\"q\":1},\"headers\":{\"X-Token\":\"t\"}}", "b", "b" });
    _ = try client.subscriptions(arena.allocator(), &.{});
    const value = try Client.Value.box(gpa, i64, 1);
    {
        defer value.release();
        try client.set("demo", value);
    }
    const message = try Message.create(gpa, "name", "data");
    defer message.release();
    client.send(message);
    // A queue that can not grow closes the client.
    if (client.isDiscarded()) return error.OutOfMemory;
    if (try client.receive(.none)) |received| received.release();
    client.unsubscribe(&.{"b"});
    for (try broker.chunkedClients(arena.allocator(), 2)) |chunk| release(chunk);
    (try broker.clientById(client.id())).release();
    broker.unregister(client.id());
}

test "survives every failed allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, useBroker, .{});
}
