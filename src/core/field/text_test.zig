// Ported from: core/field_text_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const tests = @import("tests.zig");
const Env = tests.Env;
const Value = @import("../value.zig").Value;
const Collection = @import("../Collection.zig");
const Record = @import("../Record.zig");
const Bytes = []const u8;

test "text field: prepare and validate values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.t.arena.allocator();
    const text = Field.init(.text);
    const prepared = [_]struct { Value, Bytes }{
        .{ .{ .text = "" }, "" },       .{ .{ .text = "test" }, "test" },      .{ .{ .bool = false }, "false" },
        .{ .{ .bool = true }, "true" }, .{ .{ .float = 123.456 }, "123.456" },
    };
    for (prepared) |s| try testing.expectEqualStrings(s[1], (try text.prepareValue(a, s[0])).text);

    env.collection = (try env.t.collection("demo1")).*;
    var select = try @import("../record_query.zig").recordQuery(a, &env.collection);
    select.limit = 1;
    const existing = (try @import("../record_query.zig").all(env.t.app, a, &env.collection, select))[0];
    const upper = try std.ascii.allocUpperString(a, existing.id);

    const five_thousand: [5001]u8 = @splat('a');
    try env.expectValue(.{ .text = .{ .name = "test" } }, "test", .{ .integer = 123 }, true);
    const Case = struct { fields.Text, Bytes, bool };
    const cases = [_]Case{
        .{ .{ .pattern = "\\d+", .min = 10, .max = 100 }, "", false },
        .{ .{ .required = true }, "", true },
        .{ .{ .required = true }, "abc", false },
        .{ .{}, "abc/", false },
        .{ .{}, "abc\\", false },
        .{ .{}, "abc.", false },
        .{ .{}, "ab c", false },
        .{ .{}, "abc*", false },
        .{ .{ .primary_key = true }, "abc/", true },
        .{ .{ .primary_key = true }, "abc\\", true },
        .{ .{ .primary_key = true }, "abc.", true },
        .{ .{ .primary_key = true }, "ab c", true },
        .{ .{ .primary_key = true }, "abc*", true },
        .{ .{}, "aUx", false },
        .{ .{ .primary_key = true }, "aUx", true },
        .{ .{ .primary_key = true }, "aUx-", false },
        .{ .{ .primary_key = true }, "", true },
        .{ .{ .primary_key = true }, "abcd", false },
        .{ .{ .primary_key = true }, upper, true },
        .{ .{ .min = 4 }, "абв", true },
        .{ .{ .min = 3 }, "абв", false },
        .{ .{}, &five_thousand, true },
        .{ .{}, five_thousand[0..500], false },
        .{ .{ .max = 2 }, "абв", true },
        .{ .{ .min = 3 }, "абв", false },
        .{ .{ .pattern = "\\d+" }, "abc", true },
        .{ .{ .pattern = "\\d+" }, "123", false },
    };
    for (cases) |s| {
        var f = s[0];
        f.name = "test";
        try env.expectValue(.{ .text = f }, "test", .{ .text = s[1] }, s[2]);
    }
}

test "text field: settings" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.t.arena.allocator();
    const Case = struct { fields.Text, []const Bytes };
    const cases = [_]Case{
        .{ .{ .id = "test", .name = "test" }, &.{} },
        .{ .{ .id = "test", .name = "id", .primary_key = true, .pattern = "\\d+" }, &.{"required"} },
        .{ .{ .id = "test", .name = "id", .primary_key = true, .required = true }, &.{"pattern"} },
        .{ .{ .id = "test", .name = "id", .required = true, .primary_key = true, .hidden = true, .pattern = "\\d+" }, &.{"hidden"} },
        .{ .{ .id = "test", .name = "test", .primary_key = true, .required = true, .pattern = "\\d+" }, &.{"name"} },
        .{ .{ .id = "test2", .name = "id", .primary_key = true, .pattern = "\\d+", .required = true }, &.{"primaryKey"} },
        .{ .{ .id = "test2", .name = "id", .pattern = "(invalid" }, &.{"pattern"} },
        .{ .{ .id = "test2", .name = "id", .pattern = "\\d+" }, &.{} },
        .{ .{ .id = "test2", .name = "id", .autogenerate_pattern = "(invalid" }, &.{"autogeneratePattern"} },
        .{ .{ .id = "test2", .name = "id", .autogenerate_pattern = "[a-z]+" }, &.{} },
        .{ .{ .id = "test2", .name = "id", .pattern = "\\d+", .autogenerate_pattern = "[a-z]+" }, &.{"autogeneratePattern"} },
        .{ .{ .id = "test", .name = "test", .max = 1 << 53 }, &.{"max"} },
        .{ .{ .id = "test", .name = "test", .max = -1 }, &.{"max"} },
        .{ .{ .id = "test", .name = "test", .min = 1 << 53 }, &.{"min"} },
        .{ .{ .id = "test", .name = "test", .min = -1 }, &.{"min"} },
    };
    for (cases) |s| {
        var collection: Collection = try .init(a, testing.io, "base", "test_collection", "");
        collection.fields.getByName("id").?.setId("test");
        const f: Field = .{ .text = s[0] };
        try collection.fields.add(a, f);
        try env.expectKeys(&f, &collection, s[1]);
    }
}

test "text field: autogenerate and setters" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.t.arena.allocator();
    const f: Field = .{ .text = .{ .name = "test", .autogenerate_pattern = "abc" } };
    const Case = struct { fields.Action, ?Bytes, bool, Bytes };
    const cases = [_]Case{
        .{ .update, null, false, "" },     .{ .create, null, false, "abc" }, .{ .validate, null, false, "abc" },
        .{ .create, "123", false, "123" }, .{ .validate, null, true, "" },
    };
    for (cases) |s| {
        const r = try env.record();
        if (s[1]) |value| try r.setRaw("test", .{ .text = value });
        if (s[2]) {
            r.id = "test";
            try r.postScan();
        }
        try f.interceptBefore(r, s[0]);
        try testing.expectEqualStrings(s[3], try r.getString("test"));
    }

    const Setter = struct { Bytes, Bytes, ?Bytes };
    const setters = [_]Setter{
        .{ "example", "test", null },                .{ "test", "test", "abc" },
        .{ "test:autogenerate", "test", "abctest" }, .{ "test:autogenerate", "", "abc" },
    };
    for (setters) |s| {
        var collection: Collection = try .init(a, testing.io, "base", "test_collection", "");
        const field: Field = .{ .text = .{ .name = "test", .autogenerate_pattern = s[1] } };
        try collection.fields.add(a, field);
        const modifier = field.matchSetter(s[0]);
        try testing.expectEqual(s[2] != null, modifier != null);
        const expected = s[2] orelse continue;
        const r = try Record.init(a, testing.io, &collection);
        try r.set(s[0], .{ .text = "abc" });
        try testing.expectEqualStrings(expected, try r.getString("test"));
    }
}
