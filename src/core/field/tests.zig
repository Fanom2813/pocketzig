//! What the tests of the field types share, and core/field_test.go. The tests of each type are in <type>_test.zig.
// Ported from: core/field_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const json = @import("../../tools/json.zig");
const validation = @import("../../tools/validation/validation.zig");
const Value = @import("../value.zig").Value;
const Collection = @import("../Collection.zig");
const Record = @import("../Record.zig");
const TestApp = @import("../test_app.zig").TestApp;
const Bytes = []const u8;

pub const Env = struct {
    t: TestApp,
    collection: Collection = undefined,

    pub fn init(env: *Env) !void {
        env.t = try .init();
        env.collection = try .init(env.arena(), testing.io, "base", "test_collection", "");
    }

    pub fn deinit(env: *Env) void {
        env.t.deinit();
    }

    pub fn arena(env: *Env) std.mem.Allocator {
        return env.t.arena.allocator();
    }

    pub fn record(env: *Env) !*Record {
        return Record.init(env.arena(), testing.io, &env.collection);
    }

    pub fn expectRecord(env: *Env, field: Field, r: *Record, expect_error: bool) !void {
        const failure = try field.validateValue(env.t.app, r);
        testing.expectEqual(expect_error, failure != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ field.name(), if (failure) |issue| try issue.render(env.arena()) else "no error" });
            return err;
        };
    }

    pub fn expectValue(env: *Env, field: Field, name: Bytes, raw: Value, expect_error: bool) !void {
        const r = try env.record();
        try r.setRaw(name, raw);
        try env.expectRecord(field, r, expect_error);
    }

    pub fn settings(env: *Env, field: *const Field, collection: *const Collection) !validation.Errors {
        return field.validateSettings(env.arena(), env.t.app, collection);
    }

    pub fn expectKeys(env: *Env, field: *const Field, collection: *const Collection, keys: []const Bytes) !void {
        const errors = try env.settings(field, collection);
        errdefer std.debug.print("{s}\n", .{errors.render(env.arena()) catch ""});
        try testing.expectEqual(keys.len, errors.entries.items.len);
        for (keys) |key| try testing.expect(has(errors, key));
    }

    /// The value as Go's json.Marshal writes it.
    pub fn expectJson(env: *Env, expected: Bytes, value: Value) !void {
        var out: std.Io.Writer.Allocating = .init(env.arena());
        try value.write(env.arena(), &out.writer);
        try testing.expectEqualStrings(expected, out.written());
    }

    /// The FindSetter scenarios of the multiple types: the field starts with ["c","d"]. Null: no setter.
    pub fn expectSetter(env: *Env, field: Field, key: Bytes, value: Value, expected: ?Bytes) !void {
        const collection = try env.arena().create(Collection);
        collection.* = try .init(env.arena(), testing.io, "base", "test_collection", "");
        try collection.fields.add(env.arena(), field);
        const modifier = field.matchSetter(key);
        try testing.expectEqual(expected != null, modifier != null);
        if (expected == null) return;
        const r = try Record.init(env.arena(), testing.io, collection);
        try r.setRaw(field.name(), .{ .list = &.{ "c", "d" } });
        try field.set(r, modifier.?, value);
        try env.expectJson(expected.?, r.get(field.name()));
    }
};

pub fn has(errors: validation.Errors, key: Bytes) bool {
    for (errors.entries.items) |entry| if (std.mem.eql(u8, entry.name, key)) return true;
    return false;
}

test "field base methods and column types" {
    for (std.enums.values(fields.Type)) |t| {
        var f = Field.init(t);
        try testing.expectEqualStrings(t.name(), std.meta.activeTag(f).name());
        for ([_][2]Bytes{ .{ "new_id", "new_name" }, .{ "", "" } }) |v| {
            f.setId(v[0]);
            try testing.expectEqualStrings(v[0], f.id());
            f.setName(v[1]);
            try testing.expectEqualStrings(v[1], f.name());
        }
        for ([_]bool{ false, true }) |v| {
            f.setSystem(v);
            try testing.expectEqual(v, f.system());
            f.setHidden(v);
            try testing.expectEqual(v, f.hidden());
        }
    }
    const columns = [_]struct { fields.Type, Bytes }{
        .{ .email, "TEXT DEFAULT '' NOT NULL" },
        .{ .url, "TEXT DEFAULT '' NOT NULL" },
        .{ .editor, "TEXT DEFAULT '' NOT NULL" },
        .{ .password, "TEXT DEFAULT '' NOT NULL" },
        .{ .geo_point, "JSON DEFAULT '{\"lon\":0,\"lat\":0}' NOT NULL" },
        .{ .text, "TEXT DEFAULT '' NOT NULL" },
        .{ .number, "NUMERIC DEFAULT 0 NOT NULL" },
        .{ .bool, "BOOLEAN DEFAULT FALSE NOT NULL" },
        .{ .date, "TEXT DEFAULT '' NOT NULL" },
        .{ .autodate, "TEXT DEFAULT '' NOT NULL" },
        .{ .json, "JSON DEFAULT NULL" },
    };
    for (columns) |c| try testing.expectEqualStrings(c[1], Field.init(c[0]).columnType());
}

test "default id, name and help validation" {
    var env: Env = undefined;
    try env.init();
    defer env.t.deinit();
    const a = env.t.arena.allocator();
    const hundred: [101]u8 = @splat('a');
    for (std.enums.values(fields.Type)) |t| {
        var f = Field.init(t);
        for ([_]struct { Bytes, bool }{ .{ "", true }, .{ &hundred, true }, .{ hundred[0..100], false } }) |s| {
            f.setId(s[0]);
            try testing.expectEqual(s[1], has(try env.settings(&f, &env.collection), "id"));
        }
        const names = [_]struct { Bytes, bool }{
            .{ "", true },               .{ &hundred, true },    .{ hundred[0..100], false },
            .{ "test(", true },          .{ "test_123", false }, .{ "a_via_b", true },
            .{ "null", true },           .{ "false", true },     .{ "true", true },
            .{ "_rowid_", true },        .{ "expand", true },    .{ "collectionId", true },
            .{ "collectionName", true },
        };
        for (names) |s| {
            f.setName(s[0]);
            try testing.expectEqual(s[1], has(try env.settings(&f, &env.collection), "name"));
        }
        if (t == .autodate) continue;
        const helps = [_]struct { usize, bool }{ .{ 0, false }, .{ 3, false }, .{ 300, false }, .{ 301, true } };
        for (helps) |s| {
            const help = try a.alloc(u8, s[0]);
            @memset(help, 'a');
            const source = try a.print("{{\"type\":\"{s}\",\"help\":\"{s}\"}}", .{ t.name(), help });
            const parsed = try Field.fromJson(a, try json.parse(a, source, .strict));
            try testing.expectEqual(s[1], has(try env.settings(&parsed, &env.collection), "help"));
        }
    }
}

test {
    _ = @import("text_test.zig");
    _ = @import("number_test.zig");
    _ = @import("bool_test.zig");
    _ = @import("email_test.zig");
    _ = @import("url_test.zig");
    _ = @import("editor_test.zig");
    _ = @import("date_test.zig");
    _ = @import("autodate_test.zig");
    _ = @import("select_test.zig");
    _ = @import("json_test.zig");
    _ = @import("password_test.zig");
    _ = @import("relation_test.zig");
    _ = @import("file_test.zig");
    _ = @import("geo_point_test.zig");
}
