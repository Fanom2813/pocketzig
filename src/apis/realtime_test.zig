// Ported from: apis/realtime_test.go (the RecordProxy case of TestRealtimeRecordResolve has no counterpart:
// there are no record proxies)
const std = @import("std");
const testing = std.testing;
const realtime = @import("realtime.zig");
const hooks = @import("request_hooks.zig");
const scenarios = @import("testing.zig");
const Scenario = scenarios.ApiScenario;
const Fixture = scenarios.Fixture;
const TestApp = @import("../core/test_app.zig").TestApp;
const App = @import("../core/App.zig");
const Record = @import("../core/Record.zig");
const Collection = @import("../core/Collection.zig");
const collections = @import("../core/collections.zig");
const records = @import("../core/record_query.zig");
const db = @import("../core/db.zig");
const events = @import("../core/events.zig");
const expression = @import("../db/expression.zig");
const Client = @import("../tools/subscriptions/Client.zig");
const Hook = @import("../tools/hook.zig").Hook;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

// ---------------------------------------------------------------- connect

/// Binds the routes, and ends a connection as soon as nothing waits to be sent.
fn bound(f: Fixture) anyerror!void {
    try realtime.bindEvents(f.db.app);
    _ = try f.hooks.on_realtime_connect_request.bind(.{ .call = struct {
        fn call(_: ?*anyopaque, e: *hooks.RealtimeConnect, chain: *Hook(hooks.RealtimeConnect).Chain) anyerror!void {
            e.idle_timeout = .zero;
            try chain.next();
        }
    }.call });
}

fn noClients(f: Fixture, _: *@import("../tools/router/Event.zig")) anyerror!void {
    try testing.expectEqual(0, f.db.app.shared.subscriptions.totalClients());
}

test "TestRealtimeConnect" {
    try (Scenario{
        .name = "connect",
        .method = "GET",
        .url = "/api/realtime",
        .headers = &.{.{ .key = "x-test-ip", .value = "127.0.0.2" }},
        .expected_status = 200,
        .expected_content = &.{ "id:", "event:PB_CONNECT", "data:{\"clientId\":" },
        .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRealtimeConnectRequest", .count = 1 }, .{ .name = "OnRealtimeMessageSend", .count = 1 } },
        .before = struct {
            fn change(s: *@import("../core/settings_model.zig").Settings) void {
                s.trusted_proxy.headers = &.{"x-test-ip"};
            }
            fn before(f: Fixture) anyerror!void {
                try bound(f);
                var copy = try @import("../core/settings_query.zig").cloneCurrent(f.db.app, f.db.arena.allocator());
                change(&copy);
                f.db.app.shared.settings.publish(testing.io, try @import("../core/settings_model.zig").Snapshot.create(f.db.app.shared.gpa, &copy));
                _ = try f.hooks.on_realtime_connect_request.bind(.{ .call = struct {
                    fn call(_: ?*anyopaque, e: *hooks.RealtimeConnect, chain: *Hook(hooks.RealtimeConnect).Chain) anyerror!void {
                        const ip = try realtime.ipOf(e.client, e.api.event.arena) orelse return error.NoIp;
                        if (!std.mem.eql(u8, ip, "127.0.0.2")) return error.WrongIp;
                        try chain.next();
                    }
                }.call });
            }
        }.before,
        .after = noClients,
    }).run();

    try (Scenario{
        .name = "PB_CONNECT interrupt",
        .method = "GET",
        .url = "/api/realtime",
        .expected_status = 200,
        .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRealtimeConnectRequest", .count = 1 }, .{ .name = "OnRealtimeMessageSend", .count = 1 } },
        .before = struct {
            fn before(f: Fixture) anyerror!void {
                try bound(f);
                _ = try f.db.app.hooks().on_realtime_message_send.bind(.{ .call = struct {
                    fn call(_: ?*anyopaque, e: *events.RealtimeMessageEvent, chain: *events.RealtimeMessageHook.Chain) anyerror!void {
                        if (std.mem.eql(u8, e.message.name, "PB_CONNECT")) return error.ConnectError;
                        try chain.next();
                    }
                }.call });
            }
        }.before,
        .after = noClients,
    }).run();

    try (Scenario{
        .name = "Skipping/ignoring messages",
        .method = "GET",
        .url = "/api/realtime",
        .expected_status = 200,
        .expected_events = &.{ .{ .name = "*", .count = 0 }, .{ .name = "OnRealtimeConnectRequest", .count = 1 }, .{ .name = "OnRealtimeMessageSend", .count = 1 } },
        .before = struct {
            fn before(f: Fixture) anyerror!void {
                try bound(f);
                _ = try f.db.app.hooks().on_realtime_message_send.bind(.{ .call = struct {
                    fn call(_: ?*anyopaque, _: *events.RealtimeMessageEvent, _: *events.RealtimeMessageHook.Chain) anyerror!void {}
                }.call });
            }
        }.before,
        .after = noClients,
    }).run();
}

// ---------------------------------------------------------------- subscribe

/// The client of the running subscribe scenario, which its hooks can not be given.
var subscriber: *Client = undefined;
/// Whom `prepare` signs it in as.
var signed_in: ?Bytes = null;

fn authRecord(app: App, arena: Allocator, collection_name: Bytes, email: Bytes) !*Record {
    const collection = try collections.findByNameOrId(app, arena, collection_name);
    return records.findAuthRecordByEmail(app, arena, collection, email);
}

fn prepare(f: Fixture) anyerror!void {
    try bound(f);
    const app = f.db.app;
    try subscriber.subscribe(&.{"test0"});
    if (signed_in) |email| try realtime.setAuth(app, subscriber, try authRecord(app, f.db.arena.allocator(), "users", email));
    try app.shared.subscriptions.register(subscriber);
}

fn expectTopics(comptime expected: []const Bytes) *const fn (Fixture, *@import("../tools/router/Event.zig")) anyerror!void {
    return struct {
        fn after(f: Fixture, _: *@import("../tools/router/Event.zig")) anyerror!void {
            const list = try subscriber.subscriptions(f.db.arena.allocator(), &.{});
            try testing.expectEqual(expected.len, list.len);
            for (expected) |topic| try testing.expect(subscriber.hasSubscription(topic));
        }
    }.after;
}

fn expectAuth(comptime superuser: bool) *const fn (Fixture, *@import("../tools/router/Event.zig")) anyerror!void {
    return struct {
        fn after(_: Fixture, _: *@import("../tools/router/Event.zig")) anyerror!void {
            const held = realtime.authOf(subscriber) orelse return error.NoAuth;
            defer held.value.release();
            if (superuser) try testing.expectEqualStrings("_superusers", held.auth.record.collection.name);
        }
    }.after;
}

const superuser_token = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY";
const user_token = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo";

fn post(name: Bytes, body: Bytes, status: u10) Scenario {
    return .{ .name = name, .method = "POST", .url = "/api/realtime", .body = body, .expected_status = status, .expected_events = &.{.{ .name = "*", .count = 0 }} };
}

const subscribed = &[_]std.meta.Child(@FieldType(Scenario, "expected_events")){ .{ .name = "*", .count = 0 }, .{ .name = "OnRealtimeSubscribeRequest", .count = 1 } };

/// Runs one scenario with a client of its own; "CLIENT" in the body is its id.
fn run(arena: Allocator, scenario: Scenario, email: ?Bytes) !void {
    subscriber = try Client.create(testing.allocator, testing.io);
    defer subscriber.release();
    signed_in = email;
    var s = scenario;
    s.body = try std.mem.replaceOwned(u8, arena, s.body, "CLIENT", subscriber.id());
    s.before = prepare;
    try s.run();
}

/// `"0","1",…` of `count` topics.
fn topics(arena: Allocator, count: usize) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (0..count) |i| try out.writer.print("{s}\"{d}\"", .{ if (i == 0) "" else ",", i });
    return out.written();
}

fn many(_: Fixture, _: *@import("../tools/router/Event.zig")) anyerror!void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(1000, (try subscriber.subscriptions(arena.allocator(), &.{})).len);
    try testing.expect(!subscriber.hasSubscription("test0"));
}

test "TestRealtimeSubscribe" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const two = "{\"clientId\":\"CLIENT\",\"subscriptions\":[\"test1\", \"test2\"]}";
    const no_data: []const Bytes = &.{"\"data\":{}"};

    var s = post("missing client", "{\"clientId\":\"missing\",\"subscriptions\":[\"test1\", \"test2\"]}", 404);
    s.expected_content = no_data;
    try run(a, s, null);

    s = post("empty data", "{}", 400);
    s.expected_content = &.{ "\"data\":{", "\"clientId\":{\"code\":\"validation_required" };
    s.not_expected_content = &.{"\"subscriptions\""};
    try run(a, s, null);

    s = post("invalid subscriptions limit", try a.print("{{\"clientId\":\"CLIENT\",\"subscriptions\":[{s}]}}", .{try topics(a, 1001)}), 400);
    s.expected_content = &.{ "\"data\":{", "\"subscriptions\":{\"code\":\"validation_length_too_long\"" };
    try run(a, s, null);

    s = post("valid subscriptions limit", try a.print("{{\"clientId\":\"CLIENT\",\"subscriptions\":[{s}]}}", .{try topics(a, 1000)}), 204);
    s.expected_events = subscribed;
    s.after = many;
    try run(a, s, null);

    const long: [2501]u8 = @splat('a');
    s = post("invalid topic length", try a.print("{{\"clientId\":\"CLIENT\",\"subscriptions\":[\"abc\", \"{s}\"]}}", .{&long}), 400);
    s.expected_content = &.{ "\"data\":{", "\"subscriptions\":{\"1\":{\"code\":\"validation_length_too_long\"" };
    try run(a, s, null);

    s = post("different IP", "{\"clientId\":\"CLIENT\",\"subscriptions\":[\"test\"]}", 204);
    s.headers = &.{.{ .key = "x-test-ip", .value = "127.0.0.2" }};
    s.expected_events = subscribed;
    s.after = expectTopics(&.{"test"});
    try run(a, s, null);

    s = post("valid topic length", try a.print("{{\"clientId\":\"CLIENT\",\"subscriptions\":[\"abc\", \"{s}\"]}}", .{long[0..2500]}), 204);
    s.expected_events = subscribed;
    s.after = expectTopics(&.{ "abc", long[0..2500] });
    try run(a, s, null);

    s = post("empty subscriptions", "{\"clientId\":\"CLIENT\",\"subscriptions\":[]}", 204);
    s.expected_events = subscribed;
    s.after = expectTopics(&.{});
    try run(a, s, null);

    s = post("2 new subscriptions", two, 204);
    s.expected_events = subscribed;
    s.after = expectTopics(&.{ "test1", "test2" });
    try run(a, s, null);

    s = post("guest -> authorized superuser", two, 204);
    s.headers = &.{.{ .key = "Authorization", .value = superuser_token }};
    s.expected_events = subscribed;
    s.after = expectAuth(true);
    try run(a, s, null);

    s = post("guest -> authorized regular auth record", two, 204);
    s.headers = &.{.{ .key = "Authorization", .value = user_token }};
    s.expected_events = subscribed;
    s.after = expectAuth(false);
    try run(a, s, null);

    s = post("same auth", two, 204);
    s.headers = &.{.{ .key = "Authorization", .value = user_token }};
    s.expected_events = subscribed;
    s.after = expectAuth(false);
    try run(a, s, "test@example.com");

    s = post("mismatched auth", two, 403);
    s.headers = &.{.{ .key = "Authorization", .value = user_token }};
    s.expected_content = no_data;
    s.expected_events = &.{};
    s.after = expectAuth(false);
    try run(a, s, "test2@example.com");

    s = post("unauthorized client", two, 403);
    s.expected_content = no_data;
    s.after = expectAuth(false);
    try run(a, s, "test2@example.com");
}

// ---------------------------------------------------------------- what records do

const Env = struct {
    t: TestApp,
    arena: std.heap.ArenaAllocator,
    failure: events.Failure = .{},

    fn init() !Env {
        var env: Env = .{ .t = try TestApp.init(), .arena = .init(testing.allocator) };
        errdefer env.deinit();
        try realtime.bindEvents(env.t.app);
        return env;
    }

    fn deinit(env: *Env) void {
        env.t.deinit();
        env.arena.deinit();
    }

    fn a(env: *Env) Allocator {
        return env.arena.allocator();
    }

    fn save(env: *Env, model: events.Model) !void {
        try db.save(env.t.app, env.a(), model, &env.failure);
    }

    fn delete(env: *Env, model: events.Model) !void {
        try db.delete(env.t.app, env.a(), model, &env.failure);
    }

    fn user(env: *Env, email: Bytes) !*Record {
        return authRecord(env.t.app, env.a(), "users", email);
    }

    /// A registered client, signed in as `auth`. The broker releases it with the app.
    fn client(env: *Env, auth: ?*const Record, subscriptions: []const Bytes) !*Client {
        const c = try Client.create(testing.allocator, testing.io);
        defer c.release();
        try c.subscribe(subscriptions);
        try realtime.setAuth(env.t.app, c, auth);
        try env.t.app.shared.subscriptions.register(c);
        return c;
    }

    /// The data of the messages that wait, in `arena`.
    fn received(env: *Env, c: *Client) ![]const Bytes {
        var list: std.ArrayList(Bytes) = .empty;
        while (true) {
            const next = c.receive(.{ .duration = .{ .raw = .zero, .clock = .awake } }) catch break;
            const message = next orelse break;
            defer message.release();
            try list.append(env.a(), try env.a().dupe(u8, message.data));
        }
        return list.items;
    }

    fn triggerDeleted(env: *Env, model: events.Model) !void {
        var event: events.ModelEvent = .{ .app = env.t.app, .arena = env.a(), .model = model, .type = .delete, .failure = &env.failure };
        const End = struct {
            fn call(_: void, _: *events.ModelEvent) anyerror!void {}
        };
        try events.trigger(&env.t.app.hooks().on_model_after_delete_success, env.a(), &event, &.{}, {}, End.call);
    }
};

/// The id of the auth record of the client, or null for a guest.
fn authId(arena: Allocator, c: *Client) !?Bytes {
    const held = realtime.authOf(c) orelse return null;
    defer held.value.release();
    return try arena.dupe(u8, held.auth.record.id);
}

test "TestRealtimeAuthRecordDeleteEvent" {
    var env: Env = try .init();
    defer env.deinit();
    const first = try env.user("test@example.com");
    const second = try env.user("test2@example.com");
    const c1 = try env.client(first, &.{});
    const c2 = try env.client(first, &.{});
    const c3 = try env.client(second, &.{});
    try env.triggerDeleted(.{ .record = first });
    try testing.expectEqual(3, env.t.app.shared.subscriptions.totalClients());
    try testing.expectEqual(null, try authId(env.a(), c1));
    try testing.expectEqual(null, try authId(env.a(), c2));
    try testing.expectEqualStrings(second.id, (try authId(env.a(), c3)).?);
}

test "TestRealtimeAuthRecordUpdateEvent" {
    var env: Env = try .init();
    defer env.deinit();
    const c = try env.client(try env.user("test@example.com"), &.{});
    const again = try env.user("test@example.com");
    try again.set("name", .{ .text = "test_new_name" });
    try env.save(.{ .record = again });
    const held = realtime.authOf(c) orelse return error.NoAuth;
    defer held.value.release();
    try testing.expectEqualStrings("test_new_name", held.auth.record.getString("name") catch return error.NoName);
}

test "TestRealtimeRecordHiddenFields" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    var c = try Collection.init(a, testing.io, "base", "test_realtime", "");
    c.list_rule = "@request.auth.id != ''";
    try c.fields.add(a, .{ .text = .{ .name = "public" } });
    try c.fields.add(a, .{ .text = .{ .name = "hidden", .hidden = true } });
    try env.save(.{ .collection = &c });
    const topic = [_]Bytes{"test_realtime/*"};

    const guest = try env.client(null, &topic);
    const regular = try env.client(try env.user("test@example.com"), &topic);
    const superuser = try env.client(try authRecord(env.t.app, a, "_superusers", "test@example.com"), &topic);
    // Two of the same user: enriched once for both.
    const second = try env.client(try env.user("test@example.com"), &topic);

    var calls: usize = 0;
    _ = try env.t.app.hooks().on_record_enrich.bind(.{
        .ctx = &calls,
        .call = struct {
            fn call(ctx: ?*anyopaque, _: *events.RecordEnrichEvent, chain: *events.RecordEnrichHook.Chain) anyerror!void {
                // Bound just below with this pointer.
                const count: *usize = @ptrCast(@alignCast(ctx orelse return error.MissingCounter));
                count.* += 1;
                try chain.next();
            }
        }.call,
    });

    const record = try Record.init(a, testing.io, try collections.findByNameOrId(env.t.app, a, "test_realtime"));
    try record.set("public", .{ .text = "test1" });
    try record.set("hidden", .{ .text = "test2" });
    try env.save(.{ .record = record });

    try testing.expectEqual(2, calls);
    const of_regular = try env.received(regular);
    const of_superuser = try env.received(superuser);
    try testing.expectEqual(1, of_regular.len);
    try testing.expectEqual(1, of_superuser.len);
    try testing.expect(std.mem.find(u8, of_regular[0], "\"public\":") != null);
    try testing.expect(std.mem.find(u8, of_regular[0], "\"hidden\":") == null);
    try testing.expect(std.mem.find(u8, of_superuser[0], "\"public\":") != null);
    try testing.expect(std.mem.find(u8, of_superuser[0], "\"hidden\":") != null);
    try testing.expectEqualStrings(of_regular[0], (try env.received(second))[0]);
    try testing.expectEqual(0, (try env.received(guest)).len);
}

test "filter, fields and expand of a subscription" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    var c = try Collection.init(a, testing.io, "base", "notes", "");
    c.list_rule = "";
    try c.fields.add(a, .{ .text = .{ .name = "title" } });
    try env.save(.{ .collection = &c });

    const match = try env.client(null, &.{"notes/*?options={\"query\":{\"filter\":\"title='a'\",\"fields\":\"title\"}}"});
    const other = try env.client(null, &.{"notes/*?options={\"query\":{\"filter\":\"title='b'\"}}"});
    // Only superusers may filter by these.
    const forbidden = try env.client(null, &.{"notes/*?options={\"query\":{\"filter\":\"@request.method='GET'\"}}"});

    const record = try Record.init(a, testing.io, try collections.findByNameOrId(env.t.app, a, "notes"));
    try record.set("title", .{ .text = "a" });
    try env.save(.{ .record = record });

    const got = try env.received(match);
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("{\"record\":{\"title\":\"a\"},\"action\":\"create\"}", got[0]);
    try testing.expectEqual(0, (try env.received(other)).len);
    try testing.expectEqual(0, (try env.received(forbidden)).len);
}

test "TestRealtimeAuthRecordUnsetOnTokenKeyRefresh" {
    var env: Env = try .init();
    defer env.deinit();
    const c = try env.client(try env.user("test@example.com"), &.{});
    const again = try env.user("test@example.com");
    try again.refreshTokenKey();
    try env.save(.{ .record = again });
    try testing.expectEqual(null, try authId(env.a(), c));
}

const ThreeClients = struct {
    first: *Client,
    second: *Client,
    third: *Client,

    fn init(env: *Env) !ThreeClients {
        const user = try env.user("test@example.com");
        return .{
            .first = try env.client(user, &.{}),
            .second = try env.client(user, &.{}),
            .third = try env.client(try authRecord(env.t.app, env.a(), "clients", "test@example.com"), &.{}),
        };
    }

    fn expectUsersUnset(three: ThreeClients, env: *Env) !void {
        try testing.expectEqual(null, try authId(env.a(), three.first));
        try testing.expectEqual(null, try authId(env.a(), three.second));
        try testing.expect(try authId(env.a(), three.third) != null);
    }
};

test "TestRealtimeAuthRecordUnsetOnCollectionSecretChange" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    const users = try collections.findByNameOrId(env.t.app, a, "users");
    const clients = try collections.findByNameOrId(env.t.app, a, "clients");
    const three: ThreeClients = try .init(&env);
    const secret: [30]u8 = @splat('a');
    users.auth.auth_token.secret = &secret;
    try env.save(.{ .collection = users });
    // Another change keeps the states.
    clients.list_rule = null;
    try env.save(.{ .collection = clients });
    try three.expectUsersUnset(&env);
}

test "TestRealtimeAuthRecordUnsetOnCollectionDelete" {
    var env: Env = try .init();
    defer env.deinit();
    const users = try collections.findByNameOrId(env.t.app, env.a(), "users");
    const three: ThreeClients = try .init(&env);
    // Only the event, so that no constraint is checked.
    var event: events.CollectionEvent = .{ .app = env.t.app, .arena = env.a(), .collection = users, .type = .delete, .failure = &env.failure };
    const End = struct {
        fn call(_: void, _: *events.CollectionEvent) anyerror!void {}
    };
    try events.trigger(&env.t.app.hooks().on_collection_after_delete_success, env.a(), &event, &.{}, {}, End.call);
    try three.expectUsersUnset(&env);
}

/// A model of its own on the table of a collection.
const Custom = struct {
    table: Bytes,
    id: Bytes,
    saved: Bytes,
    column: Bytes,
    value: Bytes,

    pub fn tableName(m: *Custom) Bytes {
        return m.table;
    }
    pub fn pk(m: *Custom) Bytes {
        return m.id;
    }
    pub fn lastSavedPk(m: *Custom) Bytes {
        return m.saved;
    }
    pub fn markAsNew(m: *Custom) void {
        m.saved = "";
    }
    pub fn markAsNotNew(m: *Custom) void {
        m.saved = m.id;
    }
    pub fn dbExport(m: *Custom, _: App, arena: Allocator) anyerror![]const expression.Field {
        return arena.dupe(expression.Field, &.{ expression.field("id", m.id), expression.field(m.column, m.value) });
    }

    fn model(m: *Custom) events.Model {
        return .{ .custom = .from(m) };
    }
};

test "TestRealtimeCustomAuthModelDeleteEvent" {
    var env: Env = try .init();
    defer env.deinit();
    const first = try env.user("test@example.com");
    const second = try env.user("test2@example.com");
    const c1 = try env.client(first, &.{});
    const c2 = try env.client(first, &.{});
    const c3 = try env.client(second, &.{});
    var custom: Custom = .{ .table = "users", .id = first.id, .saved = first.id, .column = "email", .value = "test@example.com" };
    try env.delete(custom.model());
    try testing.expectEqual(3, env.t.app.shared.subscriptions.totalClients());
    try testing.expectEqual(null, try authId(env.a(), c1));
    try testing.expectEqual(null, try authId(env.a(), c2));
    try testing.expectEqualStrings(second.id, (try authId(env.a(), c3)).?);
}

test "TestRealtimeCustomAuthModelUpdateEvent" {
    var env: Env = try .init();
    defer env.deinit();
    const user = try env.user("test@example.com");
    const c = try env.client(user, &.{});
    var custom: Custom = .{ .table = "users", .id = user.id, .saved = user.id, .column = "email", .value = "new@example.com" };
    try env.save(custom.model());
    const held = realtime.authOf(c) orelse return error.NoAuth;
    defer held.value.release();
    try testing.expectEqualStrings("new@example.com", try held.auth.record.getString("email"));
}

const Change = enum { record, custom };

fn resolve(change: Change) !void {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.a();
    const name = "realtime_test_collection";
    const id = "abcdefgh1234567";
    var c = try Collection.init(a, testing.io, "base", name, "");
    try c.fields.add(a, .{ .autodate = .{ .name = "created", .on_create = true, .on_update = true } });
    c.list_rule = "";
    c.view_rule = "";
    try env.save(.{ .collection = &c });

    const gone = try env.client(null, &.{name ++ "/*"});
    gone.discard();
    const all = try env.client(null, &.{name ++ "/*"});
    const one = try env.client(null, &.{name ++ "/" ++ id});
    const elsewhere = try env.client(null, &.{"demo1/*"});

    switch (change) {
        .record => {
            const record = try Record.init(a, testing.io, try collections.findByNameOrId(env.t.app, a, name));
            try record.set("id", .{ .text = id });
            try env.save(.{ .record = record });
            try env.save(.{ .record = record });
            try env.delete(.{ .record = record });
        },
        .custom => {
            var custom: Custom = .{ .table = name, .id = id, .saved = "", .column = "created", .value = "" };
            try env.save(custom.model());
            custom.value = "123";
            try env.save(custom.model());
            try env.delete(custom.model());
        },
    }

    for ([_]*Client{ all, one }) |client| {
        const got = try env.received(client);
        try testing.expectEqual(3, got.len);
        for (got, [_]Bytes{ "create", "update", "delete" }) |data, action| {
            try testing.expect(std.mem.endsWith(u8, data, try a.print("\"action\":\"{s}\"}}", .{action})));
        }
    }
    try testing.expectEqual(0, (try env.received(gone)).len);
    try testing.expectEqual(0, (try env.received(elsewhere)).len);
}

test "TestRealtimeRecordResolve" {
    try resolve(.record);
    try resolve(.custom);
}

test "a stop ends the connections" {
    var env: Env = try .init();
    defer env.deinit();
    const c = try env.client(null, &.{});
    var event: events.TerminateEvent = .{ .app = env.t.app, .arena = env.a() };
    const End = struct {
        fn call(_: void, _: *events.TerminateEvent) anyerror!void {}
    };
    try events.trigger(&env.t.app.hooks().on_terminate, env.a(), &event, &.{}, {}, End.call);
    try testing.expect(c.isDiscarded());
}
