// Ported from: core/collection_import_test.go
const std = @import("std");
const testing = std.testing;
const events = @import("events.zig");
const import = @import("collection_import.zig");
const collections = @import("collections.zig");
const TestApp = @import("test_app.zig").TestApp;
const Bytes = []const u8;

const title =
    \\{"id":"_2hlxbmp","name":"title","type":"text","system":false,"required":true,"min":3,"max":null,"pattern":""}
;

const replace_all =
    \\[{"id":"wsmn24bux7wo113","name":"demo","fields":[
++ title ++
    \\],"indexes":[]},{"name":"import1","fields":[{"name":"active","type":"bool"}]}]
;

/// The number of collections and of the system ones.
fn counts(t: *TestApp) ![2]usize {
    var system: usize = 0;
    const all = try collections.findAll(t.app, t.arena.allocator(), &.{});
    for (all) |c| system += @intFromBool(c.system);
    return .{ all.len, system };
}

fn expectFieldCounts(t: *TestApp, expected: []const struct { Bytes, usize }) !void {
    for (expected) |item| {
        errdefer std.debug.print("collection: {s}\n", .{item[0]});
        const c = try collections.findByNameOrId(t.app, t.arena.allocator(), item[0]);
        try testing.expectEqual(item[1], c.fields.items().len);
    }
}

const Scenario = struct {
    name: Bytes,
    data: Bytes,
    delete_missing: bool = false,
    fails: bool = false,
    /// What is added to the number of collections; with `only_system` the system ones are the base.
    added: usize = 0,
    only_system: bool = false,
};

fn check(s: Scenario) !TestApp {
    errdefer std.debug.print("scenario: {s}\n", .{s.name});
    var t: TestApp = try .init();
    errdefer t.deinit();
    const before = try counts(&t);
    var failure: events.Failure = .{};
    const result = import.importCollectionsByMarshaledJSON(t.app, t.arena.allocator(), s.data, s.delete_missing, &failure);
    if (s.fails) {
        if (result) |_| return error.TestExpectedError else |_| {}
    } else result catch |err| {
        std.debug.print("{s}\n", .{failure.message});
        return err;
    };
    try testing.expectEqual(before[@intFromBool(s.only_system)] + s.added, (try counts(&t))[0]);
    return t;
}

test "ImportCollections" { // TestImportCollections, TestImportCollectionsByMarshaledJSON
    for ([_]Scenario{
        .{ .name = "empty collections", .data = "[]", .fails = true },
        .{ .name = "invalid json array", .data = "{\"test\":123}", .fails = true },
        .{ .name = "minimal import", .data =
        \\[{"name":"import_test1","type":"auth"},{"name":"import_test2","fields":[{"name":"test","type":"text"}]}]
        , .added = 2 },
        .{ .name = "collection validations", .data =
        \\[{"name":""},{"name":"import_test2","fields":[{"name":"test","type":"text"}]}]
        , .fails = true },
        .{ .name = "field settings validation", .data =
        \\[{"name":"import_test","fields":[{"name":"test","type":"text","min":-1}]}]
        , .fails = true },
        .{ .name = "new + update + delete", .data = replace_all, .delete_missing = true, .added = 2, .only_system = true },
    }) |s| {
        var t = try check(s);
        t.deinit();
    }
}

test "ImportCollections keeping the missing ones" {
    var t = try check(.{ .name = "deleteMissing: false", .data =
    \\[{"name":"demo1","fields":[
    ++ title ++
    \\,{"id":"_2hlxbmp","name":"field_with_duplicate_id","type":"text","system":false,"required":true,"unique":false,"min":4,"max":null,"pattern":""},
    \\{"id":"abcd_import","name":"new_field","type":"text"}]},
    \\{"name":"new_import","fields":[{"id":"abcd_import","name":"active","type":"bool"}]}]
    , .added = 1 });
    defer t.deinit();
    try expectFieldCounts(&t, &.{
        .{ "_authOrigins", 6 }, .{ "nologin", 10 }, .{ "demo1", 19 }, .{ "demo2", 5 }, .{ "demo3", 5 },
        .{ "demo4", 16 },       .{ "demo5", 9 },    .{ "new_import", 2 },
    });
}

test "ImportCollections over an existing one" { // TestImportCollectionsUpdateRules
    for ([_]struct { Bytes, bool }{
        .{
            \\[{"name":"clients","authToken":{"duration":100},"fields":[{"name":"test","type":"text"}]}]
            , false,
        },
        .{
            \\[{"id":"v851q4r790rhknl","authToken":{"duration":100},"fields":[{"name":"test","type":"text"}]}]
            , false,
        },
        .{
            \\[{"id":"v851q4r790rhknl","authToken":{"duration":100},"fields":[{"name":"test","type":"text"}],
            \\"passwordAuth":{"identityFields":["email"]},"indexes":[
            \\"CREATE UNIQUE INDEX `_v851q4r790rhknl_email_idx` ON `clients` (email) WHERE email != ''",
            \\"CREATE UNIQUE INDEX `_v851q4r790rhknl_tokenKey_idx` ON `clients` (tokenKey)"]}]
            , true,
        },
    }) |s| {
        var t: TestApp = try .init();
        defer t.deinit();
        const a = t.arena.allocator();
        const before = try collections.findByNameOrId(t.app, a, "clients");
        var failure: events.Failure = .{};
        errdefer std.debug.print("{s}\n{s}\n", .{ s[0], failure.message });
        try import.importCollectionsByMarshaledJSON(t.app, a, s[0], s[1], &failure);
        const after = try collections.findByNameOrId(t.app, a, "clients");
        try testing.expectEqual(100, after.auth.auth_token.duration);
        try testing.expectEqualStrings(before.auth.auth_token.secret, after.auth.auth_token.secret);
        try testing.expectEqualStrings(before.name, after.name);
        try testing.expectEqualStrings(before.id, after.id);
        try testing.expect(after.fields.getByName("test") != null);
        var system: usize = 0;
        for (before.fields.items()) |*f| {
            system += @intFromBool(f.system());
            if (!s[1] or f.system()) try testing.expect(after.fields.getByName(f.name()) != null);
        }
        const expected = if (s[1]) system + 1 else before.fields.items().len + 1;
        try testing.expectEqual(expected, after.fields.items().len);
    }
}

test "ImportCollections creating one" { // TestImportCollectionsCreateRules
    var t = try check(.{ .name = "create", .data =
    \\[{"name":"new_test","type":"auth","authToken":{"duration":123},"fields":[{"name":"test","type":"text"}]}]
    , .added = 1 });
    defer t.deinit();
    const a = t.arena.allocator();
    const c = try collections.findByNameOrId(t.app, a, "new_test");
    var out: std.Io.Writer.Allocating = .init(a);
    try c.writeJson(a, &out.writer);
    for ([_]Bytes{
        "\"name\":\"new_test\"",  "\"fields\":[",    "\"name\":\"id\"",   "\"name\":\"email\"", "\"name\":\"tokenKey\"",
        "\"name\":\"password\"", "\"name\":\"test\"", "\"indexes\":[", "CREATE UNIQUE INDEX", "\"duration\":123",
    }) |part| try testing.expect(std.mem.find(u8, out.written(), part) != null);
}
