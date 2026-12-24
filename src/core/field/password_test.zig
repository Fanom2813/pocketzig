// Ported from: core/field_password_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const Env = @import("tests.zig").Env;
const Value = @import("../value.zig").Value;
const Secret = @import("../value.zig").Password;
const Bytes = []const u8;

test "password field: prepare and driver values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const f: Field = .{ .password = .{ .name = "test" } };
    const prepared = [_]struct { Value, Bytes }{
        .{ .{ .text = "" }, "" },       .{ .{ .text = "test" }, "test" },      .{ .{ .bool = false }, "false" },
        .{ .{ .bool = true }, "true" }, .{ .{ .float = 123.456 }, "123.456" },
    };
    for (prepared) |s| try testing.expectEqualStrings(s[1], (try f.prepareValue(a, s[0])).password.hash);

    for ([_]struct { Value, Bytes }{ .{ .{ .integer = 123 }, "" }, .{ .{ .text = "abc" }, "" }, .{ .{ .text = "$2abc" }, "$2abc" } }) |s| {
        try testing.expectEqualStrings(s[1], (try f.driverValue(a, s[0])).text);
    }
    var failed: Secret = .{ .hash = "test", .last_error = error.ExampleError };
    try testing.expectError(error.ExampleError, f.driverValue(a, .{ .password = &failed }));
}

test "password field: validate values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const seventy_two: [72]u8 = @splat('a');
    try env.expectValue(.{ .password = .{ .name = "test" } }, "test", .{ .text = "123" }, true);
    const Case = struct { fields.Password, Secret, bool };
    const cases = [_]Case{
        .{ .{}, .{}, false },
        .{ .{ .required = true }, .{}, true },
        .{ .{ .required = true }, .{ .plain = "test" }, true },
        .{ .{ .required = true }, .{ .hash = "test" }, false },
        .{ .{}, .{ .last_error = error.Test }, true },
        .{ .{ .min = 3 }, .{ .plain = "аб" }, true },
        .{ .{ .min = 3 }, .{ .plain = "абв" }, false },
        .{ .{}, .{ .plain = &seventy_two }, true },
        .{ .{}, .{ .plain = seventy_two[0..71] }, false },
        .{ .{ .max = 2 }, .{ .plain = "абв" }, true },
        .{ .{ .max = 2 }, .{ .plain = "аб" }, false },
        .{ .{ .pattern = "\\d+" }, .{ .plain = "abc" }, true },
        .{ .{ .pattern = "\\d+" }, .{ .plain = "123" }, false },
    };
    for (cases) |s| {
        var f = s[0];
        f.name = "test";
        var secret = s[1];
        try env.expectValue(.{ .password = f }, "test", .{ .password = &secret }, s[2]);
    }
}

test "password field: settings" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const Case = struct { fields.Password, []const Bytes };
    const cases = [_]Case{
        .{ .{}, &.{} },
        .{ .{ .pattern = "(invalid" }, &.{"pattern"} },
        .{ .{ .pattern = "\\d+" }, &.{} },
        .{ .{ .min = -1 }, &.{"min"} },
        .{ .{ .min = 72 }, &.{"min"} },
        .{ .{ .min = 5 }, &.{} },
        .{ .{ .min = 2, .max = 1 }, &.{"max"} },
        .{ .{ .min = 2, .max = 3 }, &.{} },
        .{ .{ .max = 72 }, &.{"max"} },
        .{ .{ .cost = 3 }, &.{"cost"} },
        .{ .{ .cost = 32 }, &.{"cost"} },
        .{ .{ .cost = 12 }, &.{} },
    };
    for (cases) |s| {
        var f = s[0];
        f.id = "test";
        f.name = "test";
        try env.expectKeys(&.{ .password = f }, &env.collection, s[1]);
    }
}

test "password field: setter and getters" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const f: Field = .{ .password = .{ .name = "test", .cost = 4 } };
    try env.expectSetter(f, "example", .{ .text = "abc" }, null);
    try env.expectSetter(f, "test", .{ .text = "abc" }, "\"abc\"");

    try env.collection.fields.add(env.arena(), f);
    const r = try env.record();
    var secret: Secret = .{ .hash = "test_hash", .plain = "test_plain" };
    try r.setRaw("test", .{ .password = &secret });
    try testing.expectEqualStrings("test_plain", r.get("test").text);
    try testing.expectEqualStrings("test_hash", r.get("test:hash").text);
    try testing.expect(r.get("example") == .null);
}

// Not in Go's field tests: what the setter and the interceptor leave behind.
test "password field: hashing" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const bcrypt = @import("../../tools/security/bcrypt.zig");
    const f: Field = .{ .password = .{ .name = "test", .cost = 4 } };
    try env.collection.fields.add(env.arena(), f);
    const r = try env.record();
    try r.set("test", .{ .text = "secret" });
    try testing.expect(try bcrypt.verify(testing.io, "secret", r.get("test:hash").text));
    try f.interceptBefore(r, .after_create);
    try testing.expectEqualStrings("", r.get("test").text);
    const long: [73]u8 = @splat('a');
    try r.set("test", .{ .text = &long });
    try testing.expect(try f.validateValue(env.t.app, r) != null);
    try testing.expectError(error.PasswordTooLong, f.driverValue(env.arena(), r.getRaw("test")));
}
