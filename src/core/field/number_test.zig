// Ported from: core/field_number_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const tests = @import("tests.zig");
const Env = tests.Env;
const Value = @import("../value.zig").Value;
const Bytes = []const u8;

test "number field" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.t.arena.allocator();
    const number = Field.init(.number);
    const prepared = [_]struct { Value, f64 }{
        .{ .{ .text = "" }, 0 },   .{ .{ .text = "test" }, 0 }, .{ .{ .bool = false }, 0 },
        .{ .{ .bool = true }, 1 }, .{ .{ .integer = -2 }, -2 }, .{ .{ .float = 123.456 }, 123.456 },
    };
    for (prepared) |s| try testing.expectEqual(s[1], (try number.prepareValue(a, s[0])).float);

    try env.expectValue(.{ .number = .{ .name = "test" } }, "test", .{ .text = "123" }, true);
    const Case = struct { fields.Number, f64, bool };
    const cases = [_]Case{
        .{ .{}, 0, false },                     .{ .{ .required = true }, 0, true },
        .{ .{ .required = true }, 123, false }, .{ .{ .only_int = true }, 123.456, true },
        .{ .{ .only_int = true }, 123, false }, .{ .{ .min = 2 }, 1, true },
        .{ .{ .min = 2 }, 2, false },           .{ .{ .max = 2 }, 3, true },
        .{ .{ .max = 2 }, 2, false },
    };
    for (cases) |s| {
        var f = s[0];
        f.name = "test";
        try env.expectValue(.{ .number = f }, "test", .{ .float = s[1] }, s[2]);
    }
    for ([_]Bytes{ "Inf", "NaN" }) |raw| {
        const r = try env.record();
        try r.set("test", .{ .text = raw });
        try testing.expect(try (Field{ .number = .{ .name = "test" } }).validateValue(env.t.app, r) != null);
    }

    const Settings = struct { fields.Number, []const Bytes };
    const settings = [_]Settings{
        .{ .{}, &.{} },
        .{ .{ .min = 1.2 }, &.{} },
        .{ .{ .only_int = true, .min = 1.2 }, &.{"min"} },
        .{ .{ .only_int = true, .min = 1 }, &.{} },
        .{ .{ .max = 1.2 }, &.{} },
        .{ .{ .only_int = true, .max = 1.2 }, &.{"max"} },
        .{ .{ .only_int = true, .max = 1 }, &.{} },
        .{ .{ .min = 2, .max = 0 }, &.{"max"} },
        .{ .{ .min = 0, .max = -1 }, &.{"max"} },
        .{ .{ .min = 2, .max = 2 }, &.{} },
        .{ .{ .min = 2, .max = 3 }, &.{} },
    };
    for (settings) |s| {
        var f = s[0];
        f.id = "test";
        f.name = "test";
        try env.expectKeys(&.{ .number = f }, &env.collection, s[1]);
    }

    const field: Field = .{ .number = .{ .name = "test" } };
    try env.collection.fields.add(a, field);
    try testing.expectEqual(null, field.matchSetter("abc"));
    for ([_]struct { Bytes, Bytes, f64 }{ .{ "test", "123.456", 123.456 }, .{ "test+", "1.5", 3.5 }, .{ "test-", "1.5", 0.5 } }) |s| {
        const r = try env.record();
        try r.setRaw("test", .{ .float = 2 });
        try r.set(s[0], .{ .text = s[1] });
        try testing.expectEqual(s[2], r.get("test").float);
    }
}
