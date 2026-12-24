// Ported from: core/field_bool_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const tests = @import("tests.zig");
const Env = tests.Env;
const Value = @import("../value.zig").Value;

test "bool field" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.t.arena.allocator();
    const f = Field.init(.bool);
    const prepared = [_]struct { Value, bool }{
        .{ .{ .text = "" }, false },  .{ .{ .text = "f" }, false },  .{ .{ .text = "t" }, true },
        .{ .{ .integer = 1 }, true }, .{ .{ .integer = 0 }, false },
    };
    for (prepared) |s| try testing.expectEqual(s[1], (try f.prepareValue(a, s[0])).bool);

    const optional: Field = .{ .bool = .{ .name = "test" } };
    const required: Field = .{ .bool = .{ .name = "test", .required = true } };
    try env.expectValue(optional, "test", .{ .integer = 123 }, true);
    try env.expectValue(optional, "abc", .{ .bool = true }, true);
    try env.expectValue(required, "abc", .{ .bool = true }, true);
    try env.expectValue(optional, "test", .{ .bool = false }, false);
    try env.expectValue(required, "test", .{ .bool = false }, true);
    try env.expectValue(required, "test", .{ .bool = true }, false);
}
