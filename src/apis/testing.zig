// Partial port of: tests/api.go (missing: timeout, in-memory SQLite clone)
const std = @import("std");
const base = @import("base.zig");
const Router = @import("../tools/router/Router.zig");
const Event = @import("../tools/router/Event.zig");
const TestApp = @import("../core/test_app.zig").TestApp;
const Hooks = @import("request_hooks.zig").Hooks;
const Bytes = []const u8;
const Count = struct { name: Bytes, count: usize };
const Counter = struct { name: Bytes, calls: std.atomic.Value(usize) = .init(0) };
const CoreHooks = @import("../core/events.zig").Hooks;
const total = @typeInfo(CoreHooks).@"struct".field_names.len + @typeInfo(Hooks).@"struct".field_names.len;

fn watch(arena: std.mem.Allocator, hooks: anytype, counters: []Counter) !void {
    inline for (@typeInfo(@TypeOf(hooks.*)).@"struct".field_names, 0..) |name, i| {
        // tests/app.go deliberately leaves the two filesystem observers unbound.
        if (comptime std.mem.startsWith(u8, name, "on_filesystem_")) {
            counters[i] = .{ .name = "" };
            continue;
        }
        const hook = &@field(hooks, name);
        const Chain = @TypeOf(hook.*).Chain;
        const Observer = struct {
            fn call(ptr: ?*anyopaque, _: @FieldType(Chain, "event"), chain: *Chain) anyerror!void {
                // Only the binding below supplies this pointer. Counters outlive the app.
                const counter: *Counter = @ptrCast(@alignCast(ptr orelse return error.MissingCounter));
                _ = counter.calls.fetchAdd(1, .monotonic);
                try chain.next();
            }
        };
        const inflector = @import("../tools/inflector.zig");
        // Go writes these two words in capitals.
        const oauth = try std.mem.replaceOwned(u8, arena, try inflector.camelize(arena, name), "Oauth2", "OAuth2");
        counters[i] = .{ .name = try std.mem.replaceOwned(u8, arena, oauth, "Otp", "OTP") };
        _ = try hook.bind(.{ .id = "scenario", .priority = -99999, .ctx = &counters[i], .call = Observer.call });
    }
}

pub const Fixture = struct {
    db: *TestApp,
    router: *Router,
    hooks: *Hooks,
    calls: *std.atomic.Value(usize),
    mail: ?*Mail = null,
};

pub const ApiScenario = struct {
    name: Bytes,
    method: Bytes,
    url: Bytes,
    headers: []const Event.Pair = &.{},
    body: Bytes = "",
    delay_ms: i64 = 0,
    zero_bytes: usize = 0,
    /// Rate limit counters that several scenarios share.
    limits: ?*[64]@import("middlewares/rate_limit.zig").Slot = null,
    expected_status: u10,
    expected_content: []const Bytes = &.{},
    not_expected_content: []const Bytes = &.{},
    expected_events: []const Count = &.{},
    before: ?*const fn (Fixture) anyerror!void = null,
    after: ?*const fn (Fixture, *Event) anyerror!void = null,

    pub fn run(s: ApiScenario) !void {
        errdefer std.debug.print("API scenario {s} {s} ({s})\n", .{ s.method, s.url, s.name });
        var counters: [total]Counter = undefined;
        var db = try TestApp.init();
        defer db.deinit();
        const arena = db.arena.allocator();
        try @import("../core/settings_query.zig").reload(db.app, arena);
        var hooks = Hooks.init(std.testing.allocator, db.app.io());
        defer hooks.deinit();
        var calls: std.atomic.Value(usize) = .init(0);
        var mail: Mail = .{};
        const fixture: Fixture = .{ .mail = &mail, .calls = &calls, .db = &db, .router = try base.routerWithFiles(arena, !std.mem.startsWith(u8, s.url, "/api/files/") or s.before == null), .hooks = &hooks };
        if (s.delay_ms != 0 or std.mem.startsWith(u8, s.url, "/api/backups")) try copyStorage(fixture);
        if (s.before) |before| try before(fixture);
        const n = @typeInfo(CoreHooks).@"struct".field_names.len;
        try watch(arena, db.app.hooks(), counters[0..n]);
        try watch(arena, &hooks, counters[n..]);
        _ = try db.app.hooks().on_mailer_send.bind(.{ .ctx = &mail, .call = Mail.capture });
        var limits: [64]@import("middlewares/rate_limit.zig").Slot = @splat(.{});
        var timing: [64]@import("middlewares/rate_limit.zig").Slot = @splat(.{});
        var states: [64]@import("middlewares/rate_limit.zig").Slot = @splat(.{});
        const handler: base.Handler = .{
            .app = db.app, .hooks = &hooks, .mux = try fixture.router.buildMux(),
            .timing = &timing,
            .limits = s.limits orelse &limits,
            .states = &states,
        };
        var incoming: Event.Pairs = .empty;
        var has_type = false;
        for (s.headers) |pair| {
            if (std.ascii.eqlIgnoreCase(pair.key, "Content-Type")) has_type = true;
            try incoming.append(arena, .{ .key = pair.key, .value = std.mem.trim(u8, pair.value, " \t\r\n") });
        }
        if (!has_type) try incoming.append(arena, .{ .key = "Content-Type", .value = "application/json" });
        const split = std.mem.findScalar(u8, s.url, '?') orelse s.url.len;
        const body = if (s.zero_bytes == 0) s.body else blk: {
            const zero = try arena.alloc(u8, s.zero_bytes);
            @memset(zero, 0);
            break :blk zero;
        };
        var e: Event = .{
            .arena = arena, .io = db.app.io(), .incoming = incoming.items, .remote = "192.0.2.1",
            .method = s.method, .path = s.url[0..split], .body = body, .length = body.len,
            .query_string = if (split < s.url.len) s.url[split + 1 ..] else "",
            .temp = .{ .dir = db.tmp.dir, .io = db.app.io() },
        };
        defer e.deinit();
        try handler.serve(&e, null);
        try std.testing.expect(e.code == s.expected_status);
        if (s.delay_ms != 0) try db.app.io().sleep(.fromMilliseconds(s.delay_ms), .awake);
        if (s.expected_content.len == 0 and s.not_expected_content.len == 0) try std.testing.expect(e.output.len == 0);
        for (s.expected_content) |text| try std.testing.expect(std.mem.find(u8, e.output, text) != null);
        for (s.not_expected_content) |text| try std.testing.expect(std.mem.find(u8, e.output, text) == null);
        var strict = false;
        for (s.expected_events) |expected| {
            if (std.mem.eql(u8, expected.name, "*")) {
                strict = expected.count == 0;
                continue;
            }
            for (&counters) |*counter| {
                if (!std.mem.eql(u8, expected.name, counter.name)) continue;
                try std.testing.expect(counter.calls.load(.monotonic) == expected.count);
                counter.name = "";
                break;
            } else try std.testing.expect(expected.count == 0);
        }
        if (strict) for (&counters) |*counter| {
            if (counter.name.len != 0) try std.testing.expect(counter.calls.load(.monotonic) == 0);
        };
        if (s.after) |after| try after(fixture, &e);
    }
};

pub fn stubLogs(f: Fixture) anyerror!void {
    try @import("../core/log_query.zig").stubLogs(f.db.app);
}

pub fn noLogs(f: Fixture, _: *Event) anyerror!void {
    try std.testing.expect(try @import("../core/log_query.zig").count(f.db.app, f.db.arena.allocator(), &.{}) == 0);
}

pub fn busy(f: Fixture) anyerror!void {
    f.db.app.shared.active_backup.store(true, .release);
}

pub fn backups(f: Fixture) anyerror!void {
    for ([_]Bytes{ "test1.zip", "test2.zip", "test3.zip", "@test4.zip" }) |key|
        try @import("../core/backup_create.zig").createBackup(f.db.app, f.db.arena.allocator(), key);
}

pub fn backupCount(comptime count: usize) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            var fs = try @import("../core/backup.zig").newFilesystem(f.db.app, e.arena);
            defer fs.close();
            try std.testing.expect((try fs.list(e.arena, "")).len == count);
        }
    }.check;
}

pub fn checkSql(comptime expected: usize) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            const sql = if (expected == 2) "select count(*) from test_sql_table" else "select count(*) from sqlite_master where type='table' and name='test_sql_table'";
            var lease = try f.db.app.reader();
            defer lease.release();
            const count = try @import("../db/query_run.zig").one(i64, e.arena, lease.connection, .{ .sql = sql });
            try std.testing.expect(count == @min(expected, 1));
        }
    }.check;
}

pub fn rate(comptime rules: []const @import("../core/settings_model.zig").RateLimitRule) *const fn (Fixture) anyerror!void {
    return struct {
        fn setup(f: Fixture) anyerror!void {
            const app = f.db.app;
            var current = try @import("../core/settings_query.zig").cloneCurrent(app, f.db.arena.allocator());
            current.rate_limits.enabled = true;
            current.rate_limits.rules = rules;
            const next = try @import("../core/settings_model.zig").Snapshot.create(std.testing.allocator, &current);
            app.shared.settings.publish(app.io(), next);
        }
    }.setup;
}

pub fn rollback(comptime name: Bytes) *const fn (Fixture) anyerror!void {
    const Chain = @FieldType(Hooks, name).Chain;
    const App = @import("../core/App.zig");
    return struct {
        fn run(chain: *Chain, tx: App) anyerror!void {
            const a = chain.event.api;
            const original = a.app;
            a.app = tx;
            defer a.app = original;
            try chain.next();
            return a.event.badRequestError("TX_ERROR", .none);
        }
        fn wrap(_: ?*anyopaque, request: @FieldType(Chain, "event"), chain: *Chain) anyerror!void {
            try request.api.app.runInTransaction(chain, run);
        }
        fn setup(f: Fixture) anyerror!void {
            _ = try @field(f.hooks, name).bind(.{ .call = wrap });
        }
    }.setup;
}

pub fn importCount(comptime expected: usize) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            const all = try @import("../core/collections.zig").findAll(f.db.app, e.arena, &.{});
            var system: usize = 0;
            for (all) |c| {
                if (c.system) system += 1;
            }
            try std.testing.expect(all.len == if (expected == 2) system + 2 else expected);
            if (expected == 19) {
                var lease = try f.db.app.reader();
                defer lease.release();
                const count = try @import("../db/query_run.zig").one(i64, e.arena, lease.connection, .{ .sql = "SELECT count(*) FROM sqlite_master WHERE tbl_name='import2' AND type='index' AND name='idx_test' AND sql != ''" });
                try std.testing.expect(count == 1);
            }
        }
    }.check;
}

pub fn rejectCollection(f: Fixture) anyerror!void {
    const events = @import("../core/events.zig");
    _ = try f.db.app.hooks().on_collection_create.bind(.{ .call = struct {
        fn reject(_: ?*anyopaque, _: *events.CollectionEvent, _: *events.CollectionHook.Chain) anyerror!void {
            return error.custom_error;
        }
    }.reject });
}

pub fn setupCron(f: Fixture) anyerror!void {
    const cron = f.db.app.cron();
    try cron.add("test", "* * * * *", .{ .ctx = f.calls, .run = struct {
        fn run(ptr: ?*anyopaque) void {
            // setupCron binds the scenario counter, which outlives the job.
            const calls: *std.atomic.Value(usize) = @ptrCast(@alignCast(ptr orelse return));
            _ = calls.fetchAdd(1, .monotonic);
        }
    }.run }, null);
    cron.stop();
}

pub fn cronCount(comptime expected: usize) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, _: *Event) anyerror!void {
            try f.db.app.io().sleep(.fromMilliseconds(50), .awake);
            try std.testing.expect(f.calls.load(.monotonic) == expected);
        }
    }.check;
}

pub fn secrets(f: Fixture, _: *Event) anyerror!void {
    const current = f.db.app.settings();
    defer current.release();
    try std.testing.expectEqualStrings("new_smtp_password", current.value.smtp.password);
    try std.testing.expectEqualStrings("new_s3_secret", current.value.s3.secret);
    try std.testing.expectEqualStrings("new_backups_s3_secret", current.value.backups.s3.secret);
}

fn saveCollection(f: Fixture, c: *@import("../core/Collection.zig")) !void {
    var failure: @import("../core/events.zig").Failure = .{};
    try @import("../core/db.zig").save(f.db.app, f.db.arena.allocator(), .{ .collection = c }, &failure);
}

pub fn hideTitle(comptime rule: bool) *const fn (Fixture) anyerror!void {
    return struct {
        fn setup(f: Fixture) anyerror!void {
            const c = try @import("../core/collections.zig").findByNameOrId(f.db.app, f.db.arena.allocator(), "demo3");
            const title = c.fields.getByName("title") orelse return error.MissingField;
            title.setHidden(true);
            if (rule) c.list_rule = "title ~ 'test'";
            try saveCollection(f, c);
        }
    }.setup;
}

pub fn bodyRule(comptime create: bool, comptime rule: Bytes) *const fn (Fixture) anyerror!void {
    return struct {
        fn setup(f: Fixture) anyerror!void {
            const c = try @import("../core/collections.zig").findByNameOrId(f.db.app, f.db.arena.allocator(), "demo3");
            if (create) c.create_rule = rule else c.update_rule = rule;
            try saveCollection(f, c);
        }
    }.setup;
}

pub fn smallLimits(f: Fixture) anyerror!void {
    const c = try @import("../core/collections.zig").findByNameOrId(f.db.app, f.db.arena.allocator(), "demo1");
    const one = c.fields.getByName("file_one") orelse return error.MissingField;
    const many = c.fields.getByName("file_many") orelse return error.MissingField;
    const json = c.fields.getByName("json") orelse return error.MissingField;
    one.file.max_size = 5;
    many.file.max_size = 10;
    many.file.max_select = 2;
    json.json.max_size = 2;
    try saveCollection(f, c);
}

pub fn checkTitle(comptime id: Bytes, comptime title: Bytes) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            const record = try @import("../core/record_query.zig").findRecordById(f.db.app, e.arena, try f.db.collection("demo3"), id);
            try std.testing.expectEqualStrings(title, try record.getString("title"));
        }
    }.check;
}

pub fn checkPassword(comptime name: Bytes, comptime id: Bytes) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            const record = try @import("../core/record_query.zig").findRecordById(f.db.app, e.arena, try f.db.collection(name), id);
            try std.testing.expect(try @import("../tools/security/bcrypt.zig").verify(f.db.app.io(), "12345678", record.getRaw("password").password.hash));
        }
    }.check;
}

fn copyStorage(f: Fixture) !void {
    const io = f.db.app.io();
    var source = try std.Io.Dir.cwd().openDir(io, ".reference/pocketbase/tests/data/storage", .{ .iterate = true });
    defer source.close(io);
    var walker = try source.walk(std.testing.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const target = try f.db.arena.allocator().print("storage/{s}", .{entry.path});
        try f.db.tmp.dir.createDirPath(io, std.fs.path.dirname(target) orelse return error.InvalidPath);
        try std.Io.Dir.copyFile(source, entry.path, f.db.tmp.dir, target, io, .{});
    }
}

fn emptyDir(f: Fixture, path: Bytes) !void {
    const io = f.db.app.io();
    var dir = f.db.tmp.dir.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    try std.testing.expect(try it.next(io) == null);
}

pub fn deletedCollection(f: Fixture, _: *Event) anyerror!void {
    try emptyDir(f, "storage/9n89pl5vkct6330");
}

pub fn deletedUser(f: Fixture, e: *Event) anyerror!void {
    try emptyDir(f, "storage/_pb_users_auth_/4q1xlclmfloku33");
    const record = try @import("../core/Record.zig").init(e.arena, f.db.app.io(), try f.db.collection("users"));
    try record.set("id", .{ .text = "4q1xlclmfloku33" });
    const links = try @import("../core/external_auth_query.zig").findAllByRecord(f.db.app, e.arena, record);
    try std.testing.expect(links.len == 0);
}

pub fn cascade(f: Fixture, e: *Event) anyerror!void {
    try std.testing.expectError(error.NoRows, @import("../core/record_query.zig").findRecordById(f.db.app, e.arena, try f.db.collection("demo1"), "84nmscqy84lsi1t"));
    try emptyDir(f, "storage/wsmn24bux7wo113/84nmscqy84lsi1t");
    try emptyDir(f, "storage/_pb_users_auth_/oap640cot4yru2s");
}

pub fn origins(f: Fixture) anyerror!void {
    const c = try f.db.collection("nologin");
    const arena = f.db.arena.allocator();
    for (0..3) |i| {
        const origin = try @import("../core/auth_origin_model.zig").AuthOrigin.init(f.db.app, arena);
        try origin.setCollectionRef(c.id);
        try origin.setRecordRef("dc49k6jgejn40h3");
        try origin.setFingerprint(try arena.print("abc_{d}", .{i}));
        var failure: @import("../core/events.zig").Failure = .{};
        try @import("../core/db.zig").save(f.db.app, arena, .{ .record = origin.record }, &failure);
    }
}

pub fn originCount(comptime expected: usize) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            const r = try @import("../core/record_query.zig").findRecordById(f.db.app, e.arena, try f.db.collection("nologin"), "dc49k6jgejn40h3");
            if (expected == 0) try std.testing.expect(try @import("../tools/security/bcrypt.zig").verify(f.db.app.io(), "123456789", r.getRaw("password").password.hash));
            const devices = try @import("../core/auth_origin_query.zig").findAllByRecord(f.db.app, e.arena, r);
            try std.testing.expect(devices.len == expected);
        }
    }.check;
}

const Mail = struct {
    count: usize = 0,
    recipient: Bytes = "",
    html: Bytes = "",
    const events = @import("../core/events.zig");

    fn capture(ptr: ?*anyopaque, event: *events.MailerEvent, _: *events.MailerHook.Chain) anyerror!void {
        // The scenario supplies its Mail here. Stopping the chain prevents real delivery.
        const mail: *Mail = @ptrCast(@alignCast(ptr orelse return error.MissingMailer));
        mail.count += 1;
        if (event.message.to.len == 1) mail.recipient = event.message.to[0].address;
        mail.html = event.message.html;
    }
};

pub fn sent(comptime content: Bytes) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, _: *Event) anyerror!void {
            const mail = f.mail orelse return error.MissingMailer;
            try std.testing.expect(mail.count == 1);
            try std.testing.expectEqualStrings("test@example.com", mail.recipient);
            try std.testing.expect(std.mem.find(u8, mail.html, content) != null);
        }
    }.check;
}

pub fn addIndex(f: Fixture) anyerror!void {
    const arena = f.db.arena.allocator();
    const c = try @import("../core/collections.zig").findByNameOrId(f.db.app, arena, "demo1");
    try c.addIndex(arena, "exist_test", false, "updated", "");
    try saveCollection(f, c);
}

pub fn providers(f: Fixture) anyerror!void {
    const items = (try f.db.collection("users")).auth.oauth2.providers;
    try std.testing.expect(items.len == 2);
    try std.testing.expectEqualStrings("gitlab", items[0].name);
    try std.testing.expectEqualStrings("google", items[1].name);
}

pub fn checkSchema(comptime name: Bytes, comptime indexes: bool) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            var lease = try f.db.app.reader();
            defer lease.release();
            const sql = if (indexes) "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='" ++ name ++ "' AND sql IS NOT NULL ORDER BY name" else "SELECT name FROM sqlite_master WHERE type='table' AND name='" ++ name ++ "'";
            const names = try @import("../db/query_run.zig").column(Bytes, e.arena, lease.connection, .{ .sql = sql });
            try std.testing.expect(names.len == if (indexes) @as(usize, 2) else 1);
            if (indexes) {
                try std.testing.expectEqualStrings("idx_test1", names[0]);
                try std.testing.expectEqualStrings("idx_test2", names[1]);
            }
        }
    }.check;
}

pub fn existingBackup(f: Fixture) anyerror!void {
    var fs = try @import("../core/backup.zig").newFilesystem(f.db.app, f.db.arena.allocator());
    defer fs.close();
    try fs.upload("123", "test");
}

pub fn checkBackup(comptime key: Bytes, comptime deleted: bool) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            var fs = try @import("../core/backup.zig").newFilesystem(f.db.app, e.arena);
            defer fs.close();
            const files = try fs.list(e.arena, "");
            if (deleted) {
                try std.testing.expect(files.len == 3);
                for (files) |file| try std.testing.expect(!std.mem.eql(u8, key, file.key));
            } else {
                try std.testing.expect(files.len == 1);
                if (std.mem.eql(u8, key, "pb_backup_")) {
                    try std.testing.expect(std.mem.startsWith(u8, files[0].key, key));
                } else try std.testing.expectEqualStrings(key, files[0].key);
            }
        }
    }.check;
}

pub fn backupIP(comptime ip: Bytes) *const fn (Fixture) anyerror!void {
    return struct {
        fn setup(f: Fixture) anyerror!void {
            try backups(f);
            const app = f.db.app;
            const arena = f.db.arena.allocator();
            var settings = try @import("../core/settings_query.zig").cloneCurrent(app, arena);
            settings.trusted_proxy.headers = &.{"x-test-ip"};
            settings.superuser_ips = &.{ip};
            var failure: @import("../core/events.zig").Failure = .{};
            try @import("../core/settings_query.zig").save(app, arena, &settings, &failure);
        }
    }.setup;
}

/// Removes every superuser but one.
pub fn lastSuperuser(f: Fixture) anyerror!void {
    const arena = f.db.arena.allocator();
    const c = try f.db.collection("_superusers");
    for (try @import("../core/record_query.zig").findAllRecords(f.db.app, arena, c, &.{})) |record| {
        if (std.mem.eql(u8, record.id, "sywbhecnh46rhm0")) continue;
        var failure: @import("../core/events.zig").Failure = .{};
        try @import("../core/db.zig").delete(f.db.app, arena, .{ .record = record }, &failure);
    }
}

const Stubbed = struct {
    /// The owner: its collection, email and the start of the ids.
    collection: Bytes,
    email: Bytes,
    prefix: Bytes,
    /// Milliseconds before now.
    ages: []const i64,
    methods: []const Bytes = &.{},
};

/// tests.StubOTPRecords and tests.StubMFARecords: rows of `name` with the given ages.
fn stubProxies(comptime T: type, f: Fixture, owners: []const Stubbed, comptime fill: fn (T, Stubbed, usize) anyerror!void) !void {
    const app = f.db.app;
    const arena = f.db.arena.allocator();
    const now = @import("../tools/types/DateTime.zig").now(app.io());
    for (owners) |owner| {
        const record = try @import("../core/record_query.zig").findAuthRecordByEmail(app, arena, try f.db.collection(owner.collection), owner.email);
        for (owner.ages, 0..) |age, i| {
            const m = try T.init(app, arena);
            try m.record.set("id", .{ .text = try arena.print("{s}_{d}", .{ owner.prefix, i }) });
            try m.setRecordRef(record.id);
            try m.setCollectionRef(record.collection.id);
            try fill(m, owner, i);
            try m.record.setRaw("created", .{ .date = now.add(-age * std.time.ns_per_ms) });
            var failure: @import("../core/events.zig").Failure = .{};
            try @import("../core/db.zig").saveNoValidate(app, arena, .{ .record = m.record }, &failure);
        }
    }
}

const hour = 3_600_000;

pub fn stubOtps(f: Fixture) anyerror!void {
    const Otp = @import("../core/otp_model.zig").Otp;
    try stubProxies(Otp, f, &.{
        .{ .collection = "_superusers", .email = "test2@example.com", .prefix = "superuser2", .ages = &.{ 0, 1, hour, 2, hour + 1 } },
        .{ .collection = "_superusers", .email = "test3@example.com", .prefix = "superuser3", .ages = &.{ 3, 120_000 } },
        .{ .collection = "users", .email = "test@example.com", .prefix = "user1", .ages = &.{hour} },
    }, struct {
        fn fill(otp: Otp, _: Stubbed, _: usize) anyerror!void {
            try otp.setPassword("test123");
        }
    }.fill);
}

pub fn stubMfas(f: Fixture) anyerror!void {
    const Mfa = @import("../core/mfa_model.zig").Mfa;
    try stubProxies(Mfa, f, &.{
        .{ .collection = "_superusers", .email = "test2@example.com", .prefix = "superuser2", .ages = &.{ 0, hour, 120_000, 1, hour + 1 }, .methods = &.{ "otp", "otp", "password", "password", "oauth2" } },
        .{ .collection = "_superusers", .email = "test3@example.com", .prefix = "superuser3", .ages = &.{ 3, 180_000 }, .methods = &.{ "oauth2", "password" } },
        .{ .collection = "users", .email = "test@example.com", .prefix = "user1", .ages = &.{hour}, .methods = &.{"oauth2"} },
    }, struct {
        fn fill(m: Mfa, owner: Stubbed, i: usize) anyerror!void {
            try m.setMethod(owner.methods[i]);
        }
    }.fill);
}
