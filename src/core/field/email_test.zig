// Ported from: core/field_email_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const Env = @import("tests.zig").Env;
const Bytes = []const u8;

test "email field: values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const prepared = [_]struct { @import("../value.zig").Value, Bytes }{
        .{ .{ .text = "" }, "" },       .{ .{ .text = "test" }, "test" },      .{ .{ .bool = false }, "false" },
        .{ .{ .bool = true }, "true" }, .{ .{ .float = 123.456 }, "123.456" },
    };
    for (prepared) |s| try testing.expectEqualStrings(s[1], (try Field.init(.email).prepareValue(a, s[0])).text);

    try env.expectValue(.{ .email = .{ .name = "test" } }, "test", .{ .integer = 123 }, true);
    const Case = struct { fields.Email, Bytes, bool };
    const cases = [_]Case{
        .{ .{}, "", false },
        .{ .{ .required = true }, "", true },
        .{ .{ .required = true }, "test@example.com", false },
        .{ .{}, "invalid", true },
        .{ .{ .only_domains = &.{ "example.org", "example.net" } }, "test@example.com", true },
        .{ .{ .only_domains = &.{ "example.org", "example.com" } }, "test@example.com", false },
        .{ .{ .except_domains = &.{ "example.org", "example.com" } }, "test@example.com", true },
        .{ .{ .except_domains = &.{ "example.org", "example.net" } }, "test@example.com", false },
    };
    for (cases) |s| {
        var f = s[0];
        f.name = "test";
        try env.expectValue(.{ .email = f }, "test", .{ .text = s[1] }, s[2]);
    }
}

test "email field: settings" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const Case = struct { []const Bytes, []const Bytes, []const Bytes };
    const cases = [_]Case{
        .{ &.{}, &.{}, &.{} },
        .{ &.{"example.com"}, &.{"example.org"}, &.{ "onlyDomains", "exceptDomains" } },
        .{ &.{ "example.com", "invalid" }, &.{}, &.{"onlyDomains"} },
        .{ &.{ "example.com", "example.org" }, &.{}, &.{} },
        .{ &.{}, &.{ "example.com", "invalid" }, &.{"exceptDomains"} },
        .{ &.{}, &.{ "example.com", "example.org" }, &.{} },
    };
    for (cases) |s| {
        const f: Field = .{ .email = .{ .id = "test", .name = "test", .only_domains = s[0], .except_domains = s[1] } };
        try env.expectKeys(&f, &env.collection, s[2]);
    }
}
