// Ported from: tools/router/event.go, encoding/json/internal/jsonwire/encode.go
const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const max_depth = 10_000;
const Bytes = []const u8;
fn less(_: void, left: Bytes, right: Bytes) bool {
    return std.mem.lessThan(u8, left, right);
}
pub const Object = std.StringArrayHashMapUnmanaged(Value);
pub const Value = union(enum) {
    null,
    bool: bool,
    integer: i64,
    float: f64,
    string: []const u8,
    array: []const Value,
    object: Object,

    pub fn get(value: Value, key: []const u8) ?Value {
        return if (value == .object) value.object.get(key) else null;
    }
    pub fn number(value: Value) ?f64 {
        return switch (value) {
            .integer => @floatFromInt(value.integer),
            .float => value.float,
            else => null,
        };
    }
    pub fn write(self: Value, allocator: Allocator, writer: *Writer) !void {
        try self.writeOrdered(allocator, writer, false);
    }

    pub fn writeOrdered(self: Value, allocator: Allocator, writer: *Writer, sorted: bool) !void {
        const Frame = struct { container: Value, index: usize = 0, keys: ?[]Bytes = null };
        var stack: std.ArrayList(Frame) = .empty;
        defer {
            for (stack.items) |frame| if (frame.keys) |keys| allocator.free(keys);
            stack.deinit(allocator);
        }
        var current = self;
        while (true) {
            if (current == .object or current == .array) {
                if (stack.items.len == max_depth) return error.TooDeep;
                try stack.append(allocator, .{ .container = current });
                if (current == .object and sorted and current.object.count() > 1) {
                    const keys = try allocator.dupe(Bytes, current.object.keys());
                    stack.items[stack.items.len - 1].keys = keys;
                    std.mem.sort(Bytes, keys, {}, less);
                }
                try writer.writeByte(if (current == .object) '{' else '[');
            } else try current.writeScalar(writer);

            while (stack.items.len > 0) {
                const frame = &stack.items[stack.items.len - 1];
                const parent = frame.container;
                const index = frame.index;
                const len = if (parent == .object) parent.object.count() else parent.array.len;
                if (index == len) {
                    try writer.writeByte(if (parent == .object) '}' else ']');
                    if (frame.keys) |keys| allocator.free(keys);
                    _ = stack.pop();
                    continue;
                }
                frame.index += 1;
                if (index > 0) try writer.writeByte(',');
                if (parent == .object) {
                    const key = (frame.keys orelse parent.object.keys())[index];
                    try writeString(writer, key);
                    try writer.writeByte(':');
                    // A sorted key is one of the object's own, so it is found.
                    current = if (frame.keys != null) parent.object.get(key).? else parent.object.values()[index];
                } else current = parent.array[index];
                break;
            } else return;
        }
    }

    fn writeScalar(value: Value, writer: *Writer) !void {
        switch (value) {
            .null => try writer.writeAll("null"),
            .bool => try writer.writeAll(if (value.bool) "true" else "false"),
            .integer => if (@abs(value.integer) > 1 << 53)
                try writer.print("{d}", .{@as(f64, @floatFromInt(value.integer))})
            else
                try writeInteger(writer, value.integer),
            .float => |x| try writeFloat(writer, x),
            .string => try writeString(writer, value.string),
            .array, .object => unreachable, // writeOrdered passes only the others.
        }
    }
};

fn writeInteger(writer: *Writer, x: i64) Writer.Error!void {
    var buffer: [20]u8 = undefined; // 19 digits and a sign
    var start = buffer.len;
    var left = @abs(x);
    while (true) {
        start -= 1;
        buffer[start] = '0' + @as(u8, @intCast(left % 10));
        left /= 10;
        if (left == 0) break;
    }
    if (x < 0) {
        start -= 1;
        buffer[start] = '-';
    }
    try writer.writeAll(buffer[start..]);
}

/// A number as Go writes it. Fails for NaN and the infinities.
pub fn writeFloat(writer: *Writer, number_value: f64) !void {
    // Whole numbers have a short way. Go writes "-0", which an integer can not.
    if (@abs(number_value) <= 1 << 53 and @trunc(number_value) == number_value and !(number_value == 0 and std.math.signbit(number_value)))
        return writeInteger(writer, @intFromFloat(number_value));
    if (!std.math.isFinite(number_value)) return error.NonFinite;
    if (@abs(number_value) >= 1e21 or (number_value != 0 and @abs(number_value) < 1e-6)) {
        var buf: [64]u8 = undefined;
        var tmp = Writer.fixed(&buf);
        try tmp.print("{e}", .{number_value});
        const rendered = tmp.buffered();
        const exponent = (std.mem.findScalar(u8, rendered, 'e') orelse return error.WriteFailed) + 1;
        try writer.writeAll(rendered[0..exponent]);
        if (rendered[exponent] != '-' and rendered[exponent] != '+') try writer.writeByte('+');
        try writer.writeAll(rendered[exponent..]);
    } else try writer.print("{d}", .{number_value});
}

/// The first byte from `start` that is not plain ASCII in JSON text, or the length.
fn plainEnd(source: []const u8, start: usize) usize {
    var index = start;
    // 32 at a time where the processor has such registers.
    const widest = comptime @min(32, std.simd.suggestVectorLength(u8) orelse 16);
    inline for (.{ widest, 16, 8, 4 }) |size| {
        const Vector = @Vector(size, u8);
        const Mask = @Int(.unsigned, size);
        while (source.len - index >= size) {
            const bytes: Vector = source[index..][0..size].*;
            const mask = @as(Mask, @bitCast(bytes < @as(Vector, @splat(32)))) |
                @as(Mask, @bitCast(bytes == @as(Vector, @splat('"')))) |
                @as(Mask, @bitCast(bytes == @as(Vector, @splat('\\')))) |
                @as(Mask, @bitCast(bytes >= @as(Vector, @splat(128))));
            if (mask != 0) return index + @ctz(mask);
            index += size;
        }
    }
    while (index < source.len) : (index += 1) {
        const byte = source[index];
        if (byte < 32 or byte == '"' or byte == '\\' or byte >= 128) break;
    }
    return index;
}

pub fn writeString(writer: *Writer, source: []const u8) Writer.Error!void {
    var index = plainEnd(source, 0);
    if (index == source.len and writer.buffer.len - writer.end >= source.len + 2) {
        const out = writer.buffer[writer.end..][0 .. source.len + 2];
        out[0] = '"';
        @memcpy(out[1..][0..source.len], source);
        out[source.len + 1] = '"';
        writer.end += out.len;
        return;
    }
    try writer.writeByte('"');
    var start: usize = 0;
    while (index < source.len) : (index = plainEnd(source, index)) {
        const byte = source[index];
        if (byte >= 128) {
            const width = std.unicode.utf8ByteSequenceLength(byte) catch 0;
            if (width != 0 and width <= source.len - index and std.unicode.utf8ValidateSlice(source[index..][0..width])) {
                index += width;
                continue;
            }
        }
        try writer.writeAll(source[start..index]);
        switch (byte) {
            '"', '\\' => try writer.writeAll(&.{ '\\', byte }),
            8 => try writer.writeAll("\\b"),
            12 => try writer.writeAll("\\f"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => if (byte >= 128) try writer.writeAll("�") else try writer.print("\\u00{x:0>2}", .{byte}),
        }
        index += 1;
        start = index;
    }
    try writer.writeAll(source[start..]);
    try writer.writeByte('"');
}

pub const ParseOptions = struct {
    allow_duplicate_names: bool = true,
    allow_invalid_utf8: bool = true,

    pub const strict: ParseOptions = .{ .allow_duplicate_names = false, .allow_invalid_utf8 = false };
};

/// Arena owns the result. Defaults accept legacy bytes and keep the last duplicate.
/// PocketBase's unqualified json/v2 reads use .strict, including router BindBody
/// (case-insensitive matching only), multipart payloads, types scans, list, store,
/// subscriptions, auth, file metadata, core models/settings, migrations and plugins.
/// Exceptions: picker permits duplicates after marshaling, core/field_json.go
/// permits invalid UTF-8 only. JWT uses encoding/json v1 and accepts both.
/// Router responses and record exports enable both options when writing.
pub fn parse(arena: Allocator, bytes: Bytes, options: ParseOptions) !Value {
    // Keep the successful path to one yyjson pass. Only retry malformed strings.
    const doc = read(bytes) catch |err| retry: {
        if (err != error.InvalidJson or !options.allow_invalid_utf8) return err;
        const repaired = try repair(arena, bytes);
        if (repaired.ptr == bytes.ptr) return err;
        break :retry try read(repaired);
    };
    defer c.yyjson_doc_free(doc);
    const Frame = union(enum) {
        array: struct { iter: c.yyjson_arr_iter, remaining: []Value },
        object: struct { iter: c.yyjson_obj_iter, target: *Object },
    };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(arena);
    var root: Value = undefined;
    var target = &root;
    var node: *c.yyjson_val = c.yyjson_doc_get_root(doc);
    while (true) {
        if (c.yyjson_is_arr(node) or c.yyjson_is_obj(node)) {
            if (stack.items.len == max_depth) return error.TooDeep;
            if (c.yyjson_is_arr(node)) {
                const items = try arena.alloc(Value, c.yyjson_arr_size(node));
                target.* = .{ .array = items };
                try stack.append(arena, .{ .array = .{ .iter = c.yyjson_arr_iter_with(node), .remaining = items } });
            } else {
                target.* = .{ .object = .empty };
                try stack.append(arena, .{ .object = .{ .iter = c.yyjson_obj_iter_with(node), .target = &target.object } });
            }
        } else if (c.yyjson_is_raw(node)) {
            const raw = c.yyjson_get_raw(node)[0..c.yyjson_get_len(node)];
            target.* = try parseNumber(raw);
        } else if (c.yyjson_is_str(node)) {
            target.* = .{ .string = try string(arena, node) };
        } else if (c.yyjson_is_bool(node)) {
            target.* = .{ .bool = c.yyjson_get_bool(node) };
        } else if (c.yyjson_is_null(node)) {
            target.* = .null;
        } else return error.InvalidJson;

        while (stack.items.len != 0) {
            switch (stack.items[stack.items.len - 1]) {
                .array => |*frame| if (frame.remaining.len != 0) {
                    target = &frame.remaining[0];
                    frame.remaining = frame.remaining[1..];
                    node = c.yyjson_arr_iter_next(&frame.iter);
                    break;
                },
                .object => |*frame| if (c.yyjson_obj_iter_next(&frame.iter)) |key_node| {
                    const key = try string(arena, key_node);
                    const entry = try frame.target.getOrPut(arena, key);
                    if (entry.found_existing and !options.allow_duplicate_names) return error.DuplicateName;
                    target = entry.value_ptr;
                    node = c.yyjson_obj_iter_get_val(key_node);
                    break;
                },
            }
            _ = stack.pop();
        } else return root;
    }
}
/// The caller frees the document. Without the flag to parse in place, yyjson only reads the bytes.
fn read(bytes: Bytes) error{ OutOfMemory, InvalidJson }!*c.yyjson_doc {
    var failure: c.yyjson_read_err = undefined;
    return c.yyjson_read_opts(@constCast(bytes.ptr), bytes.len, c.YYJSON_READ_NUMBER_AS_RAW, null, &failure) orelse
        if (failure.code == c.YYJSON_READ_ERROR_MEMORY_ALLOCATION) error.OutOfMemory else error.InvalidJson;
}
fn string(arena: Allocator, node: *c.yyjson_val) !Bytes {
    return arena.dupe(u8, c.yyjson_get_str(node)[0..c.yyjson_get_len(node)]);
}
fn surrogate(source: Bytes) ?u16 {
    if (source.len < 6 or source[0] != '\\' or source[1] != 'u' or std.ascii.toLower(source[2]) != 'd') return null;
    for (source[3..6]) |digit| if (!std.ascii.isHex(digit)) return null;
    const unit = std.fmt.parseInt(u16, source[2..6], 16) catch return null;
    return if (unit >= 0xd800 and unit <= 0xdfff) unit else null;
}

fn repair(arena: Allocator, bytes: Bytes) !Bytes {
    const source = try @import("text.zig").clean(arena, bytes);
    var result: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    var cursor: usize = 0;
    while (std.mem.findScalarPos(u8, source, cursor, '\\')) |index| {
        if (index + 1 == source.len) break;
        cursor = index + 2;
        const unit = surrogate(source[index..]) orelse continue;
        cursor = index + 6;
        if (unit < 0xdc00 and (surrogate(source[cursor..]) orelse 0) >= 0xdc00) {
            cursor += 6;
            continue;
        }
        try result.appendSlice(arena, source[start..index]);
        try result.appendSlice(arena, "�");
        start = cursor;
    }
    if (start == 0) return source;
    try result.appendSlice(arena, source[start..]);
    return result.items;
}

fn parseNumber(raw: Bytes) !Value {
    if (!std.mem.eql(u8, raw, "-0") and std.mem.findAny(u8, raw, ".eE") == null) {
        if (std.fmt.parseInt(i64, raw, 10)) |integer| {
            if (@abs(integer) <= 1 << 53) return .{ .integer = integer };
            const rounded: f64 = @floatFromInt(integer);
            if (@as(i128, @intFromFloat(rounded)) == integer) return .{ .integer = integer };
            return .{ .float = rounded };
        } else |_| {}
    }
    const number = std.fmt.parseFloat(f64, raw) catch return error.InvalidJson;
    if (!std.math.isFinite(number)) return error.NonFinite;
    return .{ .float = number };
}

test "ordered JSON, response UTF-8 and float thresholds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out = Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const value = try parse(arena.allocator(), "{\"z\":[1e21,1e-7,1e-6,true,null],\"a\":\"<>&\"}", .{});
    try value.write(std.testing.allocator, &out.writer);
    try writeString(&out.writer, "abcdefghijklmnop\xff\n\x01");
    try std.testing.expectEqualStrings("{\"z\":[1e+21,1e-7,0.000001,true,null],\"a\":\"<>&\"}\"abcdefghijklmnop�\\n\\u0001\"", out.written());
}

test "jsonwire quote and malformed UTF-8" {
    const cases = [_]struct { Bytes, Bytes }{
        .{ "\"\\/\x00\x01\x08\t\n\x0c\r\x1f", "\"\\\"\\\\/\\u0000\\u0001\\b\\t\\n\\f\\r\\u001f\"" },
        .{ "<>&\u{2028}\u{2029}😀", "\"<>&\u{2028}\u{2029}😀\"" },
        .{ "\xff\xc0\x80\xe2\x82", "\"�����\"" },
        .{ "\xed\xa0\x80x\xf4\x90\x80\x80", "\"���x����\"" },
        .{ "123456789012345\"abcdefghijklmnop\\\x7f", "\"123456789012345\\\"abcdefghijklmnop\\\\\x7f\"" },
    };
    for (cases) |pair| {
        var output = Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        try writeString(&output.writer, pair[0]);
        try std.testing.expectEqualStrings(pair[1], output.written());
    }
}
fn roundTrip(input: Bytes, expected: Bytes) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try parse(arena.allocator(), input, .{});
    var output = Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try value.write(std.testing.allocator, &output.writer);
    try std.testing.expectEqualStrings(expected, output.written());
}
test "jsonwire number boundaries" {
    const numbers = "[0,-0,5e-324,-5e-324,1.7976931348623157e+308,1e+100,1e-7,0.000001,100000000000000000000,1e+21,9007199254740993,-9223372036854775808,9223372036854775807]";
    try roundTrip(numbers, "[0,-0,5e-324,-5e-324,1.7976931348623157e+308,1e+100,1e-7,0.000001,100000000000000000000,1e+21,9007199254740992,-9223372036854776000,9223372036854776000]");
    try roundTrip("[-0.0,1E-09,9223372036854775808,18446744073709551615]", "[-0,1e-9,9223372036854776000,18446744073709552000]");
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |number| {
        var output = Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        try std.testing.expectError(error.NonFinite, (Value{ .float = number }).write(std.testing.allocator, &output.writer));
    }
}
test "duplicate decoded names and ordered keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input = "{\"z\":1,\"a\":2,\"\\u007a\":3}";
    try std.testing.expectError(error.DuplicateName, parse(arena.allocator(), input, .strict));
    try std.testing.expectError(error.InvalidJson, parse(arena.allocator(), "\"\xff\"", .strict));
    const value = try parse(arena.allocator(), input, .{});
    var output = Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try value.write(std.testing.allocator, &output.writer);
    try std.testing.expectEqualStrings("{\"z\":3,\"a\":2}", output.written());
    try roundTrip("{\"z\":0,\"a\":{\"b\":1,\"a\":2}}", "{\"z\":0,\"a\":{\"b\":1,\"a\":2}}");
}
test "10000 containers and million byte input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var input = Writer.Allocating.init(std.testing.allocator);
    defer input.deinit();
    for ([_]bool{ false, true }) |objects| {
        input.clearRetainingCapacity();
        const open: Bytes = if (objects) "{\"a\":" else "[";
        try input.writer.splatBytesAll(open, max_depth + 1);
        try input.writer.writeByte('0');
        try input.writer.splatByteAll(if (objects) '}' else ']', max_depth + 1);
        const bytes = input.written();
        try std.testing.expectError(error.TooDeep, parse(arena.allocator(), bytes, .{}));
        const valid = bytes[open.len .. bytes.len - 1];
        try roundTrip(valid, valid);
        const extra: Value = .{ .array = &.{try parse(arena.allocator(), valid, .{})} };
        var output = Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        try std.testing.expectError(error.TooDeep, extra.write(std.testing.allocator, &output.writer));
    }
    input.clearRetainingCapacity();
    try input.writer.writeByte('"');
    try input.writer.splatByteAll('x', 1_000_000);
    try input.writer.writeByte('"');
    try roundTrip(input.written(), input.written());
}

test "writing sorted keys frees all it takes when memory runs out" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const value = try parse(arena.allocator(), "{\"b\":{\"d\":1,\"c\":[{\"f\":1,\"e\":2}]},\"a\":0}", .strict);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator, source: Value) !void {
            var buf: [128]u8 = undefined;
            var out: Writer = .fixed(&buf);
            try source.writeOrdered(gpa, &out, true);
        }
    }.run, .{value});
}
