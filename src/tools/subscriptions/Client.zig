// Ported from: tools/subscriptions/client.go
//! A subscription client. Where Go hands a message over an unbuffered channel, `send` puts it in a queue
//! and never waits: a client that falls behind `max_messages` or `max_bytes` is discarded and its queue dropped.
//! Reference counted, so it may be discarded and unregistered while somebody still sends to it.
const std = @import("std");
const json = @import("../json.zig");
const inflector = @import("../inflector.zig");
const random = @import("../security/random.zig");
const Store = @import("../store.zig").Store;
const Message = @import("Message.zig");
const Self = @This();
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Params = std.StringArrayHashMapUnmanaged(Bytes);

/// The options of one subscription.
pub const Options = struct {
    query: Params = .empty,
    headers: Params = .empty,

    pub fn write(self: Options, writer: *std.Io.Writer) !void {
        for ([_]Params{ self.query, self.headers }, [_]Bytes{ "{\"query\":{", "},\"headers\":{" }) |params, open| {
            try writer.writeAll(open);
            for (params.keys(), params.values(), 0..) |key, value, i| {
                if (i > 0) try writer.writeByte(',');
                try json.writeString(writer, key);
                try writer.writeByte(':');
                try json.writeString(writer, value);
            }
        }
        try writer.writeAll("}}");
    }
};

pub const Subscription = struct { name: Bytes, options: Options };

const Entry = struct { arena: std.heap.ArenaAllocator.State, options: Options };

/// Any value of the client context: a reference counted pointer with its two functions.
pub const Value = struct {
    ptr: *anyopaque,
    retainFn: *const fn (*anyopaque) void,
    releaseFn: *const fn (*anyopaque) void,
    type_id: *const u8,

    pub fn retain(self: *const Value) void {
        self.retainFn(self.ptr);
    }

    pub fn release(self: *const Value) void {
        self.releaseFn(self.ptr);
    }

    fn Box(comptime T: type) type {
        return struct {
            var id: u8 = 0;
            gpa: Allocator,
            refs: std.atomic.Value(usize) = .init(1),
            content: T,

            fn retain(ptr: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                _ = self.refs.fetchAdd(1, .monotonic);
            }

            fn release(ptr: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                if (self.refs.fetchSub(1, .acq_rel) != 1) return;
                switch (@typeInfo(T)) {
                    .@"struct", .@"union" => if (@hasDecl(T, "deinit")) self.content.deinit(self.gpa),
                    else => {},
                }
                self.gpa.destroy(self);
            }
        };
    }

    /// Takes over `content`. If `T` has `pub fn deinit(*T, Allocator)` it is called with the last reference.
    /// The caller has one reference.
    pub fn box(gpa: Allocator, comptime T: type, content: T) !Value {
        const boxed = try gpa.create(Box(T));
        boxed.* = .{ .gpa = gpa, .content = content };
        return .{ .ptr = boxed, .retainFn = Box(T).retain, .releaseFn = Box(T).release, .type_id = &Box(T).id };
    }

    /// The content, or null if it was not boxed as `T`. Valid while the reference is held.
    pub fn cast(self: Value, comptime T: type) ?*T {
        if (self.type_id != &Box(T).id) return null;
        const boxed: *Box(T) = @ptrCast(@alignCast(self.ptr));
        return &boxed.content;
    }
};

pub const default_max_messages = 10_000;
pub const default_max_bytes = 32 << 20;

gpa: Allocator,
io: std.Io,
refs: std.atomic.Value(usize) = .init(1),
id_bytes: [40]u8,
/// Guards everything below but `values`, which locks itself.
mutex: std.Io.Mutex = .init,
topics: std.StringArrayHashMapUnmanaged(Entry) = .empty,
values: Store(Value),
queue: std.Deque(*Message) = .empty,
queued_bytes: usize = 0,
max_messages: usize = default_max_messages,
max_bytes: usize = default_max_bytes,
discarded: bool = false,
/// Changes with every message and on discard; receivers wait on it.
signal: std.atomic.Value(u32) = .init(0),
waiting: usize = 0,

/// The caller has one reference.
pub fn create(gpa: Allocator, io: std.Io) !*Self {
    const self = try gpa.create(Self);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .io = io, .id_bytes = undefined, .values = .init(gpa, io) };
    try random.randomString(io, &self.id_bytes, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789");
    return self;
}

pub fn retain(self: *Self) void {
    _ = self.refs.fetchAdd(1, .monotonic);
}

pub fn release(self: *Self) void {
    if (self.refs.fetchSub(1, .acq_rel) != 1) return;
    self.drop();
    self.queue.deinit(self.gpa);
    self.removeTopics();
    self.topics.deinit(self.gpa);
    self.values.deinit();
    self.gpa.destroy(self);
}

pub fn id(self: *const Self) Bytes {
    return &self.id_bytes;
}

fn matches(topic: Bytes, prefix: Bytes) bool {
    // As if the topic ended with "?", which lets a prefix stop at the end of the main topic.
    if (std.mem.startsWith(u8, topic, prefix)) return true;
    return prefix.len == topic.len + 1 and prefix[topic.len] == '?' and std.mem.startsWith(u8, prefix, topic);
}

fn copyParams(arena: Allocator, params: Params) !Params {
    var result: Params = .empty;
    try result.ensureTotalCapacity(arena, params.count());
    for (params.keys(), params.values()) |key, value| {
        result.putAssumeCapacity(try arena.dupe(u8, key), try arena.dupe(u8, value));
    }
    return result;
}

/// A copy of the subscriptions that start with one of the prefixes (all without prefixes), in the order
/// they were made.
pub fn subscriptions(self: *Self, arena: Allocator, prefixes: []const Bytes) ![]const Subscription {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var result: std.ArrayList(Subscription) = .empty;
    for (self.topics.keys(), self.topics.values()) |topic, entry| {
        const wanted = prefixes.len == 0 or for (prefixes) |prefix| {
            if (matches(topic, prefix)) break true;
        } else false;
        if (!wanted) continue;
        try result.append(arena, .{ .name = try arena.dupe(u8, topic), .options = .{
            .query = try copyParams(arena, entry.options.query),
            .headers = try copyParams(arena, entry.options.headers),
        } });
    }
    return result.items;
}

fn validEscapes(source: Bytes) bool {
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        if (source[i] != '%') continue;
        if (i + 2 >= source.len or !std.ascii.isHex(source[i + 1]) or !std.ascii.isHex(source[i + 2])) return false;
        i += 2;
    }
    return true;
}

/// Go's url.QueryUnescape; null if an escape is broken.
fn unescape(arena: Allocator, source: Bytes) !?Bytes {
    if (!validEscapes(source)) return null;
    const result = try arena.dupe(u8, source);
    std.mem.replaceScalar(u8, result, '+', ' ');
    return std.Uri.percentDecodeInPlace(result);
}

/// Go's url.Parse(topic).Query().Get("options").
fn rawOptions(arena: Allocator, topic: Bytes) !?Bytes {
    for (topic) |byte| if (byte < 0x20 or byte == 0x7f) return null;
    var parts = std.mem.splitScalar(u8, topic, '#');
    const before = parts.first();
    if (!validEscapes(parts.rest())) return null;
    const mark = std.mem.findScalar(u8, before, '?') orelse return null;
    const path = before[0..mark];
    if (std.mem.findScalar(u8, path, ':')) |colon| {
        const scheme = colon > 0 and std.ascii.isAlphabetic(path[0]) and for (path[0..colon]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-' and byte != '.') break false;
        } else true;
        const slash = std.mem.findScalar(u8, path, '/');
        if (colon == 0 or (!scheme and (slash == null or colon < slash.?))) return null;
    }
    if (!validEscapes(path)) return null;
    var pairs = std.mem.splitScalar(u8, before[mark + 1 ..], '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0 or std.mem.findScalar(u8, pair, ';') != null) continue;
        const equals = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        const key = try unescape(arena, pair[0..equals]) orelse continue;
        const value = try unescape(arena, pair[@min(equals + 1, pair.len)..]) orelse continue;
        if (std.mem.eql(u8, key, "options")) return value;
    }
    return null;
}

/// Go's cast.ToString of a decoded JSON value, where every number is a float.
fn toString(arena: Allocator, value: json.Value) !Bytes {
    return switch (value) {
        .string => |s| s,
        .bool => |b| if (b) "true" else "false",
        .integer => |i| std.fmt.allocPrint(arena, "{d}", .{@as(f64, @floatFromInt(i))}),
        .float => |f| std.fmt.allocPrint(arena, "{d}", .{f}),
        .null, .array, .object => "",
    };
}

fn parseOptions(arena: Allocator, topic: Bytes) !Options {
    var options: Options = .{};
    const raw = try rawOptions(arena, topic) orelse return options;
    const parsed = json.parse(arena, raw, .strict) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return options,
    };
    if (parsed != .object) return options;
    for (parsed.object.keys(), parsed.object.values()) |name, group| {
        const headers = std.mem.eql(u8, name, "headers");
        if (!headers and !std.mem.eql(u8, name, "query")) continue;
        if (group == .null) continue;
        if (group != .object) break;
        for (group.object.keys(), group.object.values()) |key, value| {
            // Header names are normalized like those of the other routes: "X-Token" is "x_token".
            const target = if (headers) &options.headers else &options.query;
            try target.put(arena, if (headers) try inflector.snakecase(arena, key) else key, try toString(arena, value));
        }
    }
    return options;
}

/// Adds or replaces subscriptions; empty ones are skipped. Each may carry its options as the JSON of the
/// query parameter "options".
pub fn subscribe(self: *Self, topics: []const Bytes) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (topics) |topic| {
        if (topic.len == 0) continue;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer arena.deinit();
        const name = try arena.allocator().dupe(u8, topic);
        const options = try parseOptions(arena.allocator(), name);
        const found = try self.topics.getOrPut(self.gpa, name);
        if (found.found_existing) found.value_ptr.arena.promote(self.gpa).deinit();
        found.key_ptr.* = name;
        found.value_ptr.* = .{ .arena = arena.state, .options = options };
    }
}

fn removeTopics(self: *Self) void {
    for (self.topics.values()) |*entry| entry.arena.promote(self.gpa).deinit();
    self.topics.clearRetainingCapacity();
}

/// Removes the subscriptions, or all of them without any.
pub fn unsubscribe(self: *Self, topics: []const Bytes) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (topics.len == 0) return self.removeTopics();
    for (topics) |topic| {
        var entry = (self.topics.get(topic) orelse continue);
        _ = self.topics.orderedRemove(topic);
        entry.arena.promote(self.gpa).deinit();
    }
}

pub fn hasSubscription(self: *Self, topic: Bytes) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.topics.contains(topic);
}

/// The client keeps its own reference to the value.
pub fn set(self: *Self, key: Bytes, value: Value) !void {
    try self.values.set(key, value);
}

pub fn unset(self: *Self, key: Bytes) void {
    self.values.remove(key);
}

/// The caller releases the value.
pub fn get(self: *Self, key: Bytes) ?Value {
    return self.values.get(key);
}

fn drop(self: *Self) void {
    while (self.queue.popFront()) |message| message.release();
    self.queued_bytes = 0;
}

fn wake(self: *Self) void {
    _ = self.signal.fetchAdd(1, .release);
    if (self.waiting > 0) self.io.futexWake(u32, &self.signal.raw, std.math.maxInt(u32));
}

/// Closes the channel: nothing more is accepted, what was sent before can still be received.
pub fn discard(self: *Self) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.discarded) return;
    self.discarded = true;
    self.wake();
}

pub fn isDiscarded(self: *Self) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.discarded;
}

/// Queues the message (with a reference of its own) unless the client is discarded. It never waits for the
/// receiver.
pub fn send(self: *Self, message: *Message) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.discarded) return;
    const size = message.name.len + message.data.len;
    // One message larger than the limit still passes through an empty queue.
    const full = self.queue.len >= self.max_messages or (self.queue.len > 0 and self.queued_bytes + size > self.max_bytes);
    if (!full) {
        if (self.queue.pushBack(self.gpa, message)) {
            message.retain();
            self.queued_bytes += size;
            return self.wake();
        } else |_| {}
    }
    // Losing a message silently would leave the client out of date: close it, so that it connects again.
    self.discarded = true;
    self.drop();
    self.wake();
}

/// The next message, which the caller releases, or null once the client is discarded and drained.
pub fn receive(self: *Self, timeout: std.Io.Timeout) (std.Io.Cancelable || error{Timeout})!?*Message {
    const deadline = timeout.toDeadline(self.io);
    while (true) {
        const seen = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.queue.popFront()) |message| {
                self.queued_bytes -= message.name.len + message.data.len;
                return message;
            }
            if (self.discarded) return null;
            self.waiting += 1;
            break :blk self.signal.load(.monotonic);
        };
        defer {
            self.mutex.lockUncancelable(self.io);
            self.waiting -= 1;
            self.mutex.unlock(self.io);
        }
        try self.io.futexWaitTimeout(u32, &self.signal.raw, seen, deadline);
        if (self.signal.load(.acquire) != seen) continue;
        const left = deadline.toDurationFromNow(self.io) orelse continue;
        if (left.raw.nanoseconds <= 0) return error.Timeout;
    }
}

const testing = std.testing;

fn testClient() !*Self {
    return create(testing.allocator, testing.io);
}

test "NewDefaultClient and Id" {
    var clients: [4]*Self = undefined;
    for (&clients) |*client| client.* = try testClient();
    defer for (clients) |client| client.release();
    for (clients, 0..) |client, i| {
        try testing.expectEqual(40, client.id().len);
        for (clients[0..i]) |other| try testing.expect(!std.mem.eql(u8, other.id(), client.id()));
    }
}

test "Subscriptions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try testClient();
    defer c.release();
    try testing.expectEqual(0, (try c.subscriptions(arena.allocator(), &.{})).len);
    try c.subscribe(&.{ "sub1", "sub11", "sub2" });
    const cases = [_]struct { []const Bytes, []const Bytes }{
        .{ &.{}, &.{ "sub1", "sub11", "sub2" } },
        .{ &.{"missing"}, &.{} },
        .{ &.{"sub1"}, &.{ "sub1", "sub11" } },
        .{ &.{"sub2"}, &.{"sub2"} },
        .{ &.{"sub2?"}, &.{"sub2"} },
        .{ &.{ "sub", "sub1" }, &.{ "sub1", "sub11", "sub2" } },
    };
    for (cases) |case| {
        const got = try c.subscriptions(arena.allocator(), case[0]);
        try testing.expectEqual(case[1].len, got.len);
        for (got, case[1]) |sub, name| try testing.expectEqualStrings(name, sub.name);
    }
}

test "Subscribe, Unsubscribe, HasSubscription" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try testClient();
    defer c.release();
    try testing.expect(!c.hasSubscription("missing"));
    try c.subscribe(&.{ "", "sub1", "sub2", "sub3", "sub2" });
    try testing.expectEqual(3, (try c.subscriptions(arena.allocator(), &.{})).len);
    for ([_]Bytes{ "sub1", "sub2", "sub3" }) |name| try testing.expect(c.hasSubscription(name));
    c.unsubscribe(&.{ "sub1", "missing" });
    try testing.expect(!c.hasSubscription("sub1"));
    try testing.expect(c.hasSubscription("sub2"));
    c.unsubscribe(&.{});
    try testing.expectEqual(0, (try c.subscriptions(arena.allocator(), &.{})).len);
}

test "Subscribe options" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const c = try testClient();
    defer c.release();
    const cases = [_][2]Bytes{
        .{ "test1", "{\"query\":{},\"headers\":{}}" },
        .{ "test2?options={\"query\":{\"name\":123},\"headers\":{\"X-Token\":456}}", "{\"query\":{\"name\":\"123\"},\"headers\":{\"x_token\":\"456\"}}" },
        .{ "a/b?x=1&options=%7B%22query%22%3A%7B%22a%22%3Atrue%2C%22b%22%3A1.5%2C%22c%22%3Anull%2C%22d%22%3A%22e+f%22%7D%7D", "{\"query\":{\"a\":\"true\",\"b\":\"1.5\",\"c\":\"\",\"d\":\"e f\"},\"headers\":{}}" },
        .{ "test3?options=invalid", "{\"query\":{},\"headers\":{}}" },
        .{ "test4?options=%zz", "{\"query\":{},\"headers\":{}}" },
        .{ ":test5?options={\"query\":{\"a\":1}}", "{\"query\":{},\"headers\":{}}" },
        .{ "c:test6?options={\"query\":{\"a\":1}}", "{\"query\":{\"a\":\"1\"},\"headers\":{}}" },
    };
    for (cases) |case| {
        try c.subscribe(&.{case[0]});
        const got = try c.subscriptions(arena.allocator(), &.{case[0]});
        var buf: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try got[0].options.write(&writer);
        try testing.expectEqualStrings(case[1], writer.buffered());
    }
}

test "Set, Get, Unset" {
    const c = try testClient();
    defer c.release();
    const value = try Value.box(testing.allocator, i64, 1);
    try c.set("demo", value);
    value.release();
    const got = c.get("demo").?;
    c.unset("demo");
    defer got.release();
    try testing.expectEqual(null, c.get("demo"));
    try testing.expectEqual(1, got.cast(i64).?.*);
    try testing.expectEqual(null, got.cast(u64));
}

test "Discard and Send" {
    const c = try testClient();
    defer c.release();
    var messages: [4]*Message = undefined;
    for (&messages, [_]Bytes{ "m1", "m2", "m3", "m4" }) |*m, name| m.* = try Message.create(testing.allocator, name, "");
    defer for (messages) |m| m.release();
    try testing.expect(!c.isDiscarded());
    c.send(messages[0]);
    c.send(messages[1]);
    c.discard();
    c.discard();
    try testing.expect(c.isDiscarded());
    c.send(messages[2]);
    c.send(messages[3]);
    for ([_]Bytes{ "m1", "m2" }) |name| {
        const got = (try c.receive(.none)).?;
        defer got.release();
        try testing.expectEqualStrings(name, got.name);
    }
    try testing.expectEqual(null, try c.receive(.none));
}

test "a client that does not read is discarded" {
    const c = try testClient();
    defer c.release();
    c.max_messages = 3;
    const message = try Message.create(testing.allocator, "a", "data");
    defer message.release();
    try testing.expectError(error.Timeout, c.receive(.{ .duration = .{ .raw = .fromNanoseconds(0), .clock = .awake } }));
    for (0..3) |_| c.send(message);
    try testing.expect(!c.isDiscarded());
    try testing.expectEqual(4, message.refs.load(.monotonic));
    c.send(message);
    try testing.expect(c.isDiscarded());
    try testing.expectEqual(1, message.refs.load(.monotonic));
    try testing.expectEqual(null, try c.receive(.none));
}

test "the byte limit" {
    const c = try testClient();
    defer c.release();
    c.max_bytes = 4;
    const message = try Message.create(testing.allocator, "a", "data");
    defer message.release();
    c.send(message);
    try testing.expect(!c.isDiscarded());
    c.send(message);
    try testing.expect(c.isDiscarded());
}
