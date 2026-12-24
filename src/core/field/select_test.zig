// Ported from: core/field_select_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const Env = @import("tests.zig").Env;
const Value = @import("../value.zig").Value;
const Bytes = []const u8;

test "select field: column type and multiple" {
    const cases = [_]struct { i64, Bytes, bool }{
        .{ 0, "TEXT DEFAULT '' NOT NULL", false },
        .{ 1, "TEXT DEFAULT '' NOT NULL", false },
        .{ 2, "JSON DEFAULT '[]' NOT NULL", true },
    };
    for (cases) |s| {
        const f: Field = .{ .select = .{ .max_select = s[0] } };
        try testing.expectEqualStrings(s[1], f.columnType());
        try testing.expectEqual(s[2], f.isMultiple());
    }
}

test "select field: prepare and driver values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const Case = struct { Value, i64, Bytes };
    const cases = [_]Case{
        .{ .null, 0, "\"\"" },
        .{ .{ .text = "" }, 0, "\"\"" },
        .{ .{ .integer = 123 }, 0, "\"123\"" },
        .{ .{ .text = "a" }, 0, "\"a\"" },
        .{ .{ .text = "[\"a\"]" }, 0, "\"a\"" },
        .{ .{ .list = &.{} }, 0, "\"\"" },
        .{ .{ .list = &.{ "a", "b" } }, 0, "\"b\"" },
        .{ .null, 2, "[]" },
        .{ .{ .text = "" }, 2, "[]" },
        .{ .{ .integer = 123 }, 2, "[\"123\"]" },
        .{ .{ .text = "a" }, 2, "[\"a\"]" },
        .{ .{ .text = "[\"a\"]" }, 2, "[\"a\"]" },
        .{ .{ .list = &.{} }, 2, "[]" },
        .{ .{ .list = &.{ "a", "b", "c" } }, 2, "[\"a\",\"b\",\"c\"]" },
    };
    for (cases) |s| {
        const f: Field = .{ .select = .{ .max_select = s[1] } };
        try env.expectJson(s[2], try f.prepareValue(a, s[0]));
        const driver = try f.driverValue(a, s[0]);
        try testing.expectEqual(f.isMultiple(), driver == .list);
        try testing.expectEqual(!f.isMultiple(), driver == .text);
        try env.expectJson(s[2], driver);
    }
}

test "select field: validate values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const Case = struct { i64, bool, Value, bool };
    // maxSelect, required, value, error
    const cases = [_]Case{
        .{ 1, false, .{ .text = "" }, false },
        .{ 1, true, .{ .text = "" }, true },
        .{ 1, false, .{ .text = "unknown" }, true },
        .{ 1, false, .{ .text = "a" }, false },
        .{ 1, false, .{ .list = &.{ "a", "b" } }, true },
        .{ 2, false, .{ .list = &.{} }, false },
        .{ 2, true, .{ .list = &.{} }, true },
        .{ 2, false, .{ .list = &.{ "a", "unknown" } }, true },
        .{ 2, false, .{ .list = &.{ "a", "b" } }, false },
        .{ 2, false, .{ .list = &.{ "a", "b", "c" } }, true },
        .{ 2, false, .{ .list = &.{ "a", "b", "b", "a" } }, false },
    };
    for (cases) |s| {
        const f: Field = .{ .select = .{ .name = "test", .values = &.{ "a", "b", "c" }, .max_select = s[0], .required = s[1] } };
        try env.expectValue(f, "test", s[2], s[3]);
    }
}

test "select field: settings" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const Case = struct { []const Bytes, i64, []const Bytes };
    const cases = [_]Case{
        .{ &.{}, 0, &.{"values"} },
        .{ &.{ "a", "b" }, 3, &.{"maxSelect"} },
        .{ &.{ "a", "b" }, 2, &.{} },
    };
    for (cases) |s| {
        const f: Field = .{ .select = .{ .id = "test", .name = "test", .values = s[0], .max_select = s[1] } };
        try env.expectKeys(&f, &env.collection, s[2]);
    }
}

test "select field: setters" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const Case = struct { Bytes, Value, i64, ?Bytes };
    const cases = [_]Case{
        .{ "example", .{ .text = "b" }, 1, null },
        .{ "test", .{ .text = "b" }, 1, "\"b\"" },
        .{ "test", .{ .list = &.{ "a", "b" } }, 2, "[\"a\",\"b\"]" },
        .{ "test+", .{ .text = "b" }, 1, "\"b\"" },
        .{ "test+", .{ .list = &.{"a"} }, 2, "[\"c\",\"d\",\"a\"]" },
        .{ "+test", .{ .text = "b" }, 1, "\"d\"" },
        .{ "+test", .{ .list = &.{"a"} }, 2, "[\"a\",\"c\",\"d\"]" },
        .{ "test-", .{ .text = "d" }, 1, "\"c\"" },
        .{ "test-", .{ .list = &.{ "unknown", "c" } }, 2, "[\"d\"]" },
    };
    for (cases) |s| {
        const f: Field = .{ .select = .{ .name = "test", .max_select = s[2], .values = &.{ "a", "b", "c", "d" } } };
        try env.expectSetter(f, s[0], s[1], s[3]);
    }
}
