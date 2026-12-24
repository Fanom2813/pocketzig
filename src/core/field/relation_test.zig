// Ported from: core/field_relation_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const Env = @import("tests.zig").Env;
const Value = @import("../value.zig").Value;
const Collection = @import("../Collection.zig");
const Bytes = []const u8;

test "relation field: column type and multiple" {
    const cases = [_]struct { i64, Bytes, bool }{
        .{ 0, "TEXT DEFAULT '' NOT NULL", false },
        .{ 1, "TEXT DEFAULT '' NOT NULL", false },
        .{ 2, "JSON DEFAULT '[]' NOT NULL", true },
    };
    for (cases) |s| {
        const f: Field = .{ .relation = .{ .max_select = s[0] } };
        try testing.expectEqualStrings(s[1], f.columnType());
        try testing.expectEqual(s[2], f.isMultiple());
    }
}

test "relation field: prepare and driver values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const Case = struct { Value, i64, Bytes };
    const cases = [_]Case{
        .{ .null, 1, "\"\"" },
        .{ .{ .text = "" }, 1, "\"\"" },
        .{ .{ .integer = 123 }, 1, "\"123\"" },
        .{ .{ .text = "a" }, 1, "\"a\"" },
        .{ .{ .text = "[\"a\"]" }, 1, "\"a\"" },
        .{ .{ .list = &.{} }, 1, "\"\"" },
        .{ .{ .list = &.{ "a", "b" } }, 1, "\"b\"" },
        .{ .null, 2, "[]" },
        .{ .{ .text = "" }, 2, "[]" },
        .{ .{ .integer = 123 }, 2, "[\"123\"]" },
        .{ .{ .text = "a" }, 2, "[\"a\"]" },
        .{ .{ .text = "[\"a\"]" }, 2, "[\"a\"]" },
        .{ .{ .list = &.{} }, 2, "[]" },
        .{ .{ .list = &.{ "a", "b", "c" } }, 2, "[\"a\",\"b\",\"c\"]" },
    };
    for (cases) |s| {
        const f: Field = .{ .relation = .{ .max_select = s[1] } };
        try env.expectJson(s[2], try f.prepareValue(a, s[0]));
        const driver = try f.driverValue(a, s[0]);
        try testing.expectEqual(f.isMultiple(), driver == .list);
        try testing.expectEqual(!f.isMultiple(), driver == .text);
        try env.expectJson(s[2], driver);
    }
}

test "relation field: validate values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const demo1 = try env.t.collection("demo1");
    const one = "84nmscqy84lsi1t";
    const two = "al1h9ijdeojtsjy";
    const three = "imy661ixudk5izi";
    const Case = struct { i64, i64, bool, Value, bool };
    // minSelect, maxSelect, required, value, error
    const cases = [_]Case{
        .{ 0, 1, false, .{ .text = "" }, false },
        .{ 0, 1, true, .{ .text = "" }, true },
        .{ 0, 1, false, .{ .text = "achvryl401bhse3" }, true },
        .{ 0, 1, false, .{ .text = one }, false },
        .{ 0, 1, false, .{ .list = &.{ one, two } }, true },
        .{ 0, 2, false, .{ .list = &.{} }, false },
        .{ 0, 2, true, .{ .list = &.{} }, true },
        .{ 0, 2, false, .{ .list = &.{ one, "achvryl401bhse3" } }, true },
        .{ 0, 2, false, .{ .list = &.{ one, two } }, false },
        .{ 0, 2, false, .{ .list = &.{ one, two, three } }, true },
        .{ 2, 99, false, .{ .list = &.{one} }, true },
        .{ 2, 99, false, .{ .list = &.{ one, two, three } }, false },
    };
    for (cases) |s| {
        const f: Field = .{ .relation = .{ .name = "test", .collection_id = demo1.id, .min_select = s[0], .max_select = s[1], .required = s[2] } };
        try env.expectValue(f, "test", s[3], s[4]);
    }
}

test "relation field: settings" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const demo1 = try env.t.collection("demo1");
    const view = "v9gwnfh02gjq1q0";
    const Case = struct { Bytes, i64, i64, bool, []const Bytes };
    // collectionId, minSelect, maxSelect, from a view, errors
    const cases = [_]Case{
        .{ "", 0, 0, false, &.{"collectionId"} },
        .{ demo1.name, 0, 0, false, &.{"collectionId"} },
        .{ demo1.id, 0, 0, false, &.{} },
        .{ view, 0, 0, false, &.{"collectionId"} },
        .{ view, 0, 0, true, &.{} },
        .{ demo1.id, -1, 0, false, &.{"minSelect"} },
        .{ demo1.id, 1, 0, false, &.{"maxSelect"} },
        .{ demo1.id, 2, 1, false, &.{"maxSelect"} },
        .{ demo1.id, 2, 2, false, &.{} },
    };
    for (cases) |s| {
        var collection: Collection = try .init(a, testing.io, "base", "test_collection", "");
        collection.fields.getByName("id").?.setId("test");
        if (s[3]) collection.type = Collection.type_view;
        const f: Field = .{ .relation = .{ .id = "test", .name = "test", .collection_id = s[0], .min_select = s[1], .max_select = s[2] } };
        try collection.fields.add(a, f);
        try env.expectKeys(&f, &collection, s[4]);
    }
}

// Not in Go's field tests: the collection of a saved relation can not change.
test "relation field: the related collection is fixed" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const demo4 = try env.t.collection("demo4");
    const demo1 = try env.t.collection("demo1");
    var f = demo4.fields.getByName("rel_one_cascade").?.*;
    f.relation.collection_id = demo1.id;
    try env.expectKeys(&f, demo4, &.{"collectionId"});
}

test "relation field: setters" {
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
        const f: Field = .{ .relation = .{ .name = "test", .max_select = s[2] } };
        try env.expectSetter(f, s[0], s[1], s[3]);
    }
}
