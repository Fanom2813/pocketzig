// Partial port of: core/record_model_test.go, record_query_test.go, collection_query_test.go (missing: the tests of
// saving, hooks, filters, auth tokens and files, and the getters that only repeat the casts of value.zig)
const std = @import("std");
const testing = std.testing;
const json = @import("../tools/json.zig");
const expression = @import("../db/expression.zig");
const Collection = @import("Collection.zig");
const Record = @import("Record.zig");
const Field = @import("field.zig").Field;
const Value = @import("value.zig").Value;
const collections = @import("collections.zig");
const record_query = @import("record_query.zig");
const TestApp = @import("test_app.zig").TestApp;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

fn toJson(a: Allocator, r: *const Record) !Bytes {
    var out: std.Io.Writer.Allocating = .init(a);
    try r.writeJson(&out.writer);
    return out.written();
}

test "PublicExport and MarshalJSON" { // TestRecordPublicExportAndMarshalJSON
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const extra = [_]Field{
        .{ .text = .{ .name = "field1" } },
        .{ .file = .{ .name = "field2", .max_select = 1, .max_size = 1 } },
        .{ .select = .{ .name = "field3", .max_select = 2, .values = &.{ "test1", "test2", "test3" } } },
        .{ .text = .{ .name = "field4", .hidden = true } },
        .{ .text = .{ .name = "field5", .hidden = true } },
        .{ .json = .{ .name = "field6" } },
    };
    var base: Collection = try .init(a, testing.io, "base", "test_base", "");
    base.id = "_pbc_base_123";
    var auth: Collection = try .init(a, testing.io, "auth", "test_auth", "");
    auth.id = "_pbc_auth_123";
    for (extra) |f| {
        try base.fields.add(a, f);
        try auth.fields.add(a, f);
    }
    try base.buildShape(a);
    try auth.buildShape(a);

    var data: json.Object = .empty;
    const source = [_][2]Bytes{
        .{ "id", "test_id" },             .{ "field2", "field_2.png" },             .{ "field4", "field_4" },
        .{ "field5", "field_5" },         .{ "collectionId", "m_id" },              .{ "collectionName", "m_name" },
        .{ "unknown", "test_unknown" },   .{ "password", "test_passwordHash" },     .{ "emailVisibility", "test_invalid" },
        .{ "email", "test_email" },       .{ "tokenKey", "test_tokenKey" },         .{ "@pbInternalAbc", "test_custom_inter" },
        .{ "field1", "field_1\xc3" },
    };
    for (source) |pair| try data.put(a, pair[0], .{ .string = pair[1] });
    try data.put(a, "field3", .{ .array = &.{ .{ .string = "test1" }, .{ .string = "test2" } } });
    try data.put(a, "expand", try json.parse(a, "{\"test\":123}", .strict));
    try data.put(a, "verified", .{ .bool = true });

    const Case = struct { *const Collection, bool, bool, []const Bytes, []const Bytes, Bytes };
    const full = "{\"collectionId\":\"_pbc_base_123\",\"collectionName\":\"test_base\",\"expand\":{\"test\":123},\"field1\":\"field_1\u{fffd}\",\"field2\":\"field_2.png\",\"field3\":[\"test1\",\"test2\"],\"field6\":{\"a\":1,\"a\":2},\"id\":\"test_id\"}";
    const cases = [_]Case{
        .{ &base, false, false, &.{}, &.{}, full },
        .{ &base, true, false, &.{}, &.{}, full },
        .{ &base, true, true, &.{}, &.{}, "{\"collectionId\":\"_pbc_base_123\",\"collectionName\":\"test_base\",\"email\":\"test_email\",\"emailVisibility\":\"test_invalid\",\"expand\":{\"test\":123},\"field1\":\"field_1\u{fffd}\",\"field2\":\"field_2.png\",\"field3\":[\"test1\",\"test2\"],\"field6\":{\"a\":1,\"a\":2},\"id\":\"test_id\",\"password\":\"test_passwordHash\",\"tokenKey\":\"test_tokenKey\",\"unknown\":\"test_unknown\",\"verified\":true}" },
        .{ &base, false, true, &.{ "field3", "field1", "expand", "collectionId", "collectionName", "email", "tokenKey", "unknown" }, &.{ "field4", "@pbInternalAbc" }, "{\"emailVisibility\":\"test_invalid\",\"field2\":\"field_2.png\",\"field4\":\"field_4\",\"field6\":{\"a\":1,\"a\":2},\"id\":\"test_id\",\"password\":\"test_passwordHash\",\"verified\":true}" },
        .{ &base, false, true, &.{}, &.{ "field5", "@pbInternalAbc", "email", "tokenKey", "unknown" }, "{\"collectionId\":\"_pbc_base_123\",\"collectionName\":\"test_base\",\"email\":\"test_email\",\"emailVisibility\":\"test_invalid\",\"expand\":{\"test\":123},\"field1\":\"field_1\u{fffd}\",\"field2\":\"field_2.png\",\"field3\":[\"test1\",\"test2\"],\"field5\":\"field_5\",\"field6\":{\"a\":1,\"a\":2},\"id\":\"test_id\",\"password\":\"test_passwordHash\",\"tokenKey\":\"test_tokenKey\",\"unknown\":\"test_unknown\",\"verified\":true}" },
        .{ &auth, false, false, &.{}, &.{}, "{\"collectionId\":\"_pbc_auth_123\",\"collectionName\":\"test_auth\",\"emailVisibility\":false,\"expand\":{\"test\":123},\"field1\":\"field_1\u{fffd}\",\"field2\":\"field_2.png\",\"field3\":[\"test1\",\"test2\"],\"field6\":{\"a\":1,\"a\":2},\"id\":\"test_id\",\"verified\":true}" },
        .{ &auth, true, false, &.{}, &.{}, "{\"collectionId\":\"_pbc_auth_123\",\"collectionName\":\"test_auth\",\"email\":\"test_email\",\"emailVisibility\":false,\"expand\":{\"test\":123},\"field1\":\"field_1\u{fffd}\",\"field2\":\"field_2.png\",\"field3\":[\"test1\",\"test2\"],\"field6\":{\"a\":1,\"a\":2},\"id\":\"test_id\",\"verified\":true}" },
        .{ &auth, false, true, &.{}, &.{}, "{\"collectionId\":\"_pbc_auth_123\",\"collectionName\":\"test_auth\",\"emailVisibility\":false,\"expand\":{\"test\":123},\"field1\":\"field_1\u{fffd}\",\"field2\":\"field_2.png\",\"field3\":[\"test1\",\"test2\"],\"field6\":{\"a\":1,\"a\":2},\"id\":\"test_id\",\"unknown\":\"test_unknown\",\"verified\":true}" },
        .{ &auth, true, true, &.{ "field3", "field1", "expand", "collectionId", "collectionName", "email", "unknown" }, &.{ "field4", "@pbInternalAbc" }, "{\"emailVisibility\":false,\"field2\":\"field_2.png\",\"field4\":\"field_4\",\"field6\":{\"a\":1,\"a\":2},\"id\":\"test_id\",\"verified\":true}" },
        .{ &auth, false, true, &.{}, &.{ "field5", "@pbInternalAbc", "tokenKey", "unknown", "email" }, "{\"collectionId\":\"_pbc_auth_123\",\"collectionName\":\"test_auth\",\"emailVisibility\":false,\"expand\":{\"test\":123},\"field1\":\"field_1\u{fffd}\",\"field2\":\"field_2.png\",\"field3\":[\"test1\",\"test2\"],\"field5\":\"field_5\",\"field6\":{\"a\":1,\"a\":2},\"id\":\"test_id\",\"unknown\":\"test_unknown\",\"verified\":true}" },
    };
    for (cases) |s| {
        const r = try Record.init(a, testing.io, s[0]);
        try r.load(data);
        try r.set("field6", .{ .json = "{\"a\":1,\"a\":2}" });
        r.ignore_email_visibility = s[1];
        r.export_custom = s[2];
        try r.unhide(s[4]);
        try r.hide(s[3]);
        try testing.expectEqualStrings(s[5], try toJson(a, r));
    }
}

test "MergeExpand" { // TestRecordMergeExpand
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var collection: Collection = try .init(a, testing.io, "base", "test", "");
    collection.id = "_pbc_123";
    const make = struct {
        fn run(al: Allocator, c: *const Collection, id: Bytes) !*Record {
            const r = try Record.init(al, testing.io, c);
            r.id = id;
            return r;
        }
    }.run;
    const m = try make(a, &collection, "m");
    const first = try make(a, &collection, "a");
    const a2 = try make(a, &collection, "a2");
    const a3 = try make(a, &collection, "a3");
    try first.setExpand("a1", .{ .one = try make(a, &collection, "a1") });
    try first.setExpand("a23", .{ .many = &.{ a2, a3 } });
    try a3.setExpand("a31", .{ .one = try make(a, &collection, "a31") });
    try a3.setExpand("a32", .{ .many = &.{try make(a, &collection, "a32")} });
    const b = try make(a, &collection, "b");
    try b.setExpand("b1", .{ .one = try make(a, &collection, "b1") });
    try m.setExpand("a", .{ .one = first });
    try m.setExpand("b", .{ .one = b });
    try m.setExpand("c", .{ .many = &.{try make(a, &collection, "c")} });

    const a_new = try make(a, &collection, "a");
    const a3_new = try make(a, &collection, "a3");
    try a3_new.setExpand("a32", .{ .many = &.{try make(a, &collection, "a32New")} });
    try a3_new.setExpand("a33New", .{ .one = try make(a, &collection, "a33New") });
    try a_new.setExpand("a23", .{ .many = &.{ a2, a3_new } });
    var other: std.StringArrayHashMapUnmanaged(Record.Expanded) = .empty;
    try other.put(a, "a", .{ .one = a_new });
    try other.put(a, "b", .{ .many = &.{try make(a, &collection, "bNew")} });
    try other.put(a, "dNew", .{ .one = try make(a, &collection, "dNew") });
    try m.mergeExpand(other);

    const out = try toJson(a, m);
    const expected = "\"expand\":{\"a\":{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"expand\":{\"a1\":{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"a1\"},\"a23\":[{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"a2\"},{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"expand\":{\"a31\":{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"a31\"},\"a32\":[{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"a32\"},{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"a32New\"}],\"a33New\":{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"a33New\"}},\"id\":\"a3\"}]},\"id\":\"a\"},\"b\":[{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"expand\":{\"b1\":{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"b1\"}},\"id\":\"b\"},{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"bNew\"}],\"c\":[{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"c\"}],\"dNew\":{\"collectionId\":\"_pbc_123\",\"collectionName\":\"test\",\"id\":\"dNew\"}},\"id\":\"m\"}";
    try testing.expect(std.mem.endsWith(u8, out, expected));
}

test "original, fresh, clone, modifiers and DB export" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var collection: Collection = try .init(a, testing.io, "base", "test", "");
    try collection.fields.add(a, .{ .text = .{ .name = "mock" } });
    try collection.fields.add(a, .{ .number = .{ .name = "number" } });
    try collection.fields.add(a, .{ .select = .{ .name = "many", .max_select = 3 } });
    try collection.buildShape(a);
    const r = try Record.init(a, testing.io, &collection);
    r.id = "r1";
    try r.set("mock", .{ .text = "a" });
    try r.set("number", .{ .float = 2.1 });
    try r.set("many", .{ .text = "x" });
    try r.postScan();

    // TestRecordReplaceModifiers, with "mock:autogenerate" in place of the mock field of Go.
    var data: json.Object = .empty;
    try data.put(a, "mock:autogenerate", .{ .string = "modifier_set" });
    try data.put(a, "number+", .{ .integer = 3 });
    const result = try r.replaceModifiers(data);
    try testing.expectEqual(2, result.count());
    try testing.expectEqualStrings("modifier_set", result.get("mock").?.string);
    try testing.expectEqual(5.1, result.get("number").?.float);
    try testing.expectEqualStrings("a", r.get("mock").text);
    try testing.expectEqual(2.1, r.get("number").float);

    r.ignore_unchanged_fields = true;
    try r.set("+many", .{ .text = "y" });
    try r.set("extra", .{ .text = "kept" });
    try testing.expectEqual(2, (try r.getStringSlice("many")).len);
    try testing.expectEqualStrings("y", (try r.getStringSlice("many"))[0]);
    try testing.expectEqualStrings("x", r.originalValue("many").list[0]);
    const exported = try r.dbExport();
    try testing.expectEqual(2, exported.len);
    try testing.expectEqualStrings("id", exported[0].name);
    try testing.expectEqualStrings("[\"y\",\"x\"]", exported[1].term.value.text);

    const original = try r.original();
    try testing.expectEqual(1, (try original.getStringSlice("many")).len);
    try testing.expect(!original.isNew() and original.get("extra") == .null);
    const fresh = try r.fresh();
    try testing.expectEqual(2, (try fresh.getStringSlice("many")).len);
    try testing.expect(fresh.get("extra") == .null);
    const clone = try r.clone();
    try testing.expectEqualStrings("kept", clone.get("extra").text);
    try clone.set("mock", .{ .text = "changed" });
    try testing.expectEqualStrings("a", r.get("mock").text);
}

test "collections and their cache" {
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();

    const Case = struct { []const Bytes, usize };
    const cases = [_]Case{ // TestFindAllCollections
        .{ &.{}, 16 },                    .{ &.{""}, 16 },
        .{ &.{"unknown"}, 0 },            .{ &.{ "unknown", "auth" }, 4 },
        .{ &.{ "auth", "view" }, 7 },
    };
    for (cases) |s| try testing.expectEqual(s[1], (try collections.findAll(t.app, a, s[0])).len);

    const snapshot = try t.app.collections();
    defer snapshot.release();
    try testing.expectEqual(16, snapshot.all.len);
    try testing.expect(snapshot.find("missing") == null);
    const demo2 = snapshot.find("DeMo2").?;
    try testing.expectEqualStrings("sz5l5z67tg7gku0", demo2.id);
    try testing.expectEqual(demo2, snapshot.find("sz5l5z67tg7gku0").?);
    try testing.expectError(error.NoRows, collections.findByNameOrId(t.app, a, "missing"));
    try testing.expectEqualStrings("demo2", (try collections.findByNameOrId(t.app, a, "DEMO2")).name);

    const demo3 = snapshot.find("demo3").?; // TestFindCollectionReferences
    const references = try collections.findReferences(a, snapshot.all, demo3.id, &.{ demo3.id, "" });
    try testing.expectEqual(1, references.len);
    try testing.expectEqualStrings("demo4", references[0].collection.name);
    try testing.expectEqual(8, references[0].fields.len);

    // A reload does not take away what is held.
    try collections.reload(t.app);
    const next = try t.app.collections();
    defer next.release();
    try testing.expect(next != snapshot);
    try testing.expectEqualStrings("demo2", demo2.name);

    // Every collection writes its JSON and reads it again as the same.
    for (next.all) |c| {
        var out: std.Io.Writer.Allocating = .init(a);
        try c.writeJson(a, &out.writer);
        var copy: Collection = .{};
        try copy.fromJson(a, testing.io, try json.parse(a, out.written(), .strict));
        var again: std.Io.Writer.Allocating = .init(a);
        try copy.writeJson(a, &again.writer);
        try testing.expectEqualStrings(out.written(), again.written());
    }
}

test "record queries" {
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const snapshot = try t.app.collections();
    defer snapshot.release();
    const demo2 = snapshot.find("demo2").?;
    const first = "0yxhwia2amd8gec";
    const second = "llvuca81nly1qls";

    const record = try record_query.findRecordById(t.app, a, demo2, second);
    try testing.expectEqualStrings(second, record.id);
    try testing.expect(!record.isNew());
    try testing.expectError(error.NoRows, record_query.findRecordById(t.app, a, demo2, "missing"));

    const Ids = struct { []const Bytes, usize }; // TestFindRecordsByIds
    for ([_]Ids{ .{ &.{}, 0 }, .{ &.{""}, 0 }, .{ &.{"missing"}, 0 }, .{ &.{first}, 1 }, .{ &.{ first, second }, 2 } }) |s| {
        try testing.expectEqual(s[1], (try record_query.findRecordsByIds(t.app, a, demo2, s[0])).len);
    }

    // TestFindAllRecords, TestCountRecords
    try testing.expectEqual(3, (try record_query.findAllRecords(t.app, a, demo2, &.{})).len);
    const by_id: expression.Expression = .{ .hash = &.{expression.field("id", "123")} };
    try testing.expectEqual(0, (try record_query.findAllRecords(t.app, a, demo2, &.{by_id})).len);
    const like: expression.Expression = .{ .like = .{ .column = "title", .values = &.{"test"} } };
    const missing: expression.Expression = .{ .like = .{ .column = "title", .values = &.{"missing"} } };
    const active: expression.Expression = .{ .hash = &.{expression.field("active", true)} };
    try testing.expectEqual(2, (try record_query.findAllRecords(t.app, a, demo2, &.{ like, active })).len);
    try testing.expectEqual(3, try record_query.countRecords(t.app, a, demo2, &.{}));
    try testing.expectEqual(0, try record_query.countRecords(t.app, a, demo2, &.{ missing, active }));
    try testing.expectEqual(2, try record_query.countRecords(t.app, a, demo2, &.{ like, active }));

    // TestFindFirstRecordByData
    for ([_]Bytes{ "", "invalid_or_missing" }) |key| {
        try testing.expectError(error.UnknownField, record_query.findFirstRecordByData(t.app, a, demo2, key, .{ .text = second }));
    }
    try testing.expectError(error.NoRows, record_query.findFirstRecordByData(t.app, a, demo2, "id", .{ .text = "invalid" }));
    const found = try record_query.findFirstRecordByData(t.app, a, demo2, "title", .{ .text = "test3" });
    try testing.expectEqualStrings(first, found.id);

    // Every record of every collection is read and written.
    for (snapshot.all) |c| {
        if (c.isView()) continue;
        for (try record_query.findAllRecords(t.app, a, c, &.{})) |r| {
            const out = try toJson(a, r);
            _ = try json.parse(a, out, .{});
        }
    }

    // The transaction is what reads see inside it, and it is rolled back on an error.
    const Run = struct {
        collection: *const Collection,
        arena: Allocator,

        fn run(s: @This(), tx: @import("App.zig")) anyerror!void {
            try tx.exec("DELETE FROM `demo2`", &.{}, null);
            try testing.expectEqual(0, try record_query.countRecords(tx, s.arena, s.collection, &.{}));
            return error.Stop;
        }
    };
    try testing.expectError(error.Stop, t.app.runInTransaction(Run{ .collection = demo2, .arena = a }, Run.run));
    try testing.expectError(error.Stop, t.app.auxRunInTransaction({}, struct {
        fn run(_: void, tx: @import("App.zig")) anyerror!void {
            var lease = try tx.auxReader();
            defer lease.release();
            return error.Stop;
        }
    }.run));
    try testing.expectEqual(3, try record_query.countRecords(t.app, a, demo2, &.{}));
}

test "new record, set, get, load and custom data" { // TestNewRecord, SetGet, Load, CustomData
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var base: Collection = try .init(a, testing.io, "base", "test", "");
    try base.fields.add(a, .{ .bool = .{ .name = "status" } });
    const empty = try Record.init(a, testing.io, &base);
    try testing.expectEqualStrings("{\"collectionId\":\"pbc_4285667772\",\"collectionName\":\"test\",\"id\":\"\",\"status\":false}", try toJson(a, empty));

    try base.fields.add(a, .{ .text = .{ .name = "text1" } });
    try base.fields.add(a, .{ .text = .{ .name = "text2" } });
    const r = try Record.init(a, testing.io, &base);
    var data: json.Object = .empty;
    try data.put(a, "text1", .{ .integer = 123 });
    try data.put(a, "custom", .{ .integer = 456 });
    try r.load(data);
    try r.setRaw("text2", .{ .integer = 456 });
    try testing.expectEqualStrings("123", r.getRaw("text1").text);
    try testing.expectEqual(456, r.get("text2").integer);
    try testing.expectEqual(456, r.get("custom").toInt());

    var auth: Collection = try .init(a, testing.io, "auth", "test", "");
    try auth.fields.add(a, .{ .text = .{ .name = "field1" } });
    const m = try Record.init(a, testing.io, &auth);
    m.id = "test_id";
    for ([_][2]Bytes{ .{ "email", "test@example.com" }, .{ "password", "123" }, .{ "tokenKey", "789" }, .{ "field1", "1" }, .{ "unknown", "789" }, .{ "@pbInternalX", "1" } }) |pair| {
        try m.set(pair[0], .{ .text = pair[1] });
    }
    const custom = try m.customData();
    try testing.expectEqual(1, custom.count());
    try testing.expectEqualStrings("789", custom.get("unknown").?.text);
    try testing.expectEqualStrings("123", m.get("password").text);
    try testing.expect(std.mem.startsWith(u8, m.get("password:hash").text, "$2"));
}

test "DB export" { // TestRecordDBExport
    var t: TestApp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const extra = [_]Field{
        .{ .text = .{ .name = "field1" } },
        .{ .file = .{ .name = "field2", .max_select = 1, .max_size = 1 } },
        .{ .select = .{ .name = "field3", .max_select = 2, .values = &.{ "test1", "test2", "test3" } } },
        .{ .relation = .{ .name = "field4", .max_select = 2 } },
    };
    const data = (try json.parse(a,
        \\{"id":"test_id","field1":"test","field2":"test.png","field3":["test1","test2"],"field4":["test11","test12","test11"],
        \\"unknown":"test_unknown","password":"test_passwordHash","username":"test_username","emailVisibility":true,
        \\"email":"test_email","verified":"invalid","tokenKey":"test_tokenKey"}
    , .strict)).object;
    const base_columns = [_][2]Bytes{ .{ "field1", "test" }, .{ "field2", "test.png" }, .{ "field3", "[\"test1\",\"test2\"]" }, .{ "field4", "[\"test11\",\"test12\"]" }, .{ "id", "test_id" } };
    const auth_columns = base_columns ++ [_][2]Bytes{ .{ "email", "test_email" }, .{ "emailVisibility", "true" }, .{ "password", "$2" }, .{ "tokenKey", "test_tokenKey" }, .{ "verified", "false" } };
    for ([_]struct { Bytes, []const [2]Bytes }{ .{ "base", &base_columns }, .{ "auth", &auth_columns } }) |s| {
        var collection: Collection = try .init(a, testing.io, s[0], "test_collection", "");
        for (extra) |f| try collection.fields.add(a, f);
        const r = try Record.init(a, testing.io, &collection);
        try r.load(data);
        const exported = try r.dbExport();
        try testing.expectEqual(s[1].len, exported.len);
        for (s[1]) |column| {
            const found = for (exported) |item| {
                if (std.mem.eql(u8, item.name, column[0])) break item.term.value;
            } else return error.MissingColumn;
            const text: Bytes = switch (found) {
                .text => |x| x,
                .boolean => |x| if (x) "true" else "false",
                .integer => |x| if (x != 0) "true" else "false",
                else => "?",
            };
            if (std.mem.eql(u8, column[0], "password")) {
                try testing.expect(std.mem.startsWith(u8, text, column[1]));
            } else try testing.expectEqualStrings(column[1], text);
        }
    }
}

test "a record written with some members equals the picked whole" {
    const picker = @import("../tools/picker.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var collection: Collection = try .init(a, testing.io, "base", "test_base", "");
    const data = try json.parse(a,
        \\{"text":"a <b> \"q\" é","num":1e21,"small":1.50,"obj":{"z":1.0,"a":[1,2.50,{"y":null,"b":"<"}]},"list":["b","a"],"yes":true,"none":null}
    , .{});
    const r = try Record.init(a, testing.io, &collection);
    try r.load(data.object);
    try r.setRaw("raw", .{ .json = "{\"z\": 1.0, \"a\": \"\\u003c\"}" });
    try r.setRaw("point", .{ .geo = .{ .lon = 1.5, .lat = 2 } });
    r.export_custom = true;
    const other = try Record.init(a, testing.io, &collection);
    try other.setRaw("raw", .{ .json = "{\"z\": 1.0, \"a\": 2}" });
    other.export_custom = true;
    try r.setExpand("rel", .{ .one = other });

    const whole = try json.parse(a, try toJson(a, r), .{});
    for ([_]Bytes{ "*", "id,text", " num , small,obj", "raw,point,missing", "expand,collectionName", "missing", "list,yes,none,*" }) |names| {
        var expected: std.Io.Writer.Allocating = .init(a);
        try (try picker.pick(a, whole, names, false)).write(a, &expected.writer);
        var out: std.Io.Writer.Allocating = .init(a);
        try r.writePicked(&out.writer, (try picker.plainNames(a, names)).?);
        try testing.expectEqualStrings(expected.written(), out.written());
    }
    for ([_]Bytes{ "", " , ", "expand.rel.id", "text:excerpt(3)", "a(b)", "'id'" }) |names| {
        try testing.expect(try picker.plainNames(a, names) == null);
    }
}
