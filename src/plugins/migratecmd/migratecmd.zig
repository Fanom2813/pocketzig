// Ported from: plugins/migratecmd/migratecmd.go, automigrate.go (only JavaScript templates)
//! The `migrate` command and the automigrations: a change of a collection through the API writes a migration.
const std = @import("std");
const templates = @import("templates.zig");
const Command = @import("../../cmd/Command.zig");
const App = @import("../../core/App.zig");
const Collection = @import("../../core/Collection.zig");
const collections = @import("../../core/collections.zig");
const system = @import("../../migrations/system.zig");
const request_hooks = @import("../../apis/request_hooks.zig");
const inflector = @import("../../tools/inflector.zig");
const Hook = @import("../../tools/hook.zig").Hook;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

pub const Config = struct {
    /// The directory of the migration files.
    dir: Bytes,
    automigrate: bool = false,
};

pub const Plugin = struct {
    config: Config,
    /// The app of the running program, read when a command runs.
    app: *const ?App,
    /// The migrations of the program besides the system ones.
    migrations: *const std.ArrayList(system.Migrations.Migration),

    /// The `migrate` command. `p` must not move while it is used.
    pub fn command(p: *Plugin, arena: Allocator) Allocator.Error!*Command {
        return Command.create(arena, .{
            .arena = arena,
            .use = "migrate",
            .short = "Executes app DB migration scripts",
            .long =
            \\Supported arguments are:
            \\- up            - runs all available migrations
            \\- down [number] - reverts the last [number] applied migrations
            \\- create name   - creates new blank migration template file
            \\- collections   - creates new migration file with snapshot of the local collections configuration
            \\- history-sync  - ensures that the _migrations history table doesn't have references to deleted migration files
            \\
            ,
            .silence_usage = true,
            .context = p,
            .run = run,
        });
    }

    /// Writes a migration after each change of a collection by a request. `p` must outlive the hooks.
    pub fn bind(p: *Plugin, hooks: *request_hooks.Hooks) !void {
        if (!p.config.automigrate) return;
        _ = try hooks.on_collection_create_request.bind(.{ .ctx = p, .call = changed });
        _ = try hooks.on_collection_update_request.bind(.{ .ctx = p, .call = changed });
        _ = try hooks.on_collection_delete_request.bind(.{ .ctx = p, .call = changed });
    }

    fn changed(context: ?*anyopaque, e: *request_hooks.Schema, chain: *Hook(request_hooks.Schema).Chain) anyerror!void {
        // `bind` sets the context to this type.
        const p: *Plugin = @ptrCast(@alignCast(context.?));
        const app = e.api.app;
        const arena = e.api.event.arena;
        const old: ?*Collection = if (e.collection.isNew()) null else try collections.findByNameOrId(app, arena, e.collection.id);

        try chain.next();

        const new: ?*Collection = collections.findByNameOrId(app, arena, e.collection.id) catch |err| switch (err) {
            error.NoRows => null,
            else => return err,
        };
        const template = try templates.diff(arena, new, old) orelse return;
        const action: Bytes, const of = if (new == null)
            .{ "deleted_", old.? } // one of them is there, or there is no template
        else if (old == null)
            .{ "created_", new.? }
        else
            .{ "updated_", old.? };
        // A name ending in "test" would make a test file of Go.
        const lower = try std.ascii.allocLowerString(arena, of.name);
        const suffix: Bytes = if (std.mem.endsWith(u8, lower, "test")) "_" else "";
        const io = app.io();
        const now = Io.Timestamp.now(io, .real).nanoseconds;
        const file = try arena.print("{d}_{s}{s}{s}.js", .{ @divFloor(now, std.time.ns_per_s), action, of.name, suffix });

        const Save = struct {
            p: *Plugin,
            arena: Allocator,
            file: Bytes,
            applied: i64,
            template: Bytes,

            fn save(s: @This(), tx: App) anyerror!void {
                try tx.exec("INSERT INTO `_migrations` (`applied`, `file`) VALUES (?, ?)", &.{ .{ .integer = s.applied }, .{ .text = s.file } }, null);
                _ = try s.p.write(tx.io(), s.arena, s.file, s.template);
            }
        };
        try app.runInTransaction(Save{
            .p = p,
            .arena = arena,
            .file = file,
            // Microseconds, so that changes at about the same time keep their order.
            .applied = std.math.cast(i64, @divFloor(now, std.time.ns_per_us)) orelse return error.InvalidTime,
            .template = template,
        }, Save.save);
    }

    /// The path of the written file.
    fn write(p: *const Plugin, io: Io, arena: Allocator, file: Bytes, content: Bytes) !Bytes {
        const path = try std.fs.path.join(arena, &.{ p.config.dir, file });
        Io.Dir.cwd().createDirPath(io, p.config.dir) catch |err| {
            std.log.warn("failed to create migration dir: {t}", .{err});
            return err;
        };
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content });
        return path;
    }

    fn create(p: *Plugin, c: *Command, app: App, template: Bytes, name: Bytes) !void {
        const io = app.io();
        const snake = try inflector.snakecase(c.arena, name);
        const now = @divFloor(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s);
        const file = try c.arena.print("{d}_{s}.js", .{ now, snake });
        const path = try std.fs.path.join(c.arena, &.{ p.config.dir, file });
        if (!try c.confirm(try c.arena.print("Do you really want to create migration \"{s}\"?", .{path}))) {
            return say(c, "The command has been cancelled", .{});
        }
        _ = p.write(io, c.arena, file, template) catch |err|
            return c.fail("failed to save migration file \"{s}\": {t}", .{ path, err });
        try say(c, "Successfully created file \"{s}\"", .{path});
    }

    fn run(c: *Command, args: []const Bytes) anyerror!void {
        // `command` sets the context to this type.
        const p: *Plugin = @ptrCast(@alignCast(c.context.?));
        const app = p.app.* orelse return c.fail("the app is not bootstrapped", .{});
        const what = if (args.len > 0) args[0] else "";
        if (std.mem.eql(u8, what, "create")) {
            if (args.len < 2) return c.fail("missing migration file name", .{});
            return p.create(c, app, templates.blank, args[1]);
        }
        if (std.mem.eql(u8, what, "collections")) {
            const all = collections.findAll(app, c.arena, &.{}) catch |err|
                return c.fail("failed to fetch migrations list: {t}", .{err});
            const ordered = try c.arena.dupe(*Collection, all);
            std.mem.sort(*Collection, ordered, {}, struct {
                fn older(_: void, a: *Collection, b: *Collection) bool {
                    return a.created.ns < b.created.ns;
                }
            }.older);
            const name = if (args.len > 1) args[1] else "collections_snapshot";
            return p.create(c, app, try templates.snapshot(c.arena, ordered), name);
        }
        try p.runMigrations(c, app, args);
    }

    /// up, down and history-sync, in one transaction of each database.
    fn runMigrations(p: *Plugin, c: *Command, app: App, args: []const Bytes) !void {
        var list: system.Migrations.List = .{};
        for (system.list) |m| try list.add(c.arena, m);
        for (p.migrations.items) |m| try list.add(c.arena, m);

        const Run = struct {
            command: *Command,
            args: []const Bytes,
            list: *const system.Migrations.List,
            failed: ?Bytes = null,

            fn aux(r: *@This(), outer: App) anyerror!void {
                try outer.runInTransaction(r, main);
            }
            fn main(r: *@This(), inner: App) anyerror!void {
                var runner: system.Migrations.Runner = .{ .list = r.list };
                var tx: system.Tx = .{ .app = inner, .arena = r.command.arena };
                const out = r.command.root().streams.?.out; // `execute` runs the command
                asking = r.command;
                defer asking = null;
                runner.run(r.command.arena, &tx, r.args, out, ask) catch |err| {
                    r.failed = runner.failed;
                    return err;
                };
                try out.flush();
            }
        };
        var state: Run = .{ .command = c, .args = args, .list = &list };
        app.auxRunInTransaction(&state, Run.aux) catch |err| {
            if (err == error.UnsupportedCommand) return c.fail("unsupported command: \"{s}\"", .{args[0]});
            if (state.failed) |file| return c.fail("failed to apply migration {s}: {t}", .{ file, err });
            return err;
        };
    }
};

/// The runner asks through a function without an argument. Set while it runs, in a command of the program.
var asking: ?*Command = null;

fn ask(question: Bytes) bool {
    return asking.?.confirm(question) catch false; // set by `runMigrations` around the call
}

fn say(c: *Command, comptime format: Bytes, args: anytype) !void {
    const out = c.root().streams.?.out; // `execute` runs the command
    try out.print(format ++ "\n", args);
    try out.flush();
}

// Ported from: plugins/migratecmd/migratecmd_test.go (the JavaScript cases; the expected files are in testdata)
const testing = std.testing;
const TestApp = @import("../../core/test_app.zig").TestApp;
const ApiEvent = @import("../../apis/ApiEvent.zig");
const Event = @import("../../tools/router/Event.zig");
const events = @import("../../core/events.zig");
const db = @import("../../core/db.zig");

const Fixture = struct {
    t: TestApp,
    hooks: request_hooks.Hooks,
    app: ?App,
    migrations: std.ArrayList(system.Migrations.Migration),
    plugin: Plugin,
    dir: Bytes,

    fn init(f: *Fixture) !void {
        f.t = try TestApp.init();
        f.app = f.t.app;
        f.migrations = .empty;
        f.dir = try f.t.arena.allocator().print("{s}/_test_migrations", .{f.t.app.shared.data_dir});
        f.hooks = .init(testing.allocator, testing.io);
        f.plugin = .{ .config = .{ .dir = f.dir, .automigrate = true }, .app = &f.app, .migrations = &f.migrations };
        try f.plugin.bind(&f.hooks);
    }

    fn deinit(f: *Fixture) void {
        f.hooks.deinit();
        f.t.deinit();
    }

    fn save(f: *Fixture, c: *Collection) !void {
        var failure: events.Failure = .{};
        try db.save(f.t.app, f.t.arena.allocator(), .{ .collection = c }, &failure);
    }

    /// Triggers a request hook as its route does, with `final` as what the route does.
    fn request(f: *Fixture, hook: *Hook(request_hooks.Schema), c: *Collection, comptime final: fn (*request_hooks.Schema) anyerror!void) !void {
        const arena = f.t.arena.allocator();
        var event: Event = .{ .arena = arena, .io = testing.io };
        var api: ApiEvent = undefined;
        try api.init(&event, f.t.app);
        defer api.deinit();
        var schema: request_hooks.Schema = .{ .api = &api, .collection = c };
        const Final = struct {
            fn call(_: void, e: *request_hooks.Schema) anyerror!void {
                return final(e);
            }
        };
        try events.trigger(hook, arena, &schema, &.{}, {}, Final.call);
    }

    fn saved(e: *request_hooks.Schema) anyerror!void {
        var failure: events.Failure = .{};
        try db.save(e.api.app, e.api.event.arena, .{ .collection = e.collection }, &failure);
    }

    fn removed(e: *request_hooks.Schema) anyerror!void {
        var failure: events.Failure = .{};
        try db.delete(e.api.app, e.api.event.arena, .{ .collection = e.collection }, &failure);
    }

    /// The names of the migration files.
    fn files(f: *Fixture) ![]const Bytes {
        const arena = f.t.arena.allocator();
        var result: std.ArrayList(Bytes) = .empty;
        var dir = Io.Dir.cwd().openDir(testing.io, f.dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer dir.close(testing.io);
        var iterator = dir.iterate();
        while (try iterator.next(testing.io)) |entry| try result.append(arena, try arena.dupe(u8, entry.name));
        return result.items;
    }

    fn read(f: *Fixture, name: Bytes) !Bytes {
        const arena = f.t.arena.allocator();
        const path = try std.fs.path.join(arena, &.{ f.dir, name });
        return Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20));
    }

    /// The one file, whose name contains `part`, has the expected text; "@TEST_RANDOM" stands for one word.
    fn expectFile(f: *Fixture, part: Bytes, expected: Bytes) !void {
        const names = try f.files();
        try testing.expectEqual(1, names.len);
        try testing.expect(std.mem.find(u8, names[0], part) != null);
        const content = try f.read(names[0]);
        if (!matches(std.mem.trim(u8, content, " \n"), std.mem.trim(u8, expected, " \n")))
            try testing.expectEqualStrings(expected, content);
    }

    fn matches(actual: Bytes, expected: Bytes) bool {
        var pieces = std.mem.splitSequence(u8, expected, "@TEST_RANDOM");
        const first = pieces.first();
        if (!std.mem.startsWith(u8, actual, first)) return false;
        var at = first.len;
        while (pieces.next()) |piece| {
            const start = at;
            while (at < actual.len and (std.ascii.isAlphanumeric(actual[at]) or actual[at] == '_')) at += 1;
            // The word is greedy, and the next piece may start with characters of a word.
            while (at > start and !std.mem.startsWith(u8, actual[at..], piece)) at -= 1;
            if (at == start) return false;
            at += piece.len;
        }
        return at == actual.len;
    }

    fn dummy(f: *Fixture, name: Bytes) !*Collection {
        const c = try f.t.arena.allocator().create(Collection);
        c.* = try Collection.init(f.t.arena.allocator(), testing.io, Collection.type_auth, name, "");
        return c;
    }

    const secret: Bytes = &(@as([30]u8, @splat('a')));

    fn hidden(c: *Collection) void {
        c.auth.oauth2.providers = &.{.{ .name = "gitlab", .client_id = "abc", .client_secret = "123" }};
        c.auth.auth_token.secret = secret;
        c.auth.file_token.secret = secret;
        c.auth.email_change_token.secret = secret;
        c.auth.password_reset_token.secret = secret;
        c.auth.verification_token.secret = secret;
    }
};

test "AutomigrateCollectionCreate" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = try f.dummy("new_name");
    c.system = true;
    c.list_rule = "@request.auth.id != '' && 1 > 0 || 'backtick`test' = 0";
    c.view_rule = "id = \"1\"";
    c.indexes = .empty;
    try c.indexes.append(f.t.arena.allocator(), "create index test on new_name (id)");
    c.auth.manage_rule = "1 != 2";
    Fixture.hidden(c);
    try f.request(&f.hooks.on_collection_create_request, c, Fixture.saved);
    try f.expectFile("_created_new_name.js", @embedFile("testdata/create.js"));
}

test "AutomigrateCollectionDelete" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = try f.dummy("test123");
    c.list_rule = "@request.auth.id != '' && 1 > 0 || 'backtick`test' = 0";
    c.view_rule = "id = \"1\"";
    c.indexes = .empty;
    try c.indexes.append(f.t.arena.allocator(), "create index test on test123 (id)");
    c.auth.manage_rule = "1 != 2";
    try f.save(c);
    try f.request(&f.hooks.on_collection_delete_request, c, Fixture.removed);
    try f.expectFile("_deleted_test123.js", @embedFile("testdata/delete.js"));
}

test "AutomigrateCollectionUpdate" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.t.arena.allocator();
    const c = try f.dummy("test123");
    c.list_rule = "@request.auth.id != '' && 1 != 2";
    c.view_rule = "id = \"1\"";
    c.update_rule = "id = \"2\"";
    c.create_rule = null;
    c.delete_rule = "id = \"3\"";
    c.indexes = .empty;
    try c.indexes.append(a, "create index test1 on test123 (f1_name)");
    c.auth.manage_rule = "1 != 2";
    try c.fields.add(a, .{ .text = .{ .id = "f1_id", .name = "f1_name", .required = true } });
    try c.fields.add(a, .{ .number = .{ .id = "f2_id", .name = "f2_name", .min = 10 } });
    try c.fields.add(a, .{ .bool = .{ .id = "f3_id", .name = "f3_name" } });
    try f.save(c);

    c.name = "test123_update";
    c.list_rule = "@request.auth.id != ''";
    c.view_rule = "id = \"1\""; // no change
    c.update_rule = "id = \"2_update\"";
    c.create_rule = "id = \"nil_update\"";
    c.delete_rule = null;
    c.indexes = .empty;
    try c.indexes.append(a, "create index test1 on test123_update (f1_name)");
    c.fields.removeById("f3_id");
    try c.fields.add(a, .{ .text = .{ .id = "f4_id", .name = "f4_name", .pattern = "`test backtick`123" } });
    c.fields.getById("f2_id").?.number.name = "f2_name_new"; // added above
    c.auth.oauth2.enabled = true;
    c.auth.file_token.duration = 10;
    Fixture.hidden(c);
    try f.request(&f.hooks.on_collection_update_request, c, Fixture.saved);
    try f.expectFile("_updated_test123.js", @embedFile("testdata/update.js"));
}

test "AutomigrateCollectionNoChanges" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = try f.dummy("test123");
    try f.save(c);
    Fixture.hidden(c);
    try f.request(&f.hooks.on_collection_update_request, c, Fixture.saved);
    try testing.expectEqual(0, (try f.files()).len);
}

test "migrate: create, collections, up, down and history-sync" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.t.arena.allocator();
    const Note = struct {
        fn up(tx: *system.Tx, _: ?*anyopaque) anyerror!void {
            try tx.exec("CREATE TABLE note (id TEXT)");
        }
        fn down(tx: *system.Tx, _: ?*anyopaque) anyerror!void {
            try tx.exec("DROP TABLE note");
        }
    };
    try f.migrations.append(arena, .{ .file = "9999999999_note.js", .up = Note.up, .down = Note.down });

    const command = try f.plugin.command(arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const Case = struct { args: []const Bytes, answer: Bytes = "", out: Bytes = "", fails: Bytes = "" };
    for ([_]Case{
        .{ .args = &.{}, .out = "Applied 9999999999_note.js\n" },
        .{ .args = &.{"up"}, .out = "No new migrations to apply.\n" },
        .{ .args = &.{"down"}, .answer = "n\n", .out = "The command has been cancelled\n" },
        .{ .args = &.{"down"}, .answer = "what\ny\n", .out = "Reverted 9999999999_note.js\n" },
        .{ .args = &.{"history-sync"}, .out = "The _migrations table was synced with the available migrations.\n" },
        .{ .args = &.{"create"}, .fails = "missing migration file name" },
        .{ .args = &.{"other"}, .fails = "unsupported command: \"other\"" },
        .{ .args = &.{ "create", "addPosts" }, .answer = "n\n", .out = "The command has been cancelled\n" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{if (case.args.len > 0) case.args[0] else ""});
        out.clearRetainingCapacity();
        var in: std.Io.Reader = .fixed(case.answer);
        const result = command.execute(case.args, .{ .out = &out.writer, .err = &err.writer, .in = &in });
        if (case.fails.len != 0) {
            try testing.expectError(error.CommandFailed, result);
            try testing.expectEqualStrings(case.fails, command.message);
        } else {
            try result;
            try testing.expectEqualStrings(case.out, out.written());
        }
    }
    try testing.expectEqual(0, (try f.files()).len);

    for ([_][]const Bytes{ &.{ "create", "addPosts" }, &.{"collections"} }) |args| {
        var in: std.Io.Reader = .fixed("y\n");
        try command.execute(args, .{ .out = &out.writer, .err = &err.writer, .in = &in });
    }
    const names = try f.files();
    try testing.expectEqual(2, names.len);
    for (names) |name| {
        const content = try f.read(name);
        if (std.mem.endsWith(u8, name, "_add_posts.js")) {
            try testing.expectEqualStrings(templates.blank, content);
        } else {
            try testing.expect(std.mem.endsWith(u8, name, "_collections_snapshot.js"));
            try testing.expect(std.mem.find(u8, content, "  const snapshot = [\n    {\n      ") != null);
            try testing.expect(std.mem.find(u8, content, "return app.importCollections(snapshot, false);") != null);
        }
    }
}
