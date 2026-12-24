// Ported from: core/log_model.go
//! An entry of `_logs`, which lives in auxiliary.db.
const std = @import("std");
const json = @import("../tools/json.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const expression = @import("../db/expression.zig");
const events = @import("events.zig");
const App = @import("App.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const table_name = "_logs";

const default_max_data_size = 16 << 10;
const max_message_size = 8000;

/// Its texts and data live where the caller keeps them.
pub const Log = struct {
    id: Bytes = "",
    last_saved_id: Bytes = "",
    created: DateTime = .{},
    /// An object.
    data: json.Value = .{ .object = .empty },
    /// The JSON text of the data with its names in order, instead of `data`.
    encoded: ?Bytes = null,
    message: Bytes = "",
    level: i64 = 0,

    pub fn model(l: *Log) events.Model {
        return .{ .custom = .from(l) };
    }
    pub fn tableName(_: *const Log) Bytes {
        return table_name;
    }
    pub fn pk(l: *const Log) Bytes {
        return l.id;
    }
    pub fn lastSavedPk(l: *const Log) Bytes {
        return l.last_saved_id;
    }
    pub fn markAsNew(l: *Log) void {
        l.last_saved_id = "";
    }
    pub fn markAsNotNew(l: *Log) void {
        l.last_saved_id = l.id;
    }

    /// Cuts the message and the data down to their limits.
    pub fn dbExport(l: *Log, app: App, arena: Allocator) ![]const expression.Field {
        var time: [48]u8 = undefined;
        var data = l.encoded orelse try encode(arena, l.data);
        if (data.len > "{}".len and data[0] == '{') {
            const limit = blk: {
                const snapshot = app.settings();
                defer snapshot.release();
                break :blk snapshot.value.logs.max_data_size;
            };
            const max: usize = if (limit <= 0) default_max_data_size else std.math.cast(usize, limit) orelse std.math.maxInt(usize);
            if (data.len > max) {
                var kept = try parsePrefix(arena, data[0..max]);
                try kept.object.put(arena, "__pb_truncated__", .{ .bool = true });
                data = try encode(arena, kept);
            }
        }
        return arena.dupe(expression.Field, &.{
            expression.field("id", l.id),
            expression.field("created", try arena.dupe(u8, l.created.string(&time))),
            expression.field("level", l.level),
            expression.field("message", l.message[0..@min(l.message.len, max_message_size)]),
            expression.field("data", data),
        });
    }
};

pub fn encode(arena: Allocator, data: json.Value) !Bytes {
    if (data == .null) return "{}";
    var out: std.Io.Writer.Allocating = .init(arena);
    try data.writeOrdered(arena, &out.writer, true);
    return out.written();
}

/// What json.Unmarshal leaves in a map when it reads a cut off object written by `encode`: every value up
/// to the cut, objects and arrays as far as they got, and null for the one that was being read.
fn parsePrefix(arena: Allocator, source: Bytes) !json.Value {
    const Frame = struct {
        object: bool,
        fields: json.Object = .empty,
        items: std.ArrayList(json.Value) = .empty,
        name: Bytes = "",

        fn add(frame: *@This(), a: Allocator, value: json.Value) !void {
            if (frame.object) try frame.fields.put(a, frame.name, value) else try frame.items.append(a, value);
        }
        fn value_(frame: *@This()) json.Value {
            return if (frame.object) .{ .object = frame.fields } else .{ .array = frame.items.items };
        }
    };
    var stack: std.ArrayList(Frame) = .empty;
    var i: usize = 0;
    if (source.len == 0 or source[0] != '{') return .{ .object = .empty };
    try stack.append(arena, .{ .object = true });
    i += 1;
    while (true) {
        const top = &stack.items[stack.items.len - 1];
        if (top.object and i >= source.len) break;
        if (i < source.len and source[i] == @as(u8, if (top.object) '}' else ']')) {
            i += 1;
            var done = stack.pop() orelse break;
            if (stack.items.len == 0) return done.value_();
            try stack.items[stack.items.len - 1].add(arena, done.value_());
            continue;
        }
        if (i < source.len and source[i] == ',') i += 1;
        if (top.object) {
            const end = stringEnd(source, i) orelse break;
            top.name = (try json.parse(arena, source[i..end], .{})).string;
            i = end;
            if (i < source.len and source[i] == ':') i += 1;
        }
        if (i < source.len and (source[i] == '{' or source[i] == '[')) {
            try stack.append(arena, .{ .object = source[i] == '{' });
            i += 1;
            continue;
        }
        const end = if (i < source.len and source[i] == '"')
            stringEnd(source, i)
        else
            std.mem.findAnyPos(u8, source, i, ",]}") orelse source.len;
        const value: ?json.Value = if (end) |e| json.parse(arena, source[i..e], .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        } else null;
        try top.add(arena, value orelse .null);
        i = end orelse source.len;
        if (value == null) break;
    }
    while (stack.items.len > 1) {
        var done = stack.pop() orelse break;
        try stack.items[stack.items.len - 1].add(arena, done.value_());
    }
    return stack.items[0].value_();
}

/// Past the closing quote of the string that starts at `start`, or null when it is cut off.
fn stringEnd(source: Bytes, start: usize) ?usize {
    if (start >= source.len or source[start] != '"') return null;
    var i = start + 1;
    while (i < source.len) : (i += 1) {
        if (source[i] == '\\') i += 1 else if (source[i] == '"') return i + 1;
    }
    return null;
}

// Ported from: core/log_model_test.go
const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;

test "TestLogTableName" {
    var log: Log = .{};
    try testing.expectEqualStrings("_logs", log.tableName());
}

/// json.Marshal of the export with sorted keys.
fn exportJson(app: App, arena: Allocator, log: *Log) !Bytes {
    const fields = try expression.sortedByName(arena, try log.dbExport(app, arena));
    var out: std.Io.Writer.Allocating = .init(arena);
    for (fields, 0..) |f, i| {
        try out.writer.writeByte(if (i == 0) '{' else ',');
        try json.writeString(&out.writer, f.name);
        try out.writer.writeByte(':');
        switch (f.term.value) {
            .integer => |x| try out.writer.print("{d}", .{x}),
            .text => |x| if (std.mem.eql(u8, f.name, "data")) try out.writer.writeAll(x) else try json.writeString(&out.writer, x),
            else => return error.UnexpectedValue,
        }
    }
    try out.writer.writeByte('}');
    return out.written();
}

test "TestLogDBExport" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const message_limit = 8000;
    const data_limit = 16 << 10;
    const As = struct {
        fn a(gpa: Allocator, n: usize, tail: Bytes) !Bytes {
            const out = try gpa.alloc(u8, n + tail.len);
            @memset(out[0..n], 'a');
            @memcpy(out[n..], tail);
            return out;
        }
        fn data(gpa: Allocator, c: ?Bytes) !json.Value {
            var object: json.Object = .empty;
            try object.put(gpa, "a", .{ .string = "test1" });
            try object.put(gpa, "b", .{ .string = "test2" });
            if (c) |value| try object.put(gpa, "c", .{ .string = value });
            return .{ .object = object };
        }
        fn log(message: Bytes, value: json.Value) Log {
            return .{ .id = "test_id", .created = .parse("2026-08-18 10:20:30.456Z"), .level = 123, .message = message, .data = value };
        }
    };
    const head_format = "{{\"created\":\"2026-08-18 10:20:30.456Z\",\"data\":";
    const head = "{\"created\":\"2026-08-18 10:20:30.456Z\",\"data\":";
    const long = try As.a(arena, message_limit, "");
    const fits = try As.a(arena, data_limit - 32, "");
    const small = try As.a(arena, (2 << 10) - 32, "x");
    const Case = struct { log: Log, limit: i64 = 0, expected: Bytes };
    const cases = [_]Case{
        .{ .log = .{}, .expected = "{\"created\":\"\",\"data\":{},\"id\":\"\",\"level\":0,\"message\":\"\"}" },
        .{
            .log = As.log("test_message", try As.data(arena, null)),
            .expected = head ++ "{\"a\":\"test1\",\"b\":\"test2\"},\"id\":\"test_id\",\"level\":123,\"message\":\"test_message\"}",
        },
        .{
            .log = As.log(long, try As.data(arena, fits)),
            .expected = try arena.print(head_format ++ "{{\"a\":\"test1\",\"b\":\"test2\",\"c\":\"{s}\"}},\"id\":\"test_id\",\"level\":123,\"message\":\"{s}\"}}", .{ fits, long }),
        },
        .{
            .log = As.log(try As.a(arena, message_limit, "x"), try As.data(arena, try As.a(arena, data_limit - 32, "x"))),
            .expected = try arena.print(head_format ++ "{{\"__pb_truncated__\":true,\"a\":\"test1\",\"b\":\"test2\",\"c\":\"{s}x\"}},\"id\":\"test_id\",\"level\":123,\"message\":\"{s}\"}}", .{ fits, long }),
        },
        .{
            .log = As.log("test_message", try As.data(arena, small)),
            .limit = 2 << 10,
            .expected = try arena.print(head_format ++ "{{\"__pb_truncated__\":true,\"a\":\"test1\",\"b\":\"test2\",\"c\":\"{s}\"}},\"id\":\"test_id\",\"level\":123,\"message\":\"test_message\"}}", .{small}),
        },
    };
    for (cases) |case| {
        var s = try @import("settings_query.zig").cloneCurrent(t.app, arena);
        s.logs.max_data_size = case.limit;
        t.app.shared.settings.publish(t.app.io(), try @import("settings_model.zig").Snapshot.create(t.app.shared.gpa, &s));
        var log = case.log;
        try testing.expectEqualStrings(case.expected, try exportJson(t.app, arena, &log));
    }
}

test "a cut object keeps what was read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2]Bytes{
        .{ "{", "{}" },
        .{ "{\"a", "{}" },
        .{ "{\"a\"", "{\"a\":null}" },
        .{ "{\"a\":\"xy", "{\"a\":null}" },
        .{ "{\"a\":12", "{\"a\":12}" },
        .{ "{\"a\":1.", "{\"a\":null}" },
        .{ "{\"a\":tru", "{\"a\":null}" },
        .{ "{\"a\":[1,{\"b\":[2", "{\"a\":[1,{\"b\":[2,null]}]}" },
        .{ "{\"a\":{\"b\":true},\"c\\\"d\":[", "{\"a\":{\"b\":true},\"c\\\"d\":[null]}" },
        .{ "{\"a\":[],\"b\":{}", "{\"a\":[],\"b\":{}}" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try encode(arena, try parsePrefix(arena, case[0])));
}
