// Ported from: plugins/jsvm/binds_test.go (TestCronBindsCount)
// Go has no tests of the JavaScript migrations; these run files as `migrate create` and automigrate write them.
const std = @import("std");
const jsvm = @import("jsvm.zig");
const Migrations = @import("migrations.zig").Migrations;
const system = @import("../../migrations/system.zig");
const TestApp = @import("../../core/test_app.zig").TestApp;
const record_query = @import("../../core/record_query.zig");
const collections = @import("../../core/collections.zig");
const db = @import("../../core/db.zig");
const events = @import("../../core/events.zig");
const testing = std.testing;
const Bytes = []const u8;

/// An app with the given files in a dir of the test's temporary one.
fn writeFiles(t: *TestApp, name: Bytes, files: []const [2]Bytes) !Bytes {
    const arena = t.arena.allocator();
    try t.tmp.dir.createDirPath(testing.io, name);
    for (files) |file| try t.tmp.dir.writeFile(testing.io, .{ .sub_path = try arena.print("{s}/{s}", .{ name, file[0] }), .data = file[1] });
    return arena.print(".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, name });
}

/// The collection as the API answers it, without the times.
fn collectionText(t: *TestApp, name: Bytes) !Bytes {
    const arena = t.arena.allocator();
    var copy = (try collections.findByNameOrId(t.app, arena, name)).*;
    copy.created = .{};
    copy.updated = .{};
    var out: std.Io.Writer.Allocating = .init(arena);
    try copy.writeJson(arena, &out.writer);
    return out.written();
}

const create_file =
    \\/// <reference path="../pb_data/types.d.ts" />
    \\migrate((app) => {
    \\  const collection = new Collection({
    \\    "createRule": null,
    \\    "deleteRule": null,
    \\    "fields": [
    \\      { "autogeneratePattern": "[a-z0-9]{15}", "id": "text3208210256", "max": 15, "min": 15, "name": "id", "pattern": "^[a-z0-9]+$", "primaryKey": true, "required": true, "system": true, "type": "text" },
    \\      { "id": "text724990059", "max": 0, "min": 0, "name": "title", "type": "text" },
    \\      { "id": "number2245608546", "name": "count", "type": "number" }
    \\    ],
    \\    "id": "pbc_migrated01",
    \\    "indexes": ["CREATE INDEX `idx_migrated_title` ON `migrated` (`title`)"],
    \\    "listRule": "",
    \\    "name": "migrated",
    \\    "system": false,
    \\    "type": "base",
    \\    "updateRule": null,
    \\    "viewRule": null
    \\  });
    \\
    \\  return app.save(collection);
    \\}, (app) => {
    \\  const collection = app.findCollectionByNameOrId("pbc_migrated01");
    \\
    \\  return app.delete(collection);
    \\})
;

const update_file =
    \\/// <reference path="../pb_data/types.d.ts" />
    \\migrate((app) => {
    \\  const collection = app.findCollectionByNameOrId("pbc_migrated01")
    \\
    \\  // update collection data
    \\  unmarshal({ "listRule": "@request.auth.id != ''", "indexes": [] }, collection)
    \\
    \\  // remove field
    \\  collection.fields.removeById("number2245608546")
    \\
    \\  // add field
    \\  collection.fields.addAt(2, new Field({ "id": "bool1234567890", "name": "active", "type": "bool" }))
    \\
    \\  return app.save(collection)
    \\}, (app) => {
    \\  const collection = app.findCollectionByNameOrId("pbc_migrated01")
    \\
    \\  // update collection data
    \\  unmarshal({ "listRule": "", "indexes": ["CREATE INDEX `idx_migrated_title` ON `migrated` (`title`)"] }, collection)
    \\
    \\  // add field
    \\  collection.fields.addAt(2, new Field({ "id": "number2245608546", "name": "count", "type": "number" }))
    \\
    \\  // remove field
    \\  collection.fields.removeById("bool1234567890")
    \\
    \\  return app.save(collection)
    \\})
;

const data_file =
    \\migrate((app) => {
    \\  const record = new Record(app.findCollectionByNameOrId("migrated"))
    \\  record.set("title", "made")
    \\  app.save(record)
    \\  app.db().newQuery("UPDATE migrated SET title = 'queried'").execute()
    \\  const users = app.findCollectionByNameOrId("users")
    \\  const identity = users.passwordAuth.identityFields.join()
    \\  unmarshal({ "passwordAuth": { "enabled": true } }, users)
    \\  if (users.passwordAuth.identityFields.join() !== identity) throw new Error("unmarshal dropped the identity fields")
    \\}, (app) => {
    \\  app.db().newQuery("DELETE FROM migrated").execute()
    \\})
;

test "files as migrate create and automigrate write them run up and down" {
    var t: TestApp = try .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const dir = try writeFiles(&t, "pb_migrations", &.{
        .{ "2_update.js", update_file }, .{ "1_create.js", create_file }, .{ "3_data.js", data_file }, .{ "types.d.json", "{" },
    });
    var m: Migrations = undefined;
    try m.init(testing.allocator, t.app, .{ .dir = dir, .hooks_dir = dir });
    defer m.deinit();
    try testing.expectEqual(3, m.list.items.len);
    try testing.expectEqualStrings("1_create.js", m.list.items[0].file);

    _ = try system.run(t.app, arena, m.list.items[0..1]);
    const created = try collectionText(&t, "migrated");
    _ = try system.run(t.app, arena, m.list.items);
    const updated = try collections.findByNameOrId(t.app, arena, "migrated");
    try testing.expectEqualStrings("@request.auth.id != ''", updated.list_rule.?);
    try testing.expectEqual(0, updated.indexes.items.len);
    try testing.expectEqualStrings("active", updated.fields.items()[2].name());
    const records = try record_query.findAllRecords(t.app, arena, updated, &.{});
    try testing.expectEqualStrings("queried", try records[0].getString("title"));

    var all: system.Migrations.List = .{};
    for (m.list.items) |migration| try all.add(arena, migration);
    var runner: system.Migrations.Runner = .{ .list = &all };
    const Down = struct {
        runner: *system.Migrations.Runner,
        arena: std.mem.Allocator,
        count: usize,
        fn run(d: @This(), app: @import("../../core/App.zig")) anyerror!void {
            var tx: system.Tx = .{ .app = app, .arena = d.arena };
            _ = try d.runner.down(d.arena, &tx, d.count);
        }
    };
    try t.app.runInTransaction(Down{ .runner = &runner, .arena = arena, .count = 2 }, Down.run);
    try testing.expectEqualStrings(created, try collectionText(&t, "migrated"));
    try t.app.runInTransaction(Down{ .runner = &runner, .arena = arena, .count = 1 }, Down.run);
    try testing.expectError(error.NoRows, collections.findByNameOrId(t.app, arena, "migrated"));

    m.release();
    try testing.expectError(error.MigrationUnloaded, system.run(t.app, arena, m.list.items));
}

test "a snapshot migration imports its collections" {
    var t: TestApp = try .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const dir = try writeFiles(&t, "pb_migrations", &.{.{
        "1_snapshot.js",
        \\migrate((app) => {
        \\  const snapshot = [{ "id": "pbc_imported01", "name": "imported", "type": "base", "fields": [{ "name": "title", "type": "text" }] }];
        \\  return app.importCollections(snapshot, false);
        \\}, (app) => {
        \\  return null;
        \\})
    }});
    var m: Migrations = undefined;
    try m.init(testing.allocator, t.app, .{ .dir = dir, .hooks_dir = dir });
    defer m.deinit();
    _ = try system.run(t.app, arena, m.list.items);
    const imported = try collections.findByNameOrId(t.app, arena, "imported");
    try testing.expectEqualStrings("pbc_imported01", imported.id);
    _ = try collections.findByNameOrId(t.app, arena, "users");
}

test "a missing migrations dir has none, a file that fails says which" {
    var t: TestApp = try .init();
    defer t.deinit();
    {
        var m: Migrations = undefined;
        try m.init(testing.allocator, t.app, .{ .dir = "missing", .hooks_dir = "missing" });
        defer m.deinit();
        try testing.expectEqual(0, m.list.items.len);
    }
    const dir = try writeFiles(&t, "pb_migrations", &.{ .{ "1_ok.js", "migrate(() => {})" }, .{ "2_bad.js", "migrate(() => {}); throw new Error('boom')" } });
    var m: Migrations = undefined;
    var diagnostic: Bytes = "";
    defer testing.allocator.free(diagnostic);
    try testing.expectError(error.Script, m.init(testing.allocator, t.app, .{ .dir = dir, .hooks_dir = dir, .diagnostic = &diagnostic }));
    try testing.expectEqualStrings("failed to run migration 2_bad.js: Error: boom", diagnostic);
}

fn runJob(t: *TestApp, id: Bytes) !void {
    const jobs = try t.app.cron().list(t.arena.allocator());
    defer for (jobs) |job| job.release();
    for (jobs) |job| if (std.mem.eql(u8, job.id, id)) return job.run();
    return error.NoSuchJob;
}

test "TestCronBindsCount, cronAdd and cronRemove in the loader and in handlers" {
    var t: TestApp = try .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const dir = try writeFiles(&t, "pb_hooks", &.{.{
        "main.pb.js",
        \\cronAdd("loaded", "*/5 * * * *", () => {
        \\  if (typeof cronAdd !== "function" || typeof cronRemove !== "function") return
        \\  const record = new Record($app.findCollectionByNameOrId("demo2"), { title: "from cron" })
        \\  $app.save(record)
        \\})
        \\cronAdd("removed", "@daily", () => {})
        \\onRecordUpdate((e) => {
        \\  cronRemove("removed")
        \\  cronAdd("added", "0 0 * * *", () => {
        \\    $app.save(new Record($app.findCollectionByNameOrId("demo2"), { title: "added by a hook" }))
        \\  })
        \\  try { cronAdd("bad", "nothing", () => {}) } catch (err) {
        \\    if (!String(err).includes("[cronAdd] failed to register cron job bad")) throw err
        \\  }
        \\  e.next()
        \\  // The jobs that run later in this engine have their own.
        \\  $app = e.record
        \\}, "demo2")
    }});
    // The app's own jobs.
    const before = t.app.cron().total();
    var plugin: jsvm.Plugin = undefined;
    try plugin.init(testing.allocator, t.app, .{ .hooks_dir = dir });
    {
        defer plugin.deinit();
        try testing.expectEqual(before + 2, t.app.cron().total());
        try runJob(&t, "loaded");

        const demo2 = try t.collection("demo2");
        const records = try record_query.findRecordsByFilter(t.app, arena, demo2, .{ .filter = "title = 'from cron'" });
        try testing.expectEqual(1, records.len);
        try records[0].set("title", .{ .text = "changed" });
        var failure: events.Failure = .{};
        try db.save(t.app, arena, .{ .record = records[0] }, &failure);
        try testing.expectError(error.NoSuchJob, runJob(&t, "removed"));
        try runJob(&t, "added");
        const added = try record_query.findRecordsByFilter(t.app, arena, demo2, .{ .filter = "title = 'added by a hook'" });
        try testing.expectEqual(1, added.len);
    }
    try testing.expectEqual(before, t.app.cron().total());
}
