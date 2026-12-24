// Ported from: tools/store/store.go (App.Store script methods)
const std = @import("std");
const App = @import("../../core/App.zig");
const Engine = @import("engine.zig");
const Store = App.Store;
const Value = Engine.Value;
const Call = Engine.Call;
const Bytes = []const u8;

pub fn bind(engine: *Engine, class: Engine.Class(Store)) !void {
    inline for (.{
        .{ "get", get }, .{ "getOk", getOk }, .{ "set", set }, .{ "has", has }, .{ "remove", remove },
        .{ "getAll", getAll }, .{ "values", values }, .{ "length", length },
        .{ "setIfLessThanLimit", limited }, .{ "getOrSet", getOrSet },
        .{ "removeAll", removeAll }, .{ "reset", reset }, .{ "keys", keys },
    }) |item| try engine.method(class, item[0], item[1]);
}

fn capture(store: *Store, call: *Call, value: Value) !*App.Entry {
    const entry = try App.Entry.init(store.gpa);
    errdefer entry.release();
    entry.value = try call.engine.toJson(entry.arena.allocator(), value);
    return entry;
}

fn get(store: *Store, call: *Call, key: Bytes) !Value {
    const entry = store.get(key) orelse return .nil;
    defer entry.release();
    return call.engine.fromJson(entry.value);
}

fn getOk(store: *Store, call: *Call, key: Bytes) !Value {
    const entry = store.get(key);
    defer if (entry) |found| found.release();
    const result = try call.engine.newArray();
    errdefer call.engine.free(result);
    try call.engine.setIndex(result, 0, if (entry) |found| try call.engine.fromJson(found.value) else .nil);
    try call.engine.setIndex(result, 1, .boolean(entry != null));
    return result;
}

fn set(store: *Store, call: *Call, key: Bytes, value: Value) !void {
    const entry = try capture(store, call, value);
    defer entry.release();
    try store.set(key, entry);
}

fn has(store: *Store, _: *Call, key: Bytes) bool {
    return store.has(key);
}

fn remove(store: *Store, _: *Call, key: Bytes) void {
    store.remove(key);
}

fn removeAll(store: *Store, _: *Call) void {
    store.removeAll();
}

fn length(store: *Store, _: *Call) usize {
    return store.length();
}

fn keys(store: *Store, call: *Call) ![]const Bytes {
    return store.keys(call.arena);
}

fn getAll(store: *Store, call: *Call) !Value {
    const entries = try store.getAll(call.arena);
    defer for (entries) |entry| entry.value.release();
    const result = try call.engine.newObject();
    errdefer call.engine.free(result);
    for (entries) |entry| try call.engine.defineField(result, entry.key, try call.engine.fromJson(entry.value.value));
    return result;
}

fn values(store: *Store, call: *Call) !Value {
    const items = try store.values(call.arena);
    defer for (items) |entry| entry.release();
    const result = try call.engine.newArray();
    errdefer call.engine.free(result);
    for (items, 0..) |entry, i| {
        const index = std.math.cast(u32, i) orelse return error.TooLarge;
        try call.engine.setIndex(result, index, try call.engine.fromJson(entry.value));
    }
    return result;
}

fn limited(store: *Store, call: *Call, key: Bytes, value: Value, limit: i64) !bool {
    const entry = try capture(store, call, value);
    defer entry.release();
    return store.setIfLessThanLimit(key, entry, std.math.cast(usize, limit) orelse 0);
}

fn acquire(entry: *App.Entry) anyerror!*App.Entry {
    entry.retain();
    return entry;
}

fn getOrSet(store: *Store, call: *Call, key: Bytes, factory: Value) !Value {
    if (store.get(key)) |entry| {
        defer entry.release();
        return call.engine.fromJson(entry.value);
    }
    // A script can reenter the store. Publish atomically without holding its lock across JS.
    const value = try call.engine.call(factory, .undef, &.{});
    defer call.engine.free(value);
    const candidate = try capture(store, call, value);
    defer candidate.release();
    const entry = try store.getOrSet(key, candidate, acquire);
    defer entry.release();
    return call.engine.fromJson(entry.value);
}

fn reset(store: *Store, call: *Call, object: Value) !void {
    if (object.isNil()) return store.removeAll();
    const names = try call.engine.ownKeys(call.arena, object);
    const entries = try call.arena.alloc(Store.Entry, names.len);
    var ready: usize = 0;
    defer for (entries[0..ready]) |entry| entry.value.release();
    for (names, entries) |name, *entry| {
        const value = try call.engine.get(object, name);
        defer call.engine.free(value);
        entry.* = .{ .key = name, .value = try capture(store, call, value) };
        ready += 1;
    }
    try store.reset(entries);
}
