// Ported from: core/field_date_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const tests = @import("tests.zig");
const Env = tests.Env;
const DateTime = @import("../../tools/types/DateTime.zig");
const Value = @import("../value.zig").Value;
const Bytes = []const u8;

test "date field: values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.t.arena.allocator();
    var buffer: [48]u8 = undefined;
    const given: DateTime = .fromUnix(1704164645);
    const prepared = [_]struct { Value, Bytes }{
        .{ .{ .text = "" }, "" },
        .{ .{ .text = "invalid" }, "" },
        .{ .{ .text = "2024-01-01 00:11:22.345Z" }, "2024-01-01 00:11:22.345Z" },
        .{ .{ .date = given }, "2024-01-02 03:04:05.000Z" },
    };
    const f = Field.init(.date);
    for (prepared) |s| try testing.expectEqualStrings(s[1], (try f.prepareValue(a, s[0])).date.string(&buffer));
    const optional: Field = .{ .date = .{ .name = "test" } };
    const required: Field = .{ .date = .{ .name = "test", .required = true } };
    try env.expectValue(optional, "test", .{ .integer = 123 }, true);
    try env.expectValue(optional, "test", .{ .date = .{} }, false);
    try env.expectValue(required, "test", .{ .date = .{} }, true);
    try env.expectValue(required, "test", .{ .date = given }, false);
}

test "date field: settings" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const date: DateTime = .fromUnix(1704164645);
    const earlier = date.add(-5 * std.time.ns_per_s);
    const zero: DateTime = .{};
    for ([_][2]DateTime{ .{ zero, zero }, .{ date, zero }, .{ zero, date }, .{ date, date }, .{ date, earlier }, .{ earlier, date } }) |s| {
        try env.expectKeys(&.{ .date = .{ .id = "test", .name = "test", .min = s[0], .max = s[1] } }, &env.collection, &.{});
    }
}
