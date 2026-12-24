// Ported from: core/field_editor_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const Env = @import("tests.zig").Env;
const Value = @import("../value.zig").Value;
const Bytes = []const u8;

test "editor field: values and max body size" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const prepared = [_]struct { Value, Bytes }{
        .{ .{ .text = "" }, "" },       .{ .{ .text = "test" }, "test" },      .{ .{ .bool = false }, "false" },
        .{ .{ .bool = true }, "true" }, .{ .{ .float = 123.456 }, "123.456" },
    };
    for (prepared) |s| try testing.expectEqualStrings(s[1], (try Field.init(.editor).prepareValue(a, s[0])).text);

    const huge = try a.alloc(u8, 1 + (5 << 20));
    @memset(huge, 'a');
    try env.expectValue(.{ .editor = .{ .name = "test" } }, "test", .{ .integer = 123 }, true);
    const Case = struct { fields.Editor, Bytes, bool };
    const cases = [_]Case{
        .{ .{}, "", false },
        .{ .{ .required = true }, "", true },
        .{ .{ .required = true }, "abc", false },
        .{ .{ .required = true }, huge, true },
        .{ .{ .required = true, .max_size = 5 }, "abcdef", true },
        .{ .{ .required = true, .max_size = 5 }, "abcde", false },
    };
    for (cases) |s| {
        var f = s[0];
        f.name = "test";
        try env.expectValue(.{ .editor = f }, "test", .{ .text = s[1] }, s[2]);
    }

    try testing.expectEqual(5 << 20, (fields.Editor{}).maxBodySize());
    try testing.expectEqual(10, (fields.Editor{ .max_size = 10 }).maxBodySize());
}

test "editor field: settings" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const cases = [_]struct { i64, []const Bytes }{ .{ -1, &.{"maxSize"} }, .{ 0, &.{} }, .{ 1, &.{} }, .{ 1 << 53, &.{"maxSize"} } };
    for (cases) |s| try env.expectKeys(&.{ .editor = .{ .id = "test", .name = "test", .max_size = s[0] } }, &env.collection, s[1]);
}
