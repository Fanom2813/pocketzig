// Ported from: core/fields_list_test.go
const std = @import("std");
const testing = std.testing;
const Field = @import("field.zig").Field;
const FieldsList = @import("fields_list.zig").FieldsList;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

fn text(id: Bytes, name: Bytes) Field {
    return .{ .text = .{ .id = id, .name = name } };
}

fn expectNames(list: FieldsList, names: []const Bytes) !void {
    try testing.expectEqual(names.len, list.items().len);
    for (names, list.items()) |name, *field| try testing.expectEqualStrings(name, field.name());
}

fn string(a: Allocator, list: FieldsList) !Bytes {
    var out: std.Io.Writer.Allocating = .init(a);
    try list.write(a, &out.writer);
    return out.written();
}

test "new, clone, names, map, lookups and removal" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new = try FieldsList.init(a, &.{ text("id1", "test1"), text("", "test2"), text("id1", "test1_new") });
    try expectNames(new, &.{ "test1_new", "test2" });
    for (new.items()) |*f| try testing.expect(f.id().len > 0);

    const first = try FieldsList.init(a, &.{ text("", "test1"), .{ .email = .{ .name = "test2" } } });
    const copy = try first.clone(a);
    try testing.expectEqualStrings(try string(a, first), try string(a, copy));
    first.items()[0].setName("test1_update");
    try testing.expectEqualStrings("test1", copy.items()[0].name());

    const two = try FieldsList.init(a, &.{ text("id1", "test1"), .{ .email = .{ .id = "id2", .name = "test2" } } });
    const names = try two.names(a);
    try testing.expectEqual(2, names.len);
    const map = try two.asMap(a);
    try testing.expectEqual(2, map.count());
    try testing.expect(map.contains("test1") and map.contains("test2"));
    try testing.expectEqual(null, two.getById("test1"));
    try testing.expectEqualStrings("id2", two.getById("id2").?.id());
    try testing.expectEqual(null, two.getByName("id1"));
    try testing.expectEqualStrings("test2", two.getByName("test2").?.name());

    var six = try FieldsList.init(a, &.{
        text("id1", "test1"), text("id2", "test2"), text("id3", "test3"),
        text("id4", "test4"), text("id5", "test5"), text("id6", "test6"),
    });
    six.removeById("id2");
    six.removeById("test3");
    six.removeByName("test5");
    six.removeByName("id6");
    try expectNames(six, &.{ "test1", "test3", "test4", "test6" });
}

test "Add" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list = try FieldsList.init(a, &.{ text("", ""), text("", "test1"), text("f2Id", "test2"), text("f3Id", "test3") });
    try list.add(a, .{ .email = .{ .id = "f2Id", .name = "test2_new" } });
    try list.add(a, .{ .url = .{ .name = "test4" } });
    try testing.expectEqual(5, list.items().len);
    for (list.items()) |*f| try testing.expect(f.id().len > 0);
    try testing.expect(list.getById("f2Id").?.* == .email);
    try testing.expect(list.getByName("test4") != null);
}

test "AddMarshaledJSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Expected = struct { Bytes, std.meta.Tag(Field) };
    const Case = struct { ?Bytes, bool, []const Expected };
    const abc = [_]Expected{.{ "abc", .number }};
    const cases = [_]Case{
        .{ null, false, &abc },
        .{ "[]", false, &abc },
        .{ "{}", true, &abc },
        .{ "[{}]", true, &abc },
        .{ "{\"type\":\"missing\",\"name\":\"test\"}", true, &abc },
        .{ "{\"type\":\"text\",\"name\":\"test\"}", false, &.{ .{ "abc", .number }, .{ "test", .text } } },
        .{ "[{\"type\":\"text\",\"name\":\"test1\"},{\"type\":\"url\",\"name\":\"test2\"}]", false, &.{ .{ "abc", .number }, .{ "test1", .text }, .{ "test2", .url } } },
        .{ "[{\"type\":\"text\",\"name\":\"test1\"},{\"type\":\"url\",\"name\":\"test2\"},{\"type\":\"text\",\"name\":\"abc2\", \"id\":\"abc_id\"}]", false, &.{ .{ "abc2", .text }, .{ "test1", .text }, .{ "test2", .url } } },
    };
    for (cases) |s| {
        var list = try FieldsList.init(a, &.{.{ .number = .{ .name = "abc", .id = "abc_id" } }});
        const failed = if (list.addJson(a, s[0])) |_| false else |_| true;
        try testing.expectEqual(s[1], failed);
        try testing.expectEqual(s[2].len, list.items().len);
        for (s[2]) |expected| try testing.expectEqual(expected[1], std.meta.activeTag(list.getByName(expected[0]).?.*));
    }
}

test "AddAt and AddMarshaledJSONAt" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { i64, []const Bytes };
    const end: []const Bytes = &.{ "test1", "test2_new", "test3", "test4" };
    const after: []const Bytes = &.{ "test1", "test3", "test2_new", "test4" };
    const cases = [_]Case{
        .{ -2, end },
        .{ -1, end },
        .{ 0, &.{ "test2_new", "test4", "test1", "test3" } },
        .{ 1, &.{ "test1", "test2_new", "test4", "test3" } },
        .{ 2, after },
        .{ 3, after },
        .{ 4, after },
        .{ 5, after },
    };
    for (cases) |s| {
        const start = [_]Field{ text("f1Id", "test1"), text("f2Id", "test2"), text("f3Id", "test3") };
        var list = try FieldsList.init(a, &start);
        try list.addAt(a, s[0], &.{ .{ .email = .{ .id = "f2Id", .name = "test2_new" } }, .{ .url = .{ .name = "test4" } } });
        try expectNames(list, s[1]);

        var other = try FieldsList.init(a, &start);
        try other.addJsonAt(a, s[0],
            \\[{"id":"f2Id", "name":"test2_new", "type": "text"},
            \\ {"name": "test4", "type": "text"}]
        );
        try expectNames(other, s[1]);
    }
}

const minimum = "[{\"id\":\"123\",\"name\":\"test1\",\"type\":\"text\",\"required\":true},{\"id\":\"456\",\"name\":\"test2\",\"type\":\"bool\"}]";
const minimum_out = "[{\"autogeneratePattern\":\"\",\"help\":\"\",\"hidden\":false,\"id\":\"123\",\"max\":0,\"min\":0,\"name\":\"test1\",\"pattern\":\"\",\"presentable\":false,\"primaryKey\":false,\"required\":true,\"system\":false,\"type\":\"text\"},{\"help\":\"\",\"hidden\":false,\"id\":\"456\",\"name\":\"test2\",\"presentable\":false,\"required\":false,\"system\":false,\"type\":\"bool\"}]";
const all_options = "[{\"autogeneratePattern\":\"\",\"help\":\"abc\",\"hidden\":true,\"id\":\"123\",\"max\":12,\"min\":0,\"name\":\"test1\",\"pattern\":\"\",\"presentable\":true,\"primaryKey\":false,\"required\":true,\"system\":false,\"type\":\"text\"},{\"help\":\"def\",\"hidden\":false,\"id\":\"456\",\"name\":\"test2\",\"presentable\":false,\"required\":false,\"system\":true,\"type\":\"bool\"}]";
const unknown = "[{\"id\":\"123\",\"name\":\"test1\",\"type\":\"unknown\"},{\"id\":\"456\",\"name\":\"test2\",\"type\":\"bool\"}]";

test "String, Scan and JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("[]", try string(a, .{}));
    const some = try string(a, try FieldsList.init(a, &.{ text("f1id", "test1"), .{ .bool = .{ .id = "f2id", .name = "test2" } }, .{ .url = .{ .id = "f3id", .name = "test3" } } }));
    for ([_]Bytes{ "\"type\":\"bool\"", "\"type\":\"url\"", "\"type\":\"text\"", "\"id\":\"f1id\"", "\"id\":\"f2id\"", "\"id\":\"f3id\"", "\"name\":\"test1\"", "\"name\":\"test2\"", "\"name\":\"test3\"" }) |part| {
        try testing.expect(std.mem.find(u8, some, part) != null);
    }

    const Case = struct { ?Bytes, bool, Bytes };
    const scans = [_]Case{
        .{ null, false, "[]" },          .{ "", false, "[]" },        .{ "[]", false, "[]" },
        .{ "invalid", true, "[]" },      .{ "[{}]", true, "[]" },     .{ unknown, true, "[]" },
        .{ minimum, false, minimum_out }, .{ all_options, false, all_options },
    };
    for (scans) |s| {
        const result = FieldsList.scan(a, s[0]);
        try testing.expectEqual(s[1], std.meta.isError(result));
        try testing.expectEqualStrings(s[2], try string(a, result catch .{}));
    }
    const parses = [_]Case{
        .{ "", true, "[]" },             .{ "invalid", true, "[]" },  .{ "[]", false, "[]" },
        .{ "[{}]", true, "[]" },         .{ unknown, true, "[]" },    .{ minimum, false, minimum_out },
        .{ all_options, false, all_options },
    };
    for (parses) |s| {
        const result = FieldsList.fromJson(a, s[0].?);
        try testing.expectEqual(s[1], std.meta.isError(result));
        try testing.expectEqualStrings(s[2], try string(a, result catch .{}));
    }
}
