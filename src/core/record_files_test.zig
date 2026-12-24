// Ported from: core/field_file_test.go (TestFileFieldIntercept, TestFileFieldInterceptTx and
// TestFileFieldCreateRecordWithManyFileFields; the other tests are in field/file_test.zig)
const std = @import("std");
const testing = std.testing;
const record_files = @import("record_files.zig");
const db = @import("db.zig");
const events = @import("events.zig");
const App = @import("App.zig");
const Record = @import("Record.zig");
const Collection = @import("Collection.zig");
const TestApp = @import("test_app.zig").TestApp;
const Upload = @import("../tools/filesystem/file.zig");
const Fake = @import("../tools/filesystem/s3/Fake.zig");
const Snapshot = @import("settings_model.zig").Snapshot;
const Bytes = []const u8;

const Env = struct {
    t: TestApp,
    demo1: *const Collection,
    uploads: [4]*Upload,

    fn init(env: *Env) !void {
        env.t = try .init();
        errdefer env.t.deinit();
        try record_files.bind(env.t.app.hooks());
        const a = env.t.arena.allocator();
        env.demo1 = try env.t.collection("demo1");
        for (&env.uploads, [_]Bytes{ "new1.txt", "new2.txt", "new3.txt", "new4.txt" }) |*to, name| to.* = try .fromBytes(a, testing.io, "test", name);
    }

    fn arena(env: *Env) std.mem.Allocator {
        return env.t.arena.allocator();
    }

    fn save(env: *Env, app: App, record: *Record) !void {
        var failure: events.Failure = .{};
        try db.save(app, env.arena(), .{ .record = record }, &failure);
    }

    /// A save that fails because "text" is required.
    fn expectInvalid(env: *Env, app: App, record: *Record) !void {
        var failure: events.Failure = .{};
        try testing.expectError(error.Validation, db.save(app, env.arena(), .{ .record = record }, &failure));
        try testing.expectEqual(1, failure.errors.entries.items.len);
        try testing.expectEqualStrings("text", failure.errors.entries.items[0].name);
    }

    /// checkRecordFiles.
    fn expectFiles(env: *Env, app: App, record: *Record, expected: []const *Upload) !void {
        const a = env.arena();
        var storage = try record_files.newFilesystem(app, a);
        defer storage.close();
        const base = try record_files.basePath(a, record);
        var count: usize = 0;
        const found = try storage.list(a, try std.mem.concat(a, u8, &.{ base, "/" }));
        for (found) |entry| {
            if (std.mem.find(u8, entry.key, "/thumbs_") == null) count += 1;
        }
        try testing.expectEqual(expected.len, count);
        next: for (expected) |file| {
            const want = try std.mem.concat(a, u8, &.{ base, "/", file.name });
            for (found) |entry| if (std.mem.eql(u8, entry.key, want)) continue :next;
            return error.MissingFile;
        }
    }

    fn expectValue(env: *Env, record: *Record, expected: []const *Upload) !void {
        const got = try record.getRaw("file_many").toStringSlice(env.arena());
        try testing.expectEqual(.list, std.meta.activeTag(record.getRaw("file_many")));
        try testing.expectEqual(expected.len, got.len);
        for (got, expected) |name, file| try testing.expectEqualStrings(file.name, name);
    }

    /// demo1 with a required "text", in the arena.
    fn requireText(env: *Env) !void {
        const c = try @import("collections.zig").findByNameOrId(env.t.app, env.arena(), "demo1");
        c.fields.getByName("text").?.text.required = true;
        env.demo1 = c;
    }
};

test "file field: intercept" { // TestFileFieldIntercept
    var env: Env = undefined;
    try env.init();
    defer env.t.deinit();
    try env.requireText();
    const app = env.t.app;
    const f = env.uploads;
    const record = try Record.init(env.arena(), testing.io, env.demo1);

    // 1. create with a validation error
    try record.set("file_many", .{ .files = &.{ .{ .file = f[0] }, .{ .file = f[1] } } });
    try env.expectInvalid(app, record);
    try testing.expectEqual(2, (try record.unsavedFiles("file_many")).len);

    // 2. fixed
    try record.set("text", .{ .text = "abc" });
    try env.save(app, record);
    try env.expectValue(record, &.{ f[0], f[1] });
    try env.expectFiles(app, record, &.{ f[0], f[1] });

    // 3. update with a validation error
    try record.set("text", .{ .text = "" });
    try record.set("file_many+", .{ .file = f[2] });
    try record.set("file_many-", .{ .text = f[1].name });
    try env.expectInvalid(app, record);
    const raw = record.getRaw("file_many").files;
    try testing.expectEqual(2, raw.len);
    try testing.expectEqualStrings(f[0].name, raw[0].name);
    try testing.expectEqual(f[2], raw[1].file);
    try env.expectFiles(app, record, &.{ f[0], f[1] });

    // 4. fixed
    try record.set("text", .{ .text = "abc2" });
    try env.save(app, record);
    try env.expectValue(record, &.{ f[0], f[2] });
    try env.expectFiles(app, record, &.{ f[0], f[2] });

    // 5. a second update
    try record.set("file_many-", .{ .text = f[0].name });
    try record.set("file_many+", .{ .file = f[3] });
    try env.save(app, record);
    try env.expectValue(record, &.{ f[2], f[3] });
    try env.expectFiles(app, record, &.{ f[2], f[3] });

    // Deleting the record takes its files.
    var failure: events.Failure = .{};
    try db.delete(app, env.arena(), .{ .record = record }, &failure);
    try env.expectFiles(app, record, &.{});
}

test "file field: intercept in a transaction" { // TestFileFieldInterceptTx
    var env: Env = undefined;
    try env.init();
    defer env.t.deinit();
    try env.requireText();
    const Run = struct {
        env: *Env,
        succeed: bool,
        record: *?*Record,

        fn run(c: @This(), tx: App) anyerror!void {
            const env_ = c.env;
            const f = env_.uploads;
            const record = try Record.init(env_.arena(), testing.io, env_.demo1);
            c.record.* = record;
            try record.set("file_many", .{ .files = &.{ .{ .file = f[0] }, .{ .file = f[1] } } });
            try env_.expectInvalid(tx, record);
            try env_.expectFiles(tx, record, &.{});

            try record.set("text", .{ .text = "abc" });
            try env_.save(tx, record);
            try env_.expectFiles(tx, record, &.{ f[0], f[1] });

            try record.set("text", .{ .text = "" });
            try record.set("file_many+", .{ .file = f[2] });
            try record.set("file_many-", .{ .text = f[1].name });
            try env_.expectInvalid(tx, record);
            try testing.expectEqual(f[2], record.getRaw("file_many").files[1].file);
            try env_.expectFiles(tx, record, &.{ f[0], f[1] });

            try record.set("text", .{ .text = "abc2" });
            try env_.save(tx, record);
            try env_.expectValue(record, &.{ f[0], f[2] });
            try env_.expectFiles(tx, record, &.{ f[0], f[2], f[1] });

            try record.set("file_many-", .{ .text = f[0].name });
            try record.set("file_many+", .{ .file = f[3] });
            try env_.save(tx, record);
            try env_.expectValue(record, &.{ f[2], f[3] });
            try env_.expectFiles(tx, record, &.{ f[2], f[3], f[0], f[1] });

            if (!c.succeed) return error.TxError;
        }
    };
    var record: ?*Record = null;
    const app = env.t.app;
    try testing.expectError(error.TxError, app.runInTransaction(Run{ .env = &env, .succeed = false, .record = &record }, Run.run));
    try env.expectFiles(app, record.?, &.{});
    try app.runInTransaction(Run{ .env = &env, .succeed = true, .record = &record }, Run.run);
    try env.expectFiles(app, record.?, &.{ env.uploads[2], env.uploads[3] });
}

test "file field: a new record with many file fields" { // TestFileFieldCreateRecordWithManyFileFields
    var env: Env = undefined;
    try env.init();
    defer env.t.deinit();
    const f = env.uploads;
    const record = try Record.init(env.arena(), testing.io, env.demo1);
    try record.set("file_one", .{ .file = f[0] });
    try record.set("file_many", .{ .files = &.{ .{ .file = f[1] }, .{ .file = f[2] } } });
    try env.save(env.t.app, record);
    try env.expectFiles(env.t.app, record, &.{ f[0], f[1], f[2] });
}

test "the storage of the settings" { // NewFilesystem with S3
    var env: Env = undefined;
    try env.init();
    defer env.t.deinit();
    const app = env.t.app;
    const changed = blk: {
        const snapshot = app.settings();
        defer snapshot.release();
        var copy = snapshot.value;
        copy.s3 = .{ .enabled = true, .endpoint = "example.com", .bucket = "test", .region = "test", .access_key = "test", .secret = "test" };
        break :blk try Snapshot.create(testing.allocator, &copy);
    };
    app.shared.settings.publish(testing.io, changed);
    try testing.expectError(error.NoHttpClient, record_files.newFilesystem(app, env.arena()));

    var fake: Fake = .init(testing.allocator);
    defer fake.deinit();
    app.shared.http = fake.client();
    defer app.shared.http = null;
    const record = try Record.init(env.arena(), testing.io, env.demo1);
    try record.set("file_many", .{ .files = &.{.{ .file = env.uploads[0] }} });
    try env.save(app, record);
    try env.expectFiles(app, record, &.{env.uploads[0]});
    try testing.expectEqual(1, fake.objects.count());
}
