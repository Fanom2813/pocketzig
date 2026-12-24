// Partial port of: tools/logger/batch_handler.go, log.go (missing: Go error introspection, callers supply normalized JSON attributes)
const std = @import("std");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Level = enum(i32) { debug = -4, info = 0, warn = 4, err = 8, _ };
pub const Attr = struct { key: Bytes, value: json.Value };
pub const Log = struct {
    time: std.Io.Timestamp,
    level: Level,
    message: Bytes,
    attrs: json.Value,
    /// The JSON text of the attributes, instead of `attrs`.
    encoded: ?Bytes = null,
    arena: std.heap.ArenaAllocator,
};
pub const Options = struct {
    level: Level = .info,
    batch_size: usize = 100,
    ctx: ?*anyopaque = null,
    before_add: ?*const fn (?*anyopaque, *Log) bool = null,
    write: *const fn (?*anyopaque, []const Log) anyerror!void,
};

pub const Batch = struct {
    allocator: Allocator,
    io: std.Io,
    options: Options,
    mutex: std.Io.Mutex = .init,
    logs: std.ArrayList(Log) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, options: Options) Batch {
        var result: Batch = .{ .allocator = allocator, .io = io, .options = options };
        if (options.batch_size == 0) result.options.batch_size = 100;
        return result;
    }
    /// Flush explicitly before shutdown to receive sink errors.
    pub fn deinit(self: *Batch) void {
        self.release(&self.logs);
    }
    fn release(self: *Batch, logs: *std.ArrayList(Log)) void {
        for (logs.items) |log| log.arena.deinit();
        logs.deinit(self.allocator);
    }
    pub fn handler(self: *Batch) Handler {
        return .{ .batch = self };
    }
    /// Asked for every log line, so without the lock.
    pub fn enabled(self: *Batch, level: Level) bool {
        return @backingInt(level) >= @backingInt(@atomicLoad(Level, &self.options.level, .monotonic));
    }
    pub fn setLevel(self: *Batch, level: Level) void {
        @atomicStore(Level, &self.options.level, level, .monotonic);
    }
    pub fn enqueue(self: *Batch, log: Log) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.logs.append(self.allocator, log);
        return self.logs.items.len >= self.options.batch_size;
    }
    pub fn writeAll(self: *Batch) !void {
        self.mutex.lockUncancelable(self.io);
        var logs = self.logs;
        self.logs = .empty;
        self.mutex.unlock(self.io);
        defer self.release(&logs);
        if (logs.items.len > 0) try self.options.write(self.options.ctx, logs.items);
    }
};

/// Derived handlers borrow their parent and attributes.
pub const Handler = struct {
    batch: *Batch,
    parent: ?*const Handler = null,
    group: Bytes = "",
    attrs: []const Attr = &.{},
    pub fn withGroup(self: *const Handler, name: Bytes) Handler {
        return if (name.len == 0) self.* else .{ .batch = self.batch, .parent = self, .group = name };
    }
    pub fn withAttrs(self: *const Handler, attrs: []const Attr) Handler {
        return if (attrs.len == 0) self.* else .{ .batch = self.batch, .parent = self, .attrs = attrs };
    }
    pub fn handle(self: *const Handler, level: Level, message: Bytes, attrs: []const Attr) !void {
        const batch = self.batch;
        if (!batch.enabled(level)) return;
        const flush = blk: {
            var log: Log = .{
                .arena = std.heap.ArenaAllocator.init(batch.allocator),
                .time = std.Io.Timestamp.now(batch.io, .real),
                .message = message,
                .level = level,
                .attrs = .{ .object = .empty },
            };
            errdefer log.arena.deinit();
            const allocator = log.arena.allocator();
            log.message = try allocator.dupe(u8, try @import("text.zig").clean(allocator, message));
            try merge(allocator, &log.attrs.object, attrs);
            var current: ?*const Handler = self;
            while (current) |handler| : (current = handler.parent) {
                try merge(allocator, &log.attrs.object, handler.attrs);
                if (handler.group.len > 0 and log.attrs.object.count() > 0) {
                    var outer: json.Object = .empty;
                    try outer.put(allocator, try allocator.dupe(u8, handler.group), log.attrs);
                    log.attrs = .{ .object = outer };
                }
            }
            if (batch.options.before_add) |before| {
                if (!before(batch.options.ctx, &log)) {
                    log.arena.deinit();
                    return;
                }
            }
            break :blk try batch.enqueue(log);
        };
        if (flush) try batch.writeAll();
    }
};
fn merge(allocator: Allocator, obj: *json.Object, attrs: []const Attr) !void {
    for (attrs) |attr| {
        if (attr.key.len == 0 and attr.value == .null) continue;
        try obj.put(allocator, try allocator.dupe(u8, attr.key), try copy(allocator, attr.value));
    }
}
fn copy(allocator: Allocator, value: json.Value) Allocator.Error!json.Value {
    switch (value) {
        .object => |obj| {
            var out: json.Object = .empty;
            for (obj.keys(), obj.values()) |key, item| try out.put(allocator, try allocator.dupe(u8, key), try copy(allocator, item));
            return .{ .object = out };
        },
        .array => |items| {
            const out = try allocator.alloc(json.Value, items.len);
            for (out, items) |*dest, item| dest.* = try copy(allocator, item);
            return .{ .array = out };
        },
        .string => |s| return .{ .string = try allocator.dupe(u8, s) },
        else => return value,
    }
}

const Sink = struct {
    seen: [4]u8 = undefined,
    n: usize = 0,
    written: [4]u8 = undefined,
    total: usize = 0,
    skip: bool = true,
    fn before(ctx: ?*anyopaque, log: *Log) bool {
        const self: *Sink = @ptrCast(@alignCast(ctx.?));
        self.seen[self.n] = log.message[4];
        self.n += 1;
        return !self.skip or !std.mem.eql(u8, log.message, "test2");
    }
    fn write(ctx: ?*anyopaque, logs: []const Log) !void {
        const self: *Sink = @ptrCast(@alignCast(ctx.?));
        for (logs) |log| {
            self.written[self.total] = log.message[4];
            self.total += 1;
        }
    }
};
test "defaults, enabled, set level, before-add, threshold and write all" {
    var sink: Sink = .{};
    var batch = Batch.init(std.testing.allocator, std.testing.io, .{ .ctx = &sink, .write = Sink.write });
    defer batch.deinit();
    const handler = batch.handler();
    try std.testing.expect(batch.options.batch_size == 100 and batch.options.level == .info and batch.options.before_add == null);
    try std.testing.expect(handler.group.len == 0 and handler.attrs.len == 0 and batch.logs.items.len == 0);
    batch.setLevel(.warn);
    try std.testing.expect(!batch.enabled(.debug) and !batch.enabled(.info) and batch.enabled(.warn) and batch.enabled(.err));
    batch.setLevel(.debug);
    try std.testing.expect(batch.enabled(.debug));
    batch.options.batch_size = 3;
    batch.options.before_add = Sink.before;
    try handler.handle(.info, "test1", &.{});
    try handler.handle(.info, "test2", &.{});
    try handler.handle(.info, "test3", &.{});
    try std.testing.expectEqualStrings("123", sink.seen[0..sink.n]);
    try std.testing.expect(batch.logs.items.len == 2 and sink.total == 0);
    try std.testing.expectEqualStrings("test1", batch.logs.items[0].message);
    try std.testing.expectEqualStrings("test3", batch.logs.items[1].message);
    try handler.handle(.info, "test4", &.{});
    try std.testing.expectEqualStrings("1234", sink.seen[0..sink.n]);
    try std.testing.expectEqualStrings("134", sink.written[0..sink.total]);
    try std.testing.expect(batch.logs.items.len == 0);
    sink = .{ .skip = false };
    try handler.handle(.info, "test1", &.{});
    try handler.handle(.info, "test2", &.{});
    try std.testing.expect(batch.logs.items.len == 2 and sink.total == 0);
    try batch.writeAll();
    try std.testing.expectEqualStrings("12", sink.seen[0..sink.n]);
    try std.testing.expectEqualStrings("12", sink.written[0..sink.total]);
    try std.testing.expect(batch.logs.items.len == 0);
}
test "attribute and group nesting" {
    var batch = Batch.init(std.testing.allocator, std.testing.io, .{ .write = Sink.write });
    defer batch.deinit();
    const handler = batch.handler();
    const parent = handler.withAttrs(&.{ .{ .key = "a", .value = .{ .integer = 1 } }, .{ .key = "b", .value = .{ .string = "123" } } });
    const group = parent.withGroup("sub");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const child = group.withAttrs(&.{
        .{ .key = "c", .value = .{ .integer = 3 } },
        .{ .key = "d", .value = try json.parse(arena.allocator(), "{\"d.1\":1}", .strict) },
        .{ .key = "e", .value = .{ .string = "example error" } },
    });
    try std.testing.expect(parent.parent == &handler and group.parent == &parent and child.parent == &group);
    const expected = [_]Bytes{
        "{\"name\":\"test\"}",
        "{\"a\":1,\"b\":\"123\",\"name\":\"test\"}",
        "{\"a\":1,\"b\":\"123\",\"sub\":{\"c\":3,\"d\":{\"d.1\":1},\"e\":\"example error\",\"name\":\"test\"}}",
    };
    for ([_]Handler{ handler, parent, child }, expected, 0..) |derived, want, i| {
        try derived.handle(.info, "hello", &.{.{ .key = "name", .value = .{ .string = "test" } }});
        var out = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        try @import("types/json.zig").write(std.testing.allocator, batch.logs.items[i].attrs, &out.writer);
        try std.testing.expectEqualStrings(want, out.written());
    }
}

/// Preserve structured validation failures along with the original wrapper message.
pub fn wrappedError(allocator: Allocator, failures: json.Value, message: Bytes) !json.Value {
    var obj: json.Object = .empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "data", failures);
    try obj.put(allocator, "raw", .{ .string = message });
    return .{ .object = obj };
}
test "WithAttrs and WithGroup" {
    var batch = Batch.init(std.testing.allocator, std.testing.io, .{ .write = Sink.write });
    defer batch.deinit();
    const h0 = batch.handler();
    const h1 = h0.withAttrs(&.{.{ .key = "test1", .value = .{ .integer = 1 } }});
    const h2 = h1.withGroup("h2_group");
    const h3 = h2.withAttrs(&.{.{ .key = "test2", .value = .{ .integer = 2 } }});
    try std.testing.expect(h0.parent == null and h0.attrs.len == 0 and h0.group.len == 0);
    try std.testing.expect(h1.parent == &h0 and h1.attrs.len == 1 and h1.group.len == 0);
    try std.testing.expect(h2.parent == &h1 and h2.attrs.len == 0);
    try std.testing.expectEqualStrings("h2_group", h2.group);
    try std.testing.expect(h3.parent == &h2 and h3.attrs.len == 1 and h3.group.len == 0);
}
test "validation, nested and plain errors" {
    var batch = Batch.init(std.testing.allocator, std.testing.io, .{ .write = Sink.write });
    defer batch.deinit();
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const failures = try json.parse(allocator, "{\"a\":\"validation_message\",\"b\":\"plain\"}", .strict);
        try batch.handler().handle(.err, "details", &.{
            .{ .key = "validation.Errors", .value = failures },
            .{ .key = "wrapped_validation.Errors", .value = try wrappedError(allocator, failures, "wrapped: a: validation_message; b: plain.") },
            .{ .key = "map[string]any", .value = try json.parse(allocator, "{\"a\":\"validation_message\",\"b\":\"plain\",\"c\":\"test_any\",\"d\":{\"nestedA\":\"nested_message\",\"nestedB\":\"nested_plain\"}}", .strict) },
            .{ .key = "map[string]error", .value = failures },
            .{ .key = "map[string]validation.Error", .value = try json.parse(allocator, "{\"a\":\"validation_message\",\"b\":null}", .strict) },
            .{ .key = "plain_error", .value = .{ .string = "plain" } },
        });
    }
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try @import("types/json.zig").write(std.testing.allocator, batch.logs.items[0].attrs, &out.writer);
    try std.testing.expectEqualStrings("{\"map[string]any\":{\"a\":\"validation_message\",\"b\":\"plain\",\"c\":\"test_any\",\"d\":{\"nestedA\":\"nested_message\",\"nestedB\":\"nested_plain\"}},\"map[string]error\":{\"a\":\"validation_message\",\"b\":\"plain\"},\"map[string]validation.Error\":{\"a\":\"validation_message\",\"b\":null},\"plain_error\":\"plain\",\"validation.Errors\":{\"a\":\"validation_message\",\"b\":\"plain\"},\"wrapped_validation.Errors\":{\"data\":{\"a\":\"validation_message\",\"b\":\"plain\"},\"raw\":\"wrapped: a: validation_message; b: plain.\"}}", out.written());
}

test "malformed message and attributes" {
    var batch = Batch.init(std.testing.allocator, std.testing.io, .{ .write = Sink.write });
    defer batch.deinit();
    try batch.handler().handle(.info, "bad\xc3", &.{.{ .key = "label", .value = .{ .string = "a\xff" } }});
    const record = batch.logs.items[0];
    try std.testing.expectEqualStrings("bad�", record.message);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try record.attrs.write(std.testing.allocator, &out.writer);
    try std.testing.expectEqualStrings("{\"label\":\"a�\"}", out.written());
}

test "logging frees all it takes when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn sink(_: ?*anyopaque, _: []const Log) !void {}
        fn run(gpa: Allocator) !void {
            var batch = Batch.init(gpa, std.testing.io, .{ .batch_size = 2, .write = sink });
            defer batch.deinit();
            const parent = batch.handler().withAttrs(&.{.{ .key = "list", .value = .{ .array = &.{.{ .string = "a" }} } }});
            const group = parent.withGroup("group");
            for (0..3) |_| try group.handle(.info, "bad \xc3", &.{.{ .key = "name", .value = .{ .string = "x" } }});
            try batch.writeAll();
        }
    }.run, .{});
}
