// Ported from: core/field_autodate_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const tests = @import("tests.zig");
const Env = tests.Env;
const DateTime = @import("../../tools/types/DateTime.zig");
const Value = @import("../value.zig").Value;
const Bytes = []const u8;
// Not yet: TestAutodateRecordResave, which needs saving of records.

test "autodate field: values" {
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
    const f = Field.init(.autodate);
    for (prepared) |s| try testing.expectEqualStrings(s[1], (try f.prepareValue(a, s[0])).date.string(&buffer));
    const auto: Field = .{ .autodate = .{ .name = "test" } };
    try env.expectValue(auto, "test", .{ .integer = 123 }, false);
    try env.expectValue(auto, "abc", .{ .bool = true }, false);
    try env.expectValue(auto, "test", .{ .date = given }, false);
}

test "autodate field: settings, setter and interceptor" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.t.arena.allocator();
    const superusers = try env.t.collection("_superusers");
    const base: fields.Autodate = .{ .id = "test", .name = "test" };
    var f = base;
    try env.expectKeys(&.{ .autodate = f }, superusers, &.{ "onCreate", "onUpdate" });
    f.on_create = true;
    try env.expectKeys(&.{ .autodate = f }, superusers, &.{});
    f.on_create = false;
    f.on_update = true;
    try env.expectKeys(&.{ .autodate = f }, superusers, &.{});
    const created = superusers.fields.getByName("created").?;
    created.autodate.on_create = !created.autodate.on_create;
    created.autodate.on_update = !created.autodate.on_update;
    try env.expectKeys(created, superusers, &.{ "onCreate", "onUpdate" });

    const initial: DateTime = .parse("2024-01-02 03:04:05.789Z");
    const field: Field = .{ .autodate = .{ .name = "test" } };
    try env.collection.fields.add(a, field);
    try testing.expectEqual(null, field.matchSetter("abc"));
    const r = try env.record();
    try r.setRaw("test", .{ .date = initial });
    try r.set("test", .{ .date = .now(testing.io) });
    try testing.expectEqualStrings("2024-01-02 03:04:05.789Z", try r.getString("test"));

    const Case = struct { fields.Action, bool, bool, bool, enum { empty, now, kept } };
    const cases = [_]Case{
        .{ .delete, true, true, false, .empty },
        .{ .create_execute, false, true, false, .empty },
        .{ .create_execute, true, true, false, .now },
        .{ .create_execute, true, true, true, .kept },
        .{ .update_execute, true, false, false, .empty },
        .{ .update_execute, true, true, false, .now },
        .{ .update_execute, true, true, true, .kept },
    };
    for (cases) |s| {
        const item: Field = .{ .autodate = .{ .name = "test", .on_create = s[1], .on_update = s[2] } };
        const record = try env.record();
        if (s[3]) try record.setRaw("test", .{ .date = initial });
        try item.interceptBefore(record, s[0]);
        try item.interceptAfter(record, s[0]);
        const got = try record.getDateTime("test");
        switch (s[4]) {
            .empty => try testing.expect(got.isZero()),
            .now => try testing.expect(!got.isZero() and got.ns != initial.ns),
            .kept => try testing.expectEqual(initial.ns, got.ns),
        }
    }
}
