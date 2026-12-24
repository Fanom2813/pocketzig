// Partial port of: tools/subscriptions/broker.go, client.go (script clients, excluding registration)
const std = @import("std");
const Engine = @import("engine.zig");
const State = @import("bindings.zig").State;
const App = @import("../../core/App.zig");
const Broker = @import("../../tools/subscriptions/Broker.zig");
const Client = @import("../../tools/subscriptions/Client.zig");
const Message = @import("../../tools/subscriptions/Message.zig");
const Call = Engine.Call;
const Value = Engine.Value;
const Bytes = []const u8;

pub const Classes = struct {
    broker: Engine.Class(Broker),
    client: Engine.Class(Client),
};

pub fn bind(engine: *Engine) !Classes {
    const broker = try engine.defineClass(Broker, "SubscriptionsBroker");
    const client = try engine.defineClass(Client, "SubscriptionClient");
    inline for (.{
        .{ "clients", clients }, .{ "chunkedClients", chunks },
        .{ "totalClients", total }, .{ "clientById", byId },
    }) |item| try engine.method(broker, item[0], item[1]);
    inline for (.{
        .{ "id", id }, .{ "subscriptions", subscriptions }, .{ "hasSubscription", has },
        .{ "send", send }, .{ "get", get }, .{ "set", set }, .{ "isDiscarded", discarded },
        .{ "subscribe", subscribe }, .{ "unsubscribe", unsubscribe }, .{ "unset", unset }, .{ "discard", discard },
    }) |item| try engine.method(client, item[0], item[1]);
    return .{ .client = client, .broker = broker };
}

pub fn subscriptionsBroker(app: *App, call: *Call) !Value {
    return call.engine.wrap(State.of(call.engine).classes.subscriptions.broker, &app.shared.subscriptions);
}

pub fn wrap(call: *Call, client: *Client) !Value {
    client.retain();
    errdefer client.release();
    return call.engine.wrapResource(State.of(call.engine).classes.subscriptions.client, client);
}

fn total(b: *Broker, _: *Call) usize {
    return b.totalClients();
}

fn byId(b: *Broker, call: *Call, key: Bytes) !Value {
    const client = b.clientById(key) catch {
        const message = try call.arena.print("no client associated with connection ID \"{s}\"", .{key});
        return @import("bindings.zig").raise(call.engine, error.NoClient, message, null);
    };
    defer client.release();
    return wrap(call, client);
}

fn array(call: *Call, list: []*Client) !Value {
    const result = try call.engine.newArray();
    errdefer call.engine.free(result);
    for (list, 0..) |client, i| {
        const index = std.math.cast(u32, i) orelse return error.TooLarge;
        try call.engine.setIndex(result, index, try wrap(call, client));
    }
    return result;
}

fn clients(b: *Broker, call: *Call) !Value {
    const list = try b.clients(call.arena);
    defer Broker.release(list);
    return array(call, list);
}

fn chunks(b: *Broker, call: *Call, size: i64) !Value {
    const lists = try b.chunkedClients(call.arena, @max(1, std.math.cast(usize, size) orelse 1));
    defer for (lists) |list| Broker.release(list);
    const result = try call.engine.newArray();
    errdefer call.engine.free(result);
    for (lists, 0..) |list, i| {
        const index = std.math.cast(u32, i) orelse return error.TooLarge;
        try call.engine.setIndex(result, index, try array(call, list));
    }
    return result;
}

fn id(client: *Client, _: *Call) Bytes {
    return client.id();
}

fn discarded(client: *Client, _: *Call) bool {
    return client.isDiscarded();
}

fn has(client: *Client, _: *Call, name: Bytes) bool {
    return client.hasSubscription(name);
}

fn params(call: *Call, values: Client.Params) !Value {
    const result = try call.engine.newObject();
    errdefer call.engine.free(result);
    for (values.keys(), values.values()) |key, value| try call.engine.defineField(result, key, try call.engine.newString(value));
    return result;
}

fn topics(call: *Call, args: []const Value) ![]const Bytes {
    const result = try call.arena.alloc(Bytes, args.len);
    for (result, args) |*topic, arg| topic.* = try call.engine.string(call.arena, arg);
    return result;
}

fn subscribe(client: *Client, call: *Call, args: []const Value) !void {
    try client.subscribe(try topics(call, args));
}

/// All of them without arguments.
fn unsubscribe(client: *Client, call: *Call, args: []const Value) !void {
    client.unsubscribe(try topics(call, args));
}

fn unset(client: *Client, _: *Call, key: Bytes) void {
    client.unset(key);
}

fn discard(client: *Client, _: *Call) void {
    client.discard();
}

fn subscriptions(client: *Client, call: *Call, args: []const Value) !Value {
    const prefixes = try call.arena.alloc(Bytes, args.len);
    for (prefixes, args) |*prefix, arg| prefix.* = try call.engine.string(call.arena, arg);
    const list = try client.subscriptions(call.arena, prefixes);
    const result = try call.engine.newObject();
    errdefer call.engine.free(result);
    for (list) |item| {
        const options = try call.engine.newObject();
        {
            errdefer call.engine.free(options);
            try call.engine.defineField(options, "headers", try params(call, item.options.headers));
            try call.engine.defineField(options, "query", try params(call, item.options.query));
        }
        try call.engine.defineField(result, item.name, options);
    }
    return result;
}

const Payload = struct {
    arena: std.heap.ArenaAllocator,
    value: @import("../../tools/json.zig").Value,

    pub fn deinit(payload: *Payload, _: std.mem.Allocator) void {
        payload.arena.deinit();
    }
};

fn set(client: *Client, call: *Call, key: Bytes, value: Value) !void {
    const boxed = blk: {
        var arena = std.heap.ArenaAllocator.init(client.gpa);
        errdefer arena.deinit();
        const stored = try call.engine.toJson(arena.allocator(), value);
        break :blk try Client.Value.box(client.gpa, Payload, .{ .arena = arena, .value = stored });
    };
    defer boxed.release();
    try client.set(key, boxed);
}

fn get(client: *Client, call: *Call, key: Bytes) !Value {
    const boxed = client.get(key) orelse return .nil;
    defer boxed.release();
    const payload = boxed.cast(Payload) orelse return .nil;
    return call.engine.fromJson(payload.value);
}

fn send(client: *Client, call: *Call, value: Value) !void {
    const name = try call.engine.get(value, "name");
    defer call.engine.free(name);
    const data = try call.engine.get(value, "data");
    defer call.engine.free(data);
    const count = try call.engine.length(data);
    if (count > 1 << 24) return error.TooLarge;
    const bytes = try call.arena.alloc(u8, count);
    for (bytes, 0..) |*byte, i| {
        const item = try call.engine.getIndex(data, @intCast(i)); // i < count, a u32
        defer call.engine.free(item);
        byte.* = std.math.cast(u8, try call.engine.toInt(item)) orelse return error.InvalidByte;
    }
    const message = try Message.create(client.gpa, try call.engine.string(call.arena, name), bytes);
    defer message.release();
    client.send(message);
}
