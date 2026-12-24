// Ported from: apis/record_auth_with_oauth2_test.go
const std = @import("std");
const scenario = @import("testing.zig");
const Event = @import("../tools/router/Event.zig");
const App = @import("../core/App.zig");
const Record = @import("../core/Record.zig");
const Collection = @import("../core/Collection.zig");
const records = @import("../core/record_query.zig");
const collections = @import("../core/collections.zig");
const external_auths = @import("../core/external_auth_query.zig");
const ExternalAuth = @import("../core/external_auth_model.zig").ExternalAuth;
const core_events = @import("../core/events.zig");
const db = @import("../core/db.zig");
const oauth2 = @import("../tools/auth/auth.zig");
const http = @import("../tools/net/client.zig");
const bcrypt = @import("../tools/security/bcrypt.zig");
const dbutils = @import("../tools/dbutils.zig");
const sign_in = @import("record_auth_events.zig");
const Hooks = @import("request_hooks.zig").Hooks;
const Bytes = []const u8;
const testing = std.testing;
const Fixture = scenario.Fixture;

const old_password = "1234567890";
const apple_key = "@redirect_name_test_code";
/// A 1x1 PNG.
const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
    "\x00\x00\x00\x0bIDAT\x78\x9c\x63\x60\x00\x02\x00\x00\x05\x00\x01\x7a\x5e\xab\x3f\x00\x00\x00\x00IEND\xae\x42\x60\x82";

/// Go's mock provider: what the two endpoints of "test" answer, and the avatar downloads.
const Mock = struct {
    var user: Bytes = "";
    var ctx: u8 = 0;

    fn answer(arena: std.mem.Allocator, status: u16, kind: Bytes, bytes: Bytes) !http.Response {
        const body = try arena.create(std.Io.Reader);
        body.* = .fixed(bytes);
        const headers = try arena.dupe(http.Header, &.{.{ .name = "Content-Type", .value = kind }});
        return .{ .status = status, .headers = headers, .body = body };
    }

    fn api(_: *anyopaque, arena: std.mem.Allocator, request: http.Request) anyerror!http.Response {
        if (std.mem.eql(u8, request.url, "http://mock/token")) return answer(arena, 200, "application/json", "{\"access_token\":\"abc\"}");
        if (std.mem.eql(u8, request.url, "http://mock/user")) return answer(arena, 200, "application/json", user);
        // The avatar must not come through this client.
        return error.UnexpectedRequest;
    }

    /// Refuses internal addresses, like the real one.
    fn safe(_: *anyopaque, arena: std.mem.Allocator, request: http.Request) anyerror!http.Response {
        if (std.mem.startsWith(u8, request.url, "http://127.")) return error.BlockedAddress;
        return answer(arena, 200, "image/png", png);
    }
};

const Setup = struct {
    /// The user the provider answers with.
    user: Bytes = "{\"id\":\"test_id\"}",
    provider: Bytes = "test",
    mapped: ?Collection.OAuth2KnownFields = null,
};

/// Registers the mock and turns the provider on in "users".
fn mock(f: Fixture, o: Setup) !void {
    const app = f.db.app;
    const arena = f.db.arena.allocator();
    Mock.user = o.user;
    oauth2.mock.provider = .{
        .name = o.provider,
        .token_url = "http://mock/token",
        .user_info_url = "http://mock/user",
        .user = .{ .id = "id", .name = "name", .username = "username", .avatar = "avatarUrl", .email = "email" },
    };
    app.shared.http = .{ .ctx = &Mock.ctx, .send = Mock.api };
    app.shared.safe_http = .{ .ctx = &Mock.ctx, .send = Mock.safe };
    const c = try collections.findByNameOrId(app, arena, "users");
    c.auth.mfa.enabled = false;
    c.auth.oauth2.enabled = true;
    c.auth.oauth2.providers = try arena.dupe(Collection.OAuth2ProviderConfig, &.{.{ .name = o.provider, .client_id = "123", .client_secret = "456" }});
    if (o.mapped) |mapped| c.auth.oauth2.mapped_fields = mapped;
    try save(f, .{ .collection = c });
}

fn save(f: Fixture, model: core_events.Model) !void {
    var failure: core_events.Failure = .{};
    try db.save(f.db.app, f.db.arena.allocator(), model, &failure);
}

fn with(comptime o: Setup) *const fn (Fixture) anyerror!void {
    return struct {
        fn setup(f: Fixture) anyerror!void {
            try mock(f, o);
        }
    }.setup;
}

fn byEmail(app: App, arena: std.mem.Allocator, email: Bytes) !*Record {
    return records.findAuthRecordByEmail(app, arena, try collections.findByNameOrId(app, arena, "users"), email);
}

fn passwordIs(app: App, record: *Record, password: Bytes) !bool {
    return bcrypt.verify(app.io(), password, record.getRaw("password").password.hash);
}

fn link(f: Fixture, email: Bytes) !void {
    const app = f.db.app;
    const arena = f.db.arena.allocator();
    const user = try byEmail(app, arena, email);
    const ea = try ExternalAuth.init(app, arena);
    try ea.setCollectionRef(user.collection.id);
    try ea.setRecordRef(user.id);
    try ea.setProvider("test");
    try ea.setProviderId("test_id");
    var failure: core_events.Failure = .{};
    try ea.save(app, arena, &failure);
}

/// The preconditions of Go: the state of the user before the request.
fn expectUser(f: Fixture, email: Bytes, verified: bool) !*Record {
    const app = f.db.app;
    const user = try byEmail(app, f.db.arena.allocator(), email);
    try testing.expect(user.verified() == verified);
    try testing.expect(try passwordIs(app, user, old_password));
    return user;
}

fn otherLinks(f: Fixture, user: *Record) !void {
    for (try external_auths.findAllByRecord(f.db.app, f.db.arena.allocator(), user)) |ea| {
        if (!std.mem.eql(u8, try ea.provider(), "test")) return;
    }
    return error.NoOtherExternalAuth;
}

fn requestContext(_: ?*anyopaque, request: *sign_in.Auth, chain: *@FieldType(Hooks, "on_record_auth_request").Chain) anyerror!void {
    const context = request.api.event.get("infoContext") orelse return error.MissingContext;
    try testing.expectEqualStrings("oauth2", context.string);
    try chain.next();
}

fn linkedUnverified(f: Fixture) anyerror!void {
    const user = try expectUser(f, "test@example.com", false);
    try mock(f, .{});
    try link(f, "test@example.com");
    try otherLinks(f, user);
    _ = try f.hooks.on_record_auth_request.bind(.{ .call = requestContext });
}

fn linkedVerified(f: Fixture) anyerror!void {
    _ = try expectUser(f, "test2@example.com", true);
    try mock(f, .{});
    try link(f, "test2@example.com");
}

fn emailUnverified(f: Fixture) anyerror!void {
    const user = try expectUser(f, "test@example.com", false);
    try otherLinks(f, user);
    try mock(f, .{ .user = "{\"id\":\"test_id\",\"email\":\"test@example.com\"}" });
}

fn emailVerified(f: Fixture) anyerror!void {
    const user = try expectUser(f, "test3@example.com", true);
    try otherLinks(f, user);
    try mock(f, .{ .user = "{\"id\":\"test_id\",\"email\":\"test3@example.com\"}" });
}

fn fallback(comptime user: Bytes) *const fn (Fixture) anyerror!void {
    return struct {
        fn setup(f: Fixture) anyerror!void {
            _ = try expectUser(f, "test@example.com", false);
            try mock(f, .{ .user = user });
        }
    }.setup;
}

fn withoutEmail(f: Fixture) anyerror!void {
    const user = try expectUser(f, "test@example.com", false);
    const token_key = try f.db.arena.allocator().dupe(u8, try user.getString("tokenKey"));
    try user.set("email", .{ .text = "" });
    try save(f, .{ .record = user });
    // The change of the email made a new key; the token of the request needs the old one.
    try user.set("tokenKey", .{ .text = token_key });
    try save(f, .{ .record = user });
    try mock(f, .{ .user = "{\"id\":\"test_id\",\"email\":\"test_oauth2@example.com\"}" });
}

fn duplicatedUsername(f: Fixture) anyerror!void {
    const arena = f.db.arena.allocator();
    const c = try collections.findByNameOrId(f.db.app, arena, "users");
    const index = try dbutils.findSingleColumnUniqueIndex(arena, c.indexes.items, "username") orelse return error.MissingIndex;
    try c.addIndex(arena, index.index_name, true, "`username` COLLATE nocase", index.where);
    try save(f, .{ .collection = c });
    try mock(f, .{ .user = mapped_user ++ "\"tESt2_username\",\"name\":\"oauth2_name\"}", .mapped = .{ .username = "username" } });
}

fn storeName(comptime provider: Bytes) *const fn (Fixture) anyerror!void {
    return struct {
        fn setup(f: Fixture) anyerror!void {
            try mock(f, .{ .provider = provider });
            const app = f.db.app;
            const now = std.Io.Timestamp.now(app.io(), .real).toNanoseconds();
            try app.shared.marks.put(app.shared.gpa, app.io(), apple_key, "test_store_name", now, now + std.time.ns_per_min);
        }
    }.setup;
}

fn storedName(comptime kept: bool) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            const app = f.db.app;
            const now = std.Io.Timestamp.now(app.io(), .real).toNanoseconds();
            try testing.expect((try app.shared.marks.get(app.io(), e.arena, apple_key, now) != null) == kept);
        }
    }.check;
}

fn linkedWithTx(f: Fixture) anyerror!void {
    _ = try byEmail(f.db.app, f.db.arena.allocator(), "test@example.com");
    try mock(f, .{});
    try link(f, "test@example.com");
    try scenario.rollback("on_record_auth_with_oauth2_request")(f);
}

/// What Go checks after the sign in of an existing user.
const After = struct {
    email: Bytes,
    password_kept: bool,
    name: ?Bytes = null,
    /// The only link left is the one of this sign in.
    only_link: bool = false,
    /// The link of this sign in is added to the others.
    added_link: bool = false,
};

fn after(comptime want: After) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn check(f: Fixture, e: *Event) anyerror!void {
            const app = f.db.app;
            const user = try byEmail(app, e.arena, want.email);
            if (want.name) |name| try testing.expectEqualStrings(name, try user.getString("name"));
            try testing.expect(try passwordIs(app, user, old_password) == want.password_kept);
            const devices = try @import("../core/auth_origin_query.zig").findAllByRecord(app, e.arena, user);
            try testing.expectEqual(1, devices.len);
            const links = try external_auths.findAllByRecord(app, e.arena, user);
            if (want.only_link) {
                try testing.expectEqual(1, links.len);
                try testing.expectEqualStrings("test", try links[0].provider());
                try testing.expectEqualStrings("test_id", try links[0].providerId());
                try testing.expectEqualStrings(user.id, try links[0].recordRef());
                try testing.expectEqualStrings(user.collection.id, try links[0].collectionRef());
            }
            if (want.added_link) {
                try testing.expect(links.len > 1);
                for (links) |ea| {
                    if (std.mem.eql(u8, try ea.provider(), "test")) break;
                } else return error.MissingExternalAuth;
            }
        }
    }.check;
}

fn createdPassword(f: Fixture, e: *Event) anyerror!void {
    const app = f.db.app;
    const c = try collections.findByNameOrId(app, e.arena, "users");
    const user = try records.findFirstRecordByData(app, e.arena, c, "username", .{ .text = "test_username" });
    try testing.expect(try passwordIs(app, user, "1234567890"));
}

const mapped_user = "{\"id\":\"oauth2_id\",\"email\":\"oauth2@example.com\",\"username\":";
/// Username is ignored because of the explicit submitted value.
const file_mapping: Collection.OAuth2KnownFields = .{ .username = "name", .id = "username", .avatar_url = "avatar" };

fn rateRule(comptime rules: []const @import("../core/settings_model.zig").RateLimitRule) *const fn (Fixture) anyerror!void {
    return scenario.rate(rules);
}

test "TestRecordAuthWithOAuth2" {
    // The mock outlives the scenario that registers it.
    defer oauth2.mock.provider = null;
    const cases = [_]scenario.ApiScenario{
        .{
            .name = "disabled OAuth2 auth",
            .method = "POST",
            .url = "/api/collections/nologin/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\":     \"test\",\n\t\t\t\t\"code\":         \"123\",\n\t\t\t\t\"codeVerifier\": \"456\",\n\t\t\t\t\"redirectURL\":  \"https://example.com\"\n\t\t\t}",
            .expected_status = 403,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "invalid body",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\"provider\"",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "trigger form validations (missing provider)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"missing\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"provider\":", "\"code\":" },
            .not_expected_content = &.{ "\"codeVerifier\":", "\"redirectURL\":" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "trigger form validations (existing but disabled provider)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"apple\"\n\t\t\t}",
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"provider\":", "\"code\":" },
            .not_expected_content = &.{ "\"codeVerifier\":", "\"redirectURL\":" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "existing linked OAuth2 (unverified user)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\",\n\t\t\t\t\"createData\": {\n\t\t\t\t\t\"name\": \"test_new\"\n\t\t\t\t}\n\t\t\t}",
            .headers = &.{.{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6Im9hcDY0MGNvdDR5cnUycyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.GfJo6EHIobgas_AXt-M-tj5IoQendPnrkMSe9ExuSEY" }},
            .before = linkedUnverified,
            .after = after(.{ .email = "test@example.com", .password_kept = false, .name = "test1", .only_link = true }),
            .expected_status = 200,
            .expected_content = &.{ "\"record\":{", "\"token\":\"", "\"meta\":{", "\"email\":\"test@example.com\"", "\"id\":\"4q1xlclmfloku33\"", "\"id\":\"test_id\"", "\"verified\":false" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelCreate", .count = 2 }, .{ .name = "OnModelCreateExecute", .count = 2 },
                .{ .name = "OnModelAfterCreateSuccess", .count = 2 }, .{ .name = "OnRecordCreate", .count = 2 }, .{ .name = "OnRecordCreateExecute", .count = 2 },
                .{ .name = "OnRecordAfterCreateSuccess", .count = 2 }, .{ .name = "OnModelUpdate", .count = 1 }, .{ .name = "OnModelUpdateExecute", .count = 1 },
                .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 }, .{ .name = "OnRecordUpdateExecute", .count = 1 },
                .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelDelete", .count = 3 }, .{ .name = "OnModelDeleteExecute", .count = 3 },
                .{ .name = "OnModelAfterDeleteSuccess", .count = 3 }, .{ .name = "OnRecordDelete", .count = 3 }, .{ .name = "OnRecordDeleteExecute", .count = 3 },
                .{ .name = "OnRecordAfterDeleteSuccess", .count = 3 }, .{ .name = "OnModelValidate", .count = 3 }, .{ .name = "OnRecordValidate", .count = 3 },
            },
        },
        .{
            .name = "existing linked OAuth2 (verified user)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = linkedVerified,
            .after = after(.{ .email = "test2@example.com", .password_kept = true }),
            .expected_status = 200,
            .expected_content = &.{ "\"record\":{", "\"token\":\"", "\"meta\":{", "\"isNew\":false", "\"email\":\"test2@example.com\"", "\"id\":\"oap640cot4yru2s\"", "\"id\":\"test_id\"", "\"verified\":true" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelCreate", .count = 1 }, .{ .name = "OnModelCreateExecute", .count = 1 },
                .{ .name = "OnModelAfterCreateSuccess", .count = 1 }, .{ .name = "OnRecordCreate", .count = 1 }, .{ .name = "OnRecordCreateExecute", .count = 1 },
                .{ .name = "OnRecordAfterCreateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 },
            },
        },
        .{
            .name = "link by email (unverified user)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = emailUnverified,
            .after = after(.{ .email = "test@example.com", .password_kept = false, .only_link = true }),
            .expected_status = 200,
            .expected_content = &.{ "\"record\":{", "\"token\":\"", "\"meta\":{", "\"isNew\":false", "\"email\":\"test@example.com\"", "\"id\":\"4q1xlclmfloku33\"", "\"id\":\"test_id\"", "\"verified\":true" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelCreate", .count = 2 }, .{ .name = "OnModelCreateExecute", .count = 2 },
                .{ .name = "OnModelAfterCreateSuccess", .count = 2 }, .{ .name = "OnRecordCreate", .count = 2 }, .{ .name = "OnRecordCreateExecute", .count = 2 },
                .{ .name = "OnRecordAfterCreateSuccess", .count = 2 }, .{ .name = "OnModelUpdate", .count = 1 }, .{ .name = "OnModelUpdateExecute", .count = 1 },
                .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 }, .{ .name = "OnRecordUpdateExecute", .count = 1 },
                .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelDelete", .count = 2 }, .{ .name = "OnModelDeleteExecute", .count = 2 },
                .{ .name = "OnModelAfterDeleteSuccess", .count = 2 }, .{ .name = "OnRecordDelete", .count = 2 }, .{ .name = "OnRecordDeleteExecute", .count = 2 },
                .{ .name = "OnRecordAfterDeleteSuccess", .count = 2 }, .{ .name = "OnModelValidate", .count = 3 }, .{ .name = "OnRecordValidate", .count = 3 },
            },
        },
        .{
            .name = "link by email (verified user)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = emailVerified,
            .after = after(.{ .email = "test3@example.com", .password_kept = true, .added_link = true }),
            .expected_status = 200,
            .expected_content = &.{ "\"record\":{", "\"token\":\"", "\"meta\":{", "\"isNew\":false", "\"email\":\"test3@example.com\"", "\"id\":\"bgs820n361vj1qd\"", "\"id\":\"test_id\"", "\"verified\":true" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelCreate", .count = 2 }, .{ .name = "OnModelCreateExecute", .count = 2 },
                .{ .name = "OnModelAfterCreateSuccess", .count = 2 }, .{ .name = "OnRecordCreate", .count = 2 }, .{ .name = "OnRecordCreateExecute", .count = 2 },
                .{ .name = "OnRecordAfterCreateSuccess", .count = 2 }, .{ .name = "OnModelValidate", .count = 2 }, .{ .name = "OnRecordValidate", .count = 2 },
            },
        },
        .{
            .name = "link by fallback user (OAuth2 user with different email)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .headers = &.{.{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" }},
            .before = fallback("{\"id\":\"test_id\",\"email\":\"test2@example.com\"}"),
            .after = after(.{ .email = "test@example.com", .password_kept = true }),
            .expected_status = 200,
            .expected_content = &.{ "\"record\":{", "\"token\":\"", "\"meta\":{", "\"isNew\":false", "\"email\":\"test@example.com\"", "\"id\":\"4q1xlclmfloku33\"", "\"id\":\"test_id\"", "\"verified\":false" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelCreate", .count = 2 }, .{ .name = "OnModelCreateExecute", .count = 2 },
                .{ .name = "OnModelAfterCreateSuccess", .count = 2 }, .{ .name = "OnRecordCreate", .count = 2 }, .{ .name = "OnRecordCreateExecute", .count = 2 },
                .{ .name = "OnRecordAfterCreateSuccess", .count = 2 }, .{ .name = "OnModelDelete", .count = 2 }, .{ .name = "OnModelDeleteExecute", .count = 2 },
                .{ .name = "OnModelAfterDeleteSuccess", .count = 2 }, .{ .name = "OnRecordDelete", .count = 2 }, .{ .name = "OnRecordDeleteExecute", .count = 2 },
                .{ .name = "OnRecordAfterDeleteSuccess", .count = 2 }, .{ .name = "OnModelValidate", .count = 2 }, .{ .name = "OnRecordValidate", .count = 2 },
            },
        },
        .{
            .name = "link by fallback user (user without email)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .headers = &.{.{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" }},
            .before = withoutEmail,
            .after = after(.{ .email = "test_oauth2@example.com", .password_kept = true }),
            .expected_status = 200,
            .expected_content = &.{ "\"record\":{", "\"token\":\"", "\"meta\":{", "\"isNew\":false", "\"email\":\"test_oauth2@example.com\"", "\"id\":\"4q1xlclmfloku33\"", "\"id\":\"test_id\"", "\"verified\":true" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelCreate", .count = 2 }, .{ .name = "OnModelCreateExecute", .count = 2 },
                .{ .name = "OnModelAfterCreateSuccess", .count = 2 }, .{ .name = "OnRecordCreate", .count = 2 }, .{ .name = "OnRecordCreateExecute", .count = 2 },
                .{ .name = "OnRecordAfterCreateSuccess", .count = 2 }, .{ .name = "OnModelUpdate", .count = 1 }, .{ .name = "OnModelUpdateExecute", .count = 1 },
                .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 }, .{ .name = "OnRecordUpdateExecute", .count = 1 },
                .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelDelete", .count = 2 }, .{ .name = "OnModelDeleteExecute", .count = 2 },
                .{ .name = "OnModelAfterDeleteSuccess", .count = 2 }, .{ .name = "OnRecordDelete", .count = 2 }, .{ .name = "OnRecordDeleteExecute", .count = 2 },
                .{ .name = "OnRecordAfterDeleteSuccess", .count = 2 }, .{ .name = "OnModelValidate", .count = 3 }, .{ .name = "OnRecordValidate", .count = 3 },
            },
        },
        .{
            .name = "link by fallback user (unverified user with matching email)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .headers = &.{.{ .key = "Authorization", .value = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo" }},
            .before = fallback("{\"id\":\"test_id\",\"email\":\"test@example.com\"}"),
            .after = after(.{ .email = "test@example.com", .password_kept = true }),
            .expected_status = 200,
            .expected_content = &.{ "\"record\":{", "\"token\":\"", "\"meta\":{", "\"isNew\":false", "\"email\":\"test@example.com\"", "\"id\":\"4q1xlclmfloku33\"", "\"id\":\"test_id\"", "\"verified\":true" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordEnrich", .count = 1 }, .{ .name = "OnModelCreate", .count = 2 }, .{ .name = "OnModelCreateExecute", .count = 2 },
                .{ .name = "OnModelAfterCreateSuccess", .count = 2 }, .{ .name = "OnRecordCreate", .count = 2 }, .{ .name = "OnRecordCreateExecute", .count = 2 },
                .{ .name = "OnRecordAfterCreateSuccess", .count = 2 }, .{ .name = "OnModelUpdate", .count = 1 }, .{ .name = "OnModelUpdateExecute", .count = 1 },
                .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 }, .{ .name = "OnRecordUpdateExecute", .count = 1 },
                .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelDelete", .count = 2 }, .{ .name = "OnModelDeleteExecute", .count = 2 },
                .{ .name = "OnModelAfterDeleteSuccess", .count = 2 }, .{ .name = "OnRecordDelete", .count = 2 }, .{ .name = "OnRecordDeleteExecute", .count = 2 },
                .{ .name = "OnRecordAfterDeleteSuccess", .count = 2 }, .{ .name = "OnModelValidate", .count = 3 }, .{ .name = "OnRecordValidate", .count = 3 },
            },
        },
        .{
            .name = "creating user (no extra create data or custom fields mapping)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = with(.{}),
            .expected_status = 200,
            .expected_content = &.{ "\"record\":{", "\"token\":\"", "\"meta\":{", "\"isNew\":true", "\"email\":\"\"", "\"id\":\"test_id\"", "\"verified\":true" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 }, .{ .name = "OnModelCreate", .count = 3 },
                .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 }, .{ .name = "OnRecordCreate", .count = 3 },
                .{ .name = "OnRecordCreateExecute", .count = 3 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelUpdate", .count = 1 },
                .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 },
                .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 4 },
                .{ .name = "OnRecordValidate", .count = 4 },
            },
        },
        .{
            .name = "creating user (submit failure - form auth fields validator)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\",\n\t\t\t\t\"createData\": {\n\t\t\t\t\t\"verified\": true,\n\t\t\t\t\t\"email\": \"invalid\",\n\t\t\t\t\t\"rel\": \"invalid\",\n\t\t\t\t\t\"file\": \"invalid\"\n\t\t\t\t}\n\t\t\t}",
            .before = with(.{}),
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"verified\":{\"code\":\"validation_values_mismatch\"" },
            .not_expected_content = &.{ "\"email\":", "\"rel\":", "\"file\":" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordCreateRequest", .count = 1 },
            },
        },
        .{
            .name = "creating user (submit failure - record fields validator)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\",\n\t\t\t\t\"createData\": {\n\t\t\t\t\t\"email\": \"invalid\",\n\t\t\t\t\t\"rel\": \"invalid\",\n\t\t\t\t\t\"file\": \"invalid\"\n\t\t\t\t}\n\t\t\t}",
            .before = with(.{}),
            .expected_status = 400,
            .expected_content = &.{ "\"data\":{", "\"email\":{\"code\":\"validation_is_email\"", "\"rel\":{\"code\":\"validation_missing_rel_records\"", "\"file\":{\"code\":\"validation_invalid_file\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordCreateRequest", .count = 1 },
                .{ .name = "OnModelValidate", .count = 1 }, .{ .name = "OnRecordValidate", .count = 1 }, .{ .name = "OnModelCreate", .count = 1 },
                .{ .name = "OnModelAfterCreateError", .count = 1 }, .{ .name = "OnRecordCreate", .count = 1 }, .{ .name = "OnRecordAfterCreateError", .count = 1 },
            },
        },
        .{
            .name = "creating user (valid create data with empty submitted email)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\",\n\t\t\t\t\"createData\": {\n\t\t\t\t\t\"email\": \"\",\n\t\t\t\t\t\"emailVisibility\": true,\n\t\t\t\t\t\"password\": \"1234567890\",\n\t\t\t\t\t\"passwordConfirm\": \"1234567890\",\n\t\t\t\t\t\"name\": \"test_name\",\n\t\t\t\t\t\"username\": \"test_username\",\n\t\t\t\t\t\"rel\": \"0yxhwia2amd8gec\"\n\t\t\t\t}\n\t\t\t}",
            .before = with(.{}),
            .after = createdPassword,
            .expected_status = 200,
            .expected_content = &.{ "\"isNew\":true", "\"email\":\"\"", "\"emailVisibility\":true", "\"name\":\"test_name\"", "\"username\":\"test_username\"", "\"verified\":true", "\"rel\":\"0yxhwia2amd8gec\"" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 }, .{ .name = "OnModelCreate", .count = 3 },
                .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 }, .{ .name = "OnRecordCreate", .count = 3 },
                .{ .name = "OnRecordCreateExecute", .count = 3 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelUpdate", .count = 1 },
                .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 },
                .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 4 },
                .{ .name = "OnRecordValidate", .count = 4 },
            },
        },
        .{
            .name = "creating user (valid create data with non-empty valid submitted email)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\",\n\t\t\t\t\"createData\": {\n\t\t\t\t\t\"email\": \"test_create@example.com\",\n\t\t\t\t\t\"emailVisibility\": true,\n\t\t\t\t\t\"password\": \"1234567890\",\n\t\t\t\t\t\"passwordConfirm\": \"1234567890\",\n\t\t\t\t\t\"name\": \"test_name\",\n\t\t\t\t\t\"username\": \"test_username\",\n\t\t\t\t\t\"rel\": \"0yxhwia2amd8gec\"\n\t\t\t\t}\n\t\t\t}",
            .before = with(.{ .user = "{\"id\":\"test_id\",\"email\":\"oauth2@example.com\"}" }),
            .after = createdPassword,
            .expected_status = 200,
            .expected_content = &.{ "\"email\":\"test_create@example.com\"", "\"emailVisibility\":true", "\"name\":\"test_name\"", "\"username\":\"test_username\"", "\"verified\":false", "\"rel\":\"0yxhwia2amd8gec\"" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 }, .{ .name = "OnModelCreate", .count = 3 },
                .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 }, .{ .name = "OnRecordCreate", .count = 3 },
                .{ .name = "OnRecordCreateExecute", .count = 3 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelValidate", .count = 3 },
                .{ .name = "OnRecordValidate", .count = 3 },
            },
        },
        .{
            .name = "creating user (with mapped OAuth2 fields and avatarURL->file field)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\",\n\t\t\t\t\"createData\": {\n\t\t\t\t\t\"name\": \"test_name\",\n\t\t\t\t\t\"emailVisibility\": true,\n\t\t\t\t\t\"rel\": \"0yxhwia2amd8gec\"\n\t\t\t\t}\n\t\t\t}",
            .before = with(.{ .user = mapped_user ++ "\"oauth2_username\",\"avatarUrl\":\"https://pocketbase.io/images/logo.svg\"}", .mapped = file_mapping }),
            .expected_status = 200,
            .expected_content = &.{ "\"isNew\":true", "\"email\":\"oauth2@example.com\"", "\"emailVisibility\":true", "\"name\":\"test_name\"", "\"username\":\"oauth2_username\"", "\"verified\":true", "\"rel\":\"0yxhwia2amd8gec\"", "\"avatar\":\"logo_" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 }, .{ .name = "OnModelCreate", .count = 3 },
                .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 }, .{ .name = "OnRecordCreate", .count = 3 },
                .{ .name = "OnRecordCreateExecute", .count = 3 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelUpdate", .count = 1 },
                .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 },
                .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 4 },
                .{ .name = "OnRecordValidate", .count = 4 },
            },
        },
        .{
            .name = "creating user (with mapped OAuth2 fields and local avatarURL->file field; ensures that safeHTTPClient is being used)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\",\n\t\t\t\t\"createData\": {\n\t\t\t\t\t\"name\": \"test_name\",\n\t\t\t\t\t\"emailVisibility\": true,\n\t\t\t\t\t\"rel\": \"0yxhwia2amd8gec\"\n\t\t\t\t}\n\t\t\t}",
            .before = with(.{ .user = mapped_user ++ "\"oauth2_username\",\"avatarUrl\":\"http://127.0.0.1:12345/oauth2_avatar.png\"}", .mapped = file_mapping }),
            .expected_status = 200,
            .expected_content = &.{ "\"isNew\":true", "\"email\":\"oauth2@example.com\"", "\"emailVisibility\":true", "\"name\":\"test_name\"", "\"username\":\"oauth2_username\"", "\"verified\":true", "\"rel\":\"0yxhwia2amd8gec\"", "\"avatar\":\"" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 }, .{ .name = "OnModelCreate", .count = 3 },
                .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 }, .{ .name = "OnRecordCreate", .count = 3 },
                .{ .name = "OnRecordCreateExecute", .count = 3 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelUpdate", .count = 1 },
                .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 },
                .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 4 },
                .{ .name = "OnRecordValidate", .count = 4 },
            },
        },
        .{
            .name = "creating user (with mapped OAuth2 avatarURL field but empty OAuth2User.avatarURL value)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = with(.{ .user = mapped_user ++ "\"\",\"avatarUrl\":\"\"}", .mapped = .{ .avatar_url = "avatar" } }),
            .expected_status = 200,
            .expected_content = &.{ "\"isNew\":true", "\"email\":\"oauth2@example.com\"", "\"emailVisibility\":false", "\"verified\":true", "\"avatar\":\"\"" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 }, .{ .name = "OnModelCreate", .count = 3 },
                .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 }, .{ .name = "OnRecordCreate", .count = 3 },
                .{ .name = "OnRecordCreateExecute", .count = 3 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelUpdate", .count = 1 },
                .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 },
                .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 4 },
                .{ .name = "OnRecordValidate", .count = 4 },
            },
        },
        .{
            .name = "creating user (with mapped OAuth2 fields, case-sensitive username and avatarURL->non-file field)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = with(.{ .user = mapped_user ++ "\"tESt2_username\",\"name\":\"oauth2_name\",\"avatarUrl\":\"http://127.0.0.1:12345/oauth2_avatar.png\"}", .mapped = .{ .username = "username", .avatar_url = "name" } }),
            .expected_status = 200,
            .expected_content = &.{ "\"isNew\":true", "\"email\":\"oauth2@example.com\"", "\"emailVisibility\":false", "\"username\":\"tESt2_username\"", "\"name\":\"http://127.", "\"verified\":true", "\"avatar\":\"\"" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 }, .{ .name = "OnModelCreate", .count = 3 },
                .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 }, .{ .name = "OnRecordCreate", .count = 3 },
                .{ .name = "OnRecordCreateExecute", .count = 3 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelUpdate", .count = 1 },
                .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 },
                .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 4 },
                .{ .name = "OnRecordValidate", .count = 4 },
            },
        },
        .{
            .name = "creating user (with mapped OAuth2 fields and duplicated case-insensitive username)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = duplicatedUsername,
            .expected_status = 200,
            .expected_content = &.{ "\"isNew\":true", "\"email\":\"oauth2@example.com\"", "\"emailVisibility\":false", "\"verified\":true", "\"avatar\":\"\"", "\"username\":\"users" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 }, .{ .name = "OnModelCreate", .count = 3 },
                .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 }, .{ .name = "OnRecordCreate", .count = 3 },
                .{ .name = "OnRecordCreateExecute", .count = 3 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelUpdate", .count = 1 },
                .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 },
                .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 4 },
                .{ .name = "OnRecordValidate", .count = 4 },
            },
        },
        .{
            .name = "creating user (with mapped OAuth2 fields and username that doesn't match the field validations)",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = with(.{ .user = mapped_user ++ "\"!@invalid\",\"name\":\"oauth2_name\"}", .mapped = .{ .username = "username" } }),
            .expected_status = 200,
            .expected_content = &.{ "\"isNew\":true", "\"email\":\"oauth2@example.com\"", "\"emailVisibility\":false", "\"verified\":true", "\"avatar\":\"\"", "\"username\":\"users" },
            .not_expected_content = &.{ "\"tokenKey\"", "\"password\"" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 }, .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 }, .{ .name = "OnRecordAuthRequest", .count = 1 },
                .{ .name = "OnRecordCreateRequest", .count = 1 }, .{ .name = "OnRecordEnrich", .count = 2 }, .{ .name = "OnModelCreate", .count = 3 },
                .{ .name = "OnModelCreateExecute", .count = 3 }, .{ .name = "OnModelAfterCreateSuccess", .count = 3 }, .{ .name = "OnRecordCreate", .count = 3 },
                .{ .name = "OnRecordCreateExecute", .count = 3 }, .{ .name = "OnRecordAfterCreateSuccess", .count = 3 }, .{ .name = "OnModelUpdate", .count = 1 },
                .{ .name = "OnModelUpdateExecute", .count = 1 }, .{ .name = "OnModelAfterUpdateSuccess", .count = 1 }, .{ .name = "OnRecordUpdate", .count = 1 },
                .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 }, .{ .name = "OnModelValidate", .count = 4 },
                .{ .name = "OnRecordValidate", .count = 4 },
            },
        },
        .{
            .name = "OnRecordAuthWithOAuth2Request tx body write check",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"123\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = linkedWithTx,
            .expected_status = 400,
            .expected_content = &.{ "TX_ERROR" },
            .expected_events = &.{
                .{ .name = "OnRecordAuthWithOAuth2Request", .count = 1 },
            },
        },
        .{
            .name = "store name with Apple provider",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"apple\",\n\t\t\t\t\"code\":\"test_code\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = storeName("apple"),
            .after = storedName(false),
            .expected_status = 200,
            .expected_content = &.{ "\"meta\":{", "\"name\":\"test_store_name\"" },
        },
        .{
            .name = "store name with non-Apple provider",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .body = "{\n\t\t\t\t\"provider\": \"test\",\n\t\t\t\t\"code\":\"test_code\",\n\t\t\t\t\"redirectURL\": \"https://example.com\"\n\t\t\t}",
            .before = storeName("test"),
            .after = storedName(true),
            .expected_status = 200,
            .not_expected_content = &.{ "\"name\":\"test_store_name\"" },
        },
        .{
            .name = "RateLimit rule - users:authWithOAuth2",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .before = rateRule(&.{ .{ .max_requests = 100, .duration = 0, .label = "abc" }, .{ .max_requests = 100, .duration = 0, .label = "*:authWithOAuth2" }, .{ .max_requests = 100, .duration = 0, .label = "users:auth" }, .{ .max_requests = 0, .duration = 0, .label = "users:authWithOAuth2" } }),
            .expected_status = 429,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "RateLimit rule - *:authWithOAuth2",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .before = rateRule(&.{ .{ .max_requests = 100, .duration = 0, .label = "abc" }, .{ .max_requests = 100, .duration = 0, .label = "*:auth" }, .{ .max_requests = 0, .duration = 0, .label = "*:authWithOAuth2" } }),
            .expected_status = 429,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "RateLimit tag - users:auth",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .before = rateRule(&.{ .{ .max_requests = 100, .duration = 0, .label = "abc" }, .{ .max_requests = 100, .duration = 0, .label = "*:authWithOAuth2" }, .{ .max_requests = 0, .duration = 0, .label = "users:auth" } }),
            .expected_status = 429,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
        .{
            .name = "RateLimit tag - *:auth",
            .method = "POST",
            .url = "/api/collections/users/auth-with-oauth2",
            .before = rateRule(&.{ .{ .max_requests = 100, .duration = 0, .label = "abc" }, .{ .max_requests = 0, .duration = 0, .label = "*:auth" } }),
            .expected_status = 429,
            .expected_content = &.{ "\"data\":{}" },
            .expected_events = &.{
                .{ .name = "*", .count = 0 },
            },
        },
    };
    var failures: usize = 0;
    for (cases) |case| case.run() catch {
        failures += 1;
    };
    try testing.expectEqual(0, failures);
}
