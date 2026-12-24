// Ported from: core/field_json_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const tests = @import("tests.zig");
const Env = tests.Env;
const json = @import("../../tools/json.zig");
const Value = @import("../value.zig").Value;
const Bytes = []const u8;

test "json field" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.t.arena.allocator();
    const f = Field.init(.json);
    const texts = [_][2]Bytes{
        .{ "null", "null" },                           .{ "", "\"\"" },                                         .{ "true", "true" },
        .{ "false", "false" },                         .{ "test", "\"test\"" },                                 .{ "123", "123" },
        .{ "-456", "-456" },                           .{ "[1,2,3]", "[1,2,3]" },                               .{ "[1,2,3", "\"[1,2,3\"" },
        .{ "{\"a\":1,\"b\":2}", "{\"a\":1,\"b\":2}" }, .{ "{\"a\":1,\"b\":2", "\"{\\\"a\\\":1,\\\"b\\\":2\"" },
    };
    for (texts) |s| {
        const got = try f.prepareValue(a, .{ .text = s[0] });
        try testing.expectEqualStrings(s[1], try got.toString(a));
    }
    const others = [_]struct { Value, Bytes }{
        .{ .fromJson(try json.parse(a, "[1,2,3]", .strict)), "[1,2,3]" },
        .{ .fromJson(try json.parse(a, "{\"b\":2,\"a\":1}", .strict)), "{\"a\":1,\"b\":2}" },
        .{ .null, "null" },
        .{ .{ .bool = false }, "false" },
        .{ .{ .bool = true }, "true" },
        .{ .{ .integer = -78 }, "-78" },
        .{ .{ .float = 123.456 }, "123.456" },
    };
    for (others) |s| {
        const got = try f.prepareValue(a, s[0]);
        try testing.expectEqualStrings(s[1], try got.toString(a));
    }

    const huge = try a.alloc(u8, (1 << 20) + 2);
    @memset(huge, 'a');
    huge[0] = '"';
    huge[huge.len - 1] = '"';
    try env.expectValue(.{ .json = .{ .name = "test" } }, "test", .{ .integer = 123 }, true);
    const Case = struct { fields.Json, Bytes, bool };
    const cases = [_]Case{
        .{ .{}, "{\"a\": 1, \"a\": 2}", true },
        .{ .{}, "", false },
        .{ .{ .required = true }, "", true },
        .{ .{ .required = true }, "[1,2,3]", false },
        .{ .{ .required = true }, "\"aaa\"", false },
        .{ .{}, huge, true },
        .{ .{ .max_size = 5 }, "\"aaaa\"", true },
        .{ .{ .max_size = 5 }, "\"aaa\"", false },
    };
    for (cases) |s| {
        var field = s[0];
        field.name = "test";
        try env.expectValue(.{ .json = field }, "test", .{ .json = s[1] }, s[2]);
    }
    const sizes = [_]struct { i64, []const Bytes }{ .{ -1, &.{"maxSize"} }, .{ 0, &.{} }, .{ 1, &.{} }, .{ 1 << 53, &.{"maxSize"} } };
    for (sizes) |s| try env.expectKeys(&.{ .json = .{ .id = "test", .name = "test", .max_size = s[0] } }, &env.collection, s[1]);
    try testing.expectEqual(1 << 20, (fields.Json{}).maxBodySize());
    try testing.expectEqual(10, (fields.Json{ .max_size = 10 }).maxBodySize());
}
