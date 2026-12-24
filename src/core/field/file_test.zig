// Ported from: core/field_file_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const Env = @import("tests.zig").Env;
// Not yet: TestFileFieldIntercept, TestFileFieldInterceptTx and TestFileFieldCreateRecordWithManyFileFields, which
// need the saving of files.
const file = @import("file.zig");
const value_module = @import("../value.zig");
const Value = value_module.Value;
const FileItem = value_module.FileItem;
const Upload = @import("../../tools/filesystem/file.zig");
const record_query = @import("../record_query.zig");
const Bytes = []const u8;

fn upload(env: *Env, content: Bytes, name: Bytes) !*Upload {
    return Upload.fromBytes(env.arena(), testing.io, content, name);
}

test "file field: column type, multiple and max body size" {
    const columns = [_]struct { i64, Bytes, bool }{
        .{ 0, "TEXT DEFAULT '' NOT NULL", false },
        .{ 1, "TEXT DEFAULT '' NOT NULL", false },
        .{ 2, "JSON DEFAULT '[]' NOT NULL", true },
    };
    for (columns) |s| {
        const f: Field = .{ .file = .{ .max_select = s[0] } };
        try testing.expectEqualStrings(s[1], f.columnType());
        try testing.expectEqual(s[2], f.isMultiple());
    }
    const mb5 = file.default_max_size;
    const sizes = [_][3]i64{ .{ 0, 0, mb5 }, .{ 2, 0, 2 * mb5 }, .{ 0, 10, 10 }, .{ 1, 10, 10 }, .{ 2, 10, 20 } };
    for (sizes) |s| try testing.expectEqual(s[2], (fields.File{ .max_select = s[0], .max_size = s[1] }).maxBodySize());
}

test "file field: prepare and driver values" {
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
        const f: Field = .{ .file = .{ .max_select = s[1] } };
        try env.expectJson(s[2], try f.prepareValue(a, s[0]));
        const driver = try f.driverValue(a, s[0]);
        try testing.expectEqual(f.isMultiple(), driver == .list);
        try testing.expectEqual(!f.isMultiple(), driver == .text);
        try env.expectJson(s[2], driver);
    }

    // Go's cases with *filesystem.File.
    const f1 = try upload(&env, "test", "test1.txt");
    const object = try a.print("{{\"name\":\"{s}\",\"originalName\":\"test1.txt\",\"size\":4}}", .{f1.name});
    const name = try a.print("\"{s}\"", .{f1.name});
    const raws = [_]Value{ .{ .file = f1 }, .{ .files = &.{.{ .file = f1 }} }, .{ .files = &.{ .{ .name = "" }, .{ .file = f1 } } } };
    for (raws) |raw| for ([_]i64{ 1, 2 }) |max_select| {
        const f: Field = .{ .file = .{ .max_select = max_select } };
        const prepared = try f.prepareValue(a, raw);
        try env.expectJson(if (max_select > 1) try a.print("[{s}]", .{object}) else object, prepared);
        try env.expectJson(if (max_select > 1) try a.print("[{s}]", .{name}) else name, try f.driverValue(a, prepared));
    };
    const multiple: Field = .{ .file = .{ .max_select = 2 } };
    const mixed: Value = .{ .files = &.{ .{ .name = "a" }, .{ .file = f1 } } };
    try env.expectJson(try a.print("[\"a\",{s}]", .{name}), try multiple.driverValue(a, try multiple.prepareValue(a, mixed)));
}

test "file field: validate values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const f1 = try upload(&env, "test", "test1.txt");
    const f2 = try upload(&env, "test", "test2.txt");
    const f3 = try upload(&env, "test_abc", "test3.txt");
    const zeros = try a.alloc(u8, @intCast(file.default_max_size + 1));
    @memset(zeros, 0);
    const f4 = try upload(&env, zeros, "test4.txt");
    const f5 = try upload(&env, zeros[1..], "test5.txt");

    const Case = struct { fields.File, []const *Upload, bool };
    const cases = [_]Case{
        .{ .{ .max_size = 9999, .max_select = 1 }, &.{f1}, false },
        .{ .{ .max_size = 9999, .max_select = 1 }, &.{ f1, f2 }, true },
        .{ .{ .max_size = 9999, .max_select = 2 }, &.{ f1, f2 }, false },
        .{ .{}, &.{f4}, true },
        .{ .{}, &.{f5}, false },
        .{ .{ .max_size = 4, .max_select = 3 }, &.{ f1, f2, f3 }, true },
        .{ .{ .max_size = 8, .max_select = 3 }, &.{ f1, f2, f3 }, false },
    };
    for (cases) |s| {
        var f = s[0];
        f.name = "test";
        const r = try env.record();
        const items = try a.alloc(FileItem, s[1].len);
        for (items, s[1]) |*to, item| to.* = .{ .file = item };
        try r.setRaw("test", .{ .files = items });
        try env.expectRecord(.{ .file = f }, r, s[2]);
    }
    const optional: Field = .{ .file = .{ .name = "test", .max_size = 9999, .max_select = 1 } };
    var required = optional;
    required.file.required = true;
    try env.expectValue(optional, "test", .{ .text = "" }, false);
    try env.expectValue(required, "test", .{ .text = "" }, true);
    // A new plain name: new files must be uploads.
    try env.expectValue(optional, "test", .{ .text = "a" }, true);

    // "non-matching MimeType" and "matching MimeType".
    for ([_]struct { []const Bytes, bool }{ .{ &.{ "a", "b" }, true }, .{ &.{ "text/plain", "b" }, false } }) |s| {
        const f: fields.File = .{ .name = "test", .max_size = 999, .max_select = 3, .mime_types = s[0] };
        const r = try env.record();
        try r.setRaw("test", .{ .files = &.{ .{ .file = f1 }, .{ .file = f2 } } });
        try env.expectRecord(.{ .file = f }, r, s[1]);
    }

    // Stored files of demo1's record, which has 5 of them.
    const demo1 = try env.t.collection("demo1");
    const stored = [_]struct { fields.File, []const FileItem, bool }{
        .{ .{ .max_size = 999, .max_select = 2 }, &.{}, true },
        .{ .{ .max_size = 1, .max_select = 5, .mime_types = &.{ "a", "b" } }, &.{}, false },
        .{ .{ .max_size = 999, .max_select = 6 }, &.{ .{ .file = f1 }, .{ .file = f2 } }, true },
        .{ .{ .max_size = 999, .max_select = 7 }, &.{ .{ .file = f1 }, .{ .file = f2 } }, false },
        .{ .{ .max_size = 999, .max_select = 99 }, &.{.{ .name = "test123.png" }}, true },
    };
    for (stored) |s| {
        const r = try record_query.findRecordById(env.t.app, a, demo1, "84nmscqy84lsi1t");
        if (s[1].len > 0) try r.set("file_many+", .{ .files = s[1] });
        var f = s[0];
        f.name = "file_many";
        try env.expectRecord(.{ .file = f }, r, s[2]);
    }
}

test "file field: settings" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const Case = struct { fields.File, []const Bytes };
    const cases = [_]Case{
        .{ .{}, &.{} },
        .{ .{ .max_select = 1, .thumbs = &.{ "100x200", "0x0" } }, &.{"thumbs"} },
        .{ .{ .max_size = 1, .max_select = 1, .thumbs = &.{ "100x200", "0x0t" } }, &.{"thumbs"} },
        .{ .{ .max_size = 1, .max_select = 1, .thumbs = &.{ "100x200", "0x0b" } }, &.{"thumbs"} },
        .{ .{ .max_size = 1, .max_select = 1, .thumbs = &.{ "100x200", "0x0f" } }, &.{"thumbs"} },
        .{ .{ .max_size = 1, .max_select = 1, .thumbs = &.{ "100x200", "100x" } }, &.{"thumbs"} },
        .{ .{ .max_size = 1, .max_select = 1, .thumbs = &.{ "100x200", "100x40", "100x200" } }, &.{} },
        .{ .{ .max_size = 1 << 53 }, &.{"maxSize"} },
        .{ .{ .max_size = -1 }, &.{"maxSize"} },
        .{ .{ .max_select = 1 << 53 }, &.{"maxSelect"} },
        .{ .{ .max_select = -1 }, &.{"maxSelect"} },
    };
    for (cases) |s| {
        var f = s[0];
        f.id = "test";
        f.name = "test";
        try env.expectKeys(&.{ .file = f }, &env.collection, s[1]);
    }
}

test "file field: getters" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const f1 = try upload(&env, "test", "f1");
    f1.name = "f1";
    const f2 = try upload(&env, "test", "f2");
    f2.name = "f2";
    const demo3 = try env.t.collection("demo3");
    const r = try record_query.findRecordById(env.t.app, a, demo3, "lcl9d87w22ml6jy");
    try r.set("files+", .{ .files = &.{ .{ .file = f1 }, .{ .file = f2 } } });
    try r.set("files-", .{ .text = "test_FLurQTgrY8.txt" });
    const objects = "{\"name\":\"f1\",\"originalName\":\"f1\",\"size\":4},{\"name\":\"f2\",\"originalName\":\"f2\",\"size\":4}";
    try env.expectJson("[\"300_UhLKX91HVb.png\"," ++ objects ++ "]", r.get("files"));
    try env.expectJson("[" ++ objects ++ "]", r.get("files:unsaved"));
    try env.expectJson("[" ++ objects ++ "]", r.get("files:uploaded"));
    try testing.expectEqual(.null, std.meta.activeTag(r.get("files:other")));
    // `original` has the stored names, `fresh` and a clone keep the files.
    try testing.expectEqual(0, (try (try r.original()).unsavedFiles("files")).len);
    try testing.expectEqual(2, (try (try r.fresh()).unsavedFiles("files")).len);
    const copy = try r.clone();
    try copy.set("files+", .{ .file = try upload(&env, "test", "f3") });
    try testing.expectEqual(3, (try copy.unsavedFiles("files")).len);
    try testing.expectEqual(2, (try r.unsavedFiles("files")).len);
}

test "file field: setters" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const Case = struct { Bytes, Value, i64, ?Bytes };
    const cases = [_]Case{
        .{ "example", .{ .text = "b" }, 1, null },
        .{ "test", .{ .text = "b" }, 1, "\"b\"" },
        .{ "test", .{ .list = &.{ "a", "b", "b" } }, 2, "[\"a\",\"b\"]" },
        .{ "test+", .{ .text = "b" }, 1, "\"b\"" },
        .{ "test+", .{ .list = &.{"a"} }, 2, "[\"c\",\"d\",\"a\"]" },
        .{ "+test", .{ .text = "b" }, 1, "\"d\"" },
        .{ "+test", .{ .list = &.{"a"} }, 2, "[\"a\",\"c\",\"d\"]" },
        .{ "test-", .{ .text = "d" }, 1, "\"c\"" },
        .{ "test-", .{ .list = &.{ "unknown", "c" } }, 2, "[\"d\"]" },
    };
    for (cases) |s| try env.expectSetter(.{ .file = .{ .name = "test", .max_select = s[2] } }, s[0], s[1], s[3]);
}
