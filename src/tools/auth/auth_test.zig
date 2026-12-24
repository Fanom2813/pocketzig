// Ported from: tools/auth/auth_test.go, base_provider_test.go, internal/jwk/jwk_test.go
const std = @import("std");
const auth = @import("auth.zig");
const jwk = @import("jwk.zig");
const id_token = @import("id_token.zig");
const apple_secret = @import("apple_secret.zig");
const url = @import("url.zig");
const json = @import("../json.zig");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Ed25519 = std.crypto.sign.Ed25519;
const now = 1_800_000_000;
const http = @import("../net/client.zig");

/// Answers requests in order from a script and records what was asked.
const Fake = struct {
    arena: Allocator,
    answers: []const auth.Response,
    requests: std.ArrayList(auth.Request) = .empty,

    fn send(ctx: *anyopaque, arena: Allocator, request: http.Request) anyerror!http.Response {
        // The other side of `Call.client`.
        const self: *Fake = @ptrCast(@alignCast(ctx));
        const i = self.requests.items.len;
        const sent: Bytes = if (request.body) |body| try body.allocRemaining(self.arena, .unlimited) else "";
        try std.testing.expectEqual(request.content_length, sent.len);
        try self.requests.append(self.arena, .{
            .method = if (request.method == .POST) .POST else .GET,
            .url = try self.arena.dupe(u8, request.url),
            .headers = request.headers,
            .body = sent,
        });
        if (i >= self.answers.len) return error.Unexpected;
        const answer = self.answers[i];
        const headers = try arena.dupe(http.Header, &.{.{ .name = "Content-Type", .value = answer.content_type }});
        const body = try arena.create(std.Io.Reader);
        body.* = .fixed(answer.body);
        return .{ .status = answer.status, .headers = headers, .body = body };
    }

    fn call(self: *Fake) auth.Call {
        return .{ .arena = self.arena, .client = .{ .ctx = self, .send = send }, .now = .fromUnix(now) };
    }

    fn header(self: *const Fake, i: usize, name: Bytes) ?Bytes {
        for (self.requests.items[i].headers) |h| {
            if (std.mem.eql(u8, h.name, name)) return h.value;
        }
        return null;
    }
};

fn ok(body: Bytes) auth.Response {
    return .{ .status = 200, .content_type = "application/json", .body = body };
}

const names = [_]Bytes{
    "apple",   "google",  "microsoft", "yandex",   "facebook", "instagram",      "github",    "gitlab",
    "bitbucket", "gitee", "gitea",     "discord",  "twitter",  "kakao",          "vk",        "linear",
    "notion",  "monday",  "lark",      "box",      "spotify",  "trakt",          "twitch",    "patreon",
    "strava",  "wakatime", "livechat", "mailcow",  "planningcenter", "oidc",     "oidc2",     "oidc3",
};

test "ProvidersCount and NewProviderByName" {
    try expectEqual(32, auth.providers.len);
    try expect(auth.providerByName("invalid") == null);
    for (names) |name| try expectEqualStrings(name, auth.providerByName(name).?.name);
    // The order of the list of providers: by order, then by name.
    for (auth.providers[1..], auth.providers[0 .. auth.providers.len - 1]) |b, a| {
        try expect(a.order < b.order or (a.order == b.order and std.mem.lessThan(u8, a.name, b.name)));
    }
    try expect(auth.providerByName("google").?.pkce);
    try expectEqualStrings("OIDC", auth.providerByName("oidc3").?.display_name);
    try expectEqualStrings("https://login.microsoftonline.com/common/oauth2/v2.0/token", auth.providerByName("microsoft").?.token_url);
}

test "BuildAuthURL" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const provider: auth.Provider = .{ .name = "test", .auth_url = "authURL_test", .token_url = "tokenURL_test", .redirect_url = "redirectURL_test", .client_id = "clientId_test", .client_secret = "clientSecret_test", .scopes = &.{"test_scope"} };
    try expectEqualStrings(
        "authURL_test?access_type=offline&client_id=clientId_test&prompt=consent&redirect_uri=redirectURL_test&response_type=code&scope=test_scope&state=state_test",
        try provider.buildAuthUrl(a, "state_test", &.{ .{ .name = "access_type", .value = "offline" }, .{ .name = "prompt", .value = "consent" } }),
    );
    var other: auth.Provider = .{ .name = "test", .auth_url = "https://x/auth?a=1", .client_id = "a b&c", .scopes = &.{ "s:1", "s 2" } };
    try expectEqualStrings("https://x/auth?a=1&client_id=a+b%26c&response_type=code&scope=s%3A1+s+2", try other.buildAuthUrl(a, "", &.{}));
}

test "Extra and the scope Microsoft adds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var microsoft = auth.providerByName("microsoft").?;
    var extra: json.Object = .empty;
    try microsoft.setExtra(a, extra);
    try expectEqual(1, microsoft.scopes.len);
    try extra.put(a, "idTokenEmailClaim", .{ .string = "email" });
    try microsoft.setExtra(a, extra);
    try microsoft.setExtra(a, extra);
    try expectEqual(2, microsoft.scopes.len);
    try expectEqualStrings("openid", microsoft.scopes[1]);
    // The table itself is not changed.
    try expectEqual(1, auth.providerByName("microsoft").?.scopes.len);
}

test "token exchange" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var provider = auth.providerByName("google").?;
    provider.client_id = "id:1";
    provider.client_secret = "s cret";
    provider.redirect_url = "https://app/cb";
    const verifier: []const url.Param = &.{.{ .name = "code_verifier", .value = "v" }};
    {
        var fake: Fake = .{ .arena = a, .answers = &.{ok("{\"access_token\":\"A\",\"Token_Type\":\"bearer\",\"expires_in\":\"60\",\"id_token\":\"x\"}")} };
        var call = fake.call();
        const token = try provider.fetchToken(&call, "c0de", verifier);
        try expectEqualStrings("A", token.access_token);
        try expectEqualStrings("Bearer", token.scheme());
        try expectEqual(now + 60, token.expiry.unix());
        try expectEqualStrings("x", token.extra("id_token"));
        const request = fake.requests.items[0];
        try expect(request.method == .POST);
        try expectEqualStrings(provider.token_url, request.url);
        try expectEqualStrings("code=c0de&code_verifier=v&grant_type=authorization_code&redirect_uri=https%3A%2F%2Fapp%2Fcb", request.body);
        // base64("id%3A1:s+cret")
        try expectEqualStrings("Basic aWQlM0ExOnMrY3JldA==", fake.header(0, "Authorization").?);
    }
    {
        // The header is refused: the client goes into the body. A form answer.
        var fake: Fake = .{ .arena = a, .answers = &.{
            .{ .status = 401, .content_type = "application/json", .body = "{\"error\":\"invalid_client\"}" },
            .{ .status = 200, .content_type = "text/plain; charset=utf-8", .body = "access_token=B&email=a%40b.c&expires_in=5" },
        } };
        var call = fake.call();
        const token = try provider.fetchToken(&call, "c0de", &.{});
        try expectEqualStrings("B", token.access_token);
        try expectEqualStrings("a@b.c", token.extra("email"));
        try expect(fake.header(1, "Authorization") == null);
        try expectEqualStrings("client_id=id%3A1&client_secret=s+cret&code=c0de&grant_type=authorization_code&redirect_uri=https%3A%2F%2Fapp%2Fcb", fake.requests.items[1].body);
    }
    for ([_]struct { auth.Response, Bytes }{
        .{ .{ .status = 200, .content_type = "application/json", .body = "{\"error\":\"bad\",\"error_description\":\"no\"}" }, "oauth2: \"bad\" \"no\"" },
        .{ .{ .status = 400, .body = "oops" }, "oauth2: cannot fetch token: 400 Bad Request\nResponse: oops" },
        .{ ok("{}"), "oauth2: server response missing access_token" },
        .{ ok("nope"), "oauth2: cannot parse json" },
        .{ ok("{\"access_token\":1}"), "oauth2: cannot parse json" },
    }) |case| {
        var fake: Fake = .{ .arena = a, .answers = &.{ case[0], case[0] } };
        var call = fake.call();
        try testing.expectError(error.OAuth2, provider.fetchToken(&call, "c", &.{}));
        try expectEqualStrings(case[1], call.message);
        try expectEqual(2, fake.requests.items.len);
    }
}

const Expected = struct {
    name: Bytes,
    /// The answers to the user info request and to those after it.
    answers: []const auth.Response,
    id: Bytes = "",
    user_name: Bytes = "",
    username: Bytes = "",
    avatar: Bytes = "",
    email: Bytes = "",
    fails: Bytes = "",
};

test "FetchAuthUser of every provider" {
    const u = "u@example.com";
    const cases = [_]Expected{
        .{ .name = "google", .answers = &.{ok("{\"sub\":\"1\",\"name\":\"N\",\"picture\":\"P\",\"email\":\"u@example.com\",\"email_verified\":true}")}, .id = "1", .user_name = "N", .avatar = "P", .email = u },
        .{ .name = "google", .answers = &.{ok("{\"sub\":\"1\",\"email\":\"u@example.com\",\"email_verified\":false}")}, .id = "1" },
        .{ .name = "google", .answers = &.{ok("{\"sub\":\"1\",\"email_verified\":\"true\"}")}, .fails = "failed to read the answer: unexpected type of \"email_verified\"" },
        .{ .name = "google", .answers = &.{.{ .status = 403, .body = "no" }}, .fails = "failed to fetch OAuth2 user profile via https://www.googleapis.com/oauth2/v3/userinfo (403):\nno" },
        .{ .name = "github", .answers = &.{ ok("{\"id\":7,\"name\":\"N\",\"login\":\"L\",\"avatar_url\":\"P\"}"), ok("[{\"email\":\"a@b.c\",\"verified\":true,\"primary\":false},{\"email\":\"u@example.com\",\"verified\":true,\"primary\":true}]") }, .id = "7", .user_name = "N", .username = "L", .avatar = "P", .email = u },
        .{ .name = "github", .answers = &.{ ok("{\"id\":7}"), .{ .status = 404 } }, .id = "7" },
        .{ .name = "gitea", .answers = &.{ok("{\"id\":7,\"active\":false}")}, .fails = "user account is not active" },
        .{ .name = "gitea", .answers = &.{ ok("{\"id\":7,\"active\":true,\"full_name\":\"N\",\"login\":\"L\"}"), ok("{") }, .fails = "failed to fetch primary email: failed to read the answer: InvalidJson" },
        .{ .name = "gitee", .answers = &.{ok("{\"id\":7,\"email\":\"u@example.com\",\"login\":\"L\"}")}, .id = "7", .username = "L", .email = u },
        .{ .name = "gitee", .answers = &.{ ok("{\"id\":7,\"email\":\"bad\"}"), ok("[{\"email\":\"u@example.com\",\"state\":\"confirmed\",\"scope\":[\"primary\"]}]") }, .id = "7", .email = u },
        .{ .name = "gitee", .answers = &.{ ok("{\"id\":7}"), ok("{\"not\":\"a list\"}") }, .id = "7" },
        .{ .name = "gitlab", .answers = &.{ok("{\"id\":7,\"email\":\"u@example.com\",\"confirmed_at\":\"2024-05-01T10:00:00.000Z\",\"username\":\"L\"}")}, .id = "7", .username = "L", .email = u },
        .{ .name = "gitlab", .answers = &.{ok("{\"id\":7,\"email\":\"u@example.com\",\"confirmed_at\":\"yesterday\"}")}, .id = "7" },
        .{ .name = "facebook", .answers = &.{ok("{\"id\":\"1\",\"name\":\"N\",\"email\":\"u@example.com\",\"picture\":{\"data\":{\"url\":\"P\"}}}")}, .id = "1", .user_name = "N", .avatar = "P", .email = u },
        .{ .name = "instagram", .answers = &.{ok("{\"user_id\":\"1\",\"username\":\"L\",\"profile_picture_url\":\"P\"}")}, .id = "1", .username = "L", .avatar = "P" },
        .{ .name = "microsoft", .answers = &.{ok("{\"id\":\"1\",\"displayName\":\"N\",\"mail\":\"u@example.com\"}")}, .id = "1", .user_name = "N", .email = u },
        .{ .name = "bitbucket", .answers = &.{ ok("{\"uuid\":\"1\",\"display_name\":\"N\",\"username\":\"L\",\"account_status\":\"active\",\"links\":{\"avatar\":{\"href\":\"P\"}}}"), ok("{\"values\":[{\"email\":\"u@example.com\",\"is_primary\":true,\"is_confirmed\":true}]}") }, .id = "1", .user_name = "N", .username = "L", .avatar = "P", .email = u },
        .{ .name = "bitbucket", .answers = &.{ok("{\"account_status\":\"closed\"}")}, .fails = "the Bitbucket user is not active" },
        .{ .name = "box", .answers = &.{ok("{\"id\":\"1\",\"name\":\"N\",\"login\":\"u@example.com\",\"status\":\"active\"}")}, .id = "1", .user_name = "N", .email = u },
        .{ .name = "box", .answers = &.{ok("{\"status\":\"inactive\"}")}, .fails = "Box user account is not active (status: \"inactive\")" },
        .{ .name = "discord", .answers = &.{ok("{\"id\":\"1\",\"username\":\"L\",\"discriminator\":\"42\",\"avatar\":\"av\",\"email\":\"u@example.com\",\"verified\":true}")}, .id = "1", .user_name = "L#42", .username = "L", .avatar = "https://cdn.discordapp.com/avatars/1/av.png", .email = u },
        .{ .name = "discord", .answers = &.{ok("{\"id\":\"1\",\"username\":\"L\",\"global_name\":\"G\",\"discriminator\":\"0\"}")}, .id = "1", .user_name = "G", .username = "L" },
        .{ .name = "kakao", .answers = &.{ok("{\"id\":5,\"properties\":{\"nickname\":\"L\",\"profile_image\":\"P\"},\"kakao_account\":{\"email\":\"u@example.com\",\"is_email_verified\":true,\"is_email_valid\":true}}")}, .id = "5", .username = "L", .avatar = "P", .email = u },
        .{ .name = "kakao", .answers = &.{ok("{\"id\":5,\"kakao_account\":{\"email\":\"u@example.com\",\"is_email_verified\":true}}")}, .id = "5" },
        .{ .name = "lark", .answers = &.{ok("{\"data\":{\"union_id\":\"1\",\"name\":\"N\",\"avatar_url\":\"P\"}}")}, .id = "1", .user_name = "N", .avatar = "P" },
        .{ .name = "linear", .answers = &.{ok("{\"data\":{\"viewer\":{\"id\":\"1\",\"name\":\"N\",\"displayName\":\"L\",\"email\":\"u@example.com\",\"avatarUrl\":\"P\",\"active\":true}}}")}, .id = "1", .user_name = "N", .username = "L", .avatar = "P", .email = u },
        .{ .name = "linear", .answers = &.{ok("{\"data\":null}")}, .fails = "the Linear user account is not active" },
        .{ .name = "livechat", .answers = &.{ok("{\"account_id\":\"1\",\"name\":\"N\",\"email\":\"u@example.com\",\"email_verified\":true}")}, .id = "1", .user_name = "N", .email = u },
        .{ .name = "mailcow", .answers = &.{ok("{\"id\":\"1\",\"username\":\"L@host\",\"full_name\":\"N\",\"email\":\"u@example.com\",\"active\":1}")}, .id = "1", .user_name = "N", .username = "L", .email = u },
        .{ .name = "mailcow", .answers = &.{ok("{\"active\":0}")}, .fails = "the mailcow user is not active" },
        .{ .name = "monday", .answers = &.{ok("{\"data\":{\"me\":{\"id\":\"1\",\"enabled\":true,\"name\":\"N\",\"email\":\"u@example.com\",\"is_verified\":true,\"photo_small\":\"P\"}}}")}, .id = "1", .user_name = "N", .avatar = "P", .email = u },
        .{ .name = "notion", .answers = &.{ok("{\"bot\":{\"owner\":{\"user\":{\"id\":\"1\",\"name\":\"N\",\"avatar_url\":\"P\",\"person\":{\"email\":\"u@example.com\"}}}}}")}, .id = "1", .user_name = "N", .avatar = "P", .email = u },
        .{ .name = "patreon", .answers = &.{ok("{\"data\":{\"id\":\"1\",\"attributes\":{\"email\":\"u@example.com\",\"full_name\":\"N\",\"vanity\":\"L\",\"image_url\":\"P\",\"is_email_verified\":true}}}")}, .id = "1", .user_name = "N", .username = "L", .avatar = "P", .email = u },
        .{ .name = "planningcenter", .answers = &.{ok("{\"data\":{\"id\":\"1\",\"attributes\":{\"status\":\"active\",\"name\":\"N\",\"avatar\":\"P\"}}}")}, .id = "1", .user_name = "N", .avatar = "P" },
        .{ .name = "spotify", .answers = &.{ok("{\"id\":\"1\",\"display_name\":\"N\",\"images\":[{\"url\":\"P\"}]}")}, .id = "1", .user_name = "N", .avatar = "P" },
        .{ .name = "spotify", .answers = &.{ok("{\"id\":\"1\",\"images\":[]}")}, .id = "1" },
        .{ .name = "strava", .answers = &.{ok("{\"id\":9,\"firstname\":\"A\",\"lastname\":\"B\",\"username\":\"L\",\"profile\":\"P\"}")}, .id = "9", .user_name = "A B", .username = "L", .avatar = "P" },
        .{ .name = "strava", .answers = &.{ok("{}")}, .user_name = " " },
        .{ .name = "trakt", .answers = &.{ok("{\"user\":{\"username\":\"L\",\"name\":\"N\",\"ids\":{\"uuid\":\"1\"},\"images\":{\"avatar\":{\"full\":\"P\"}}}}")}, .id = "1", .user_name = "N", .username = "L", .avatar = "P" },
        .{ .name = "twitch", .answers = &.{ok("{\"data\":[{\"id\":\"1\",\"login\":\"L\",\"display_name\":\"N\",\"email\":\"u@example.com\",\"profile_image_url\":\"P\"}]}")}, .id = "1", .user_name = "N", .username = "L", .avatar = "P", .email = u },
        .{ .name = "twitch", .answers = &.{ok("{\"data\":[]}")}, .fails = "failed to fetch AuthUser data" },
        .{ .name = "twitter", .answers = &.{ok("{\"data\":{\"id\":\"1\",\"name\":\"N\",\"username\":\"L\",\"confirmed_email\":\"u@example.com\",\"profile_image_url\":\"P\"}}")}, .id = "1", .user_name = "N", .username = "L", .avatar = "P", .email = u },
        .{ .name = "vk", .answers = &.{ok("{\"response\":[{\"id\":3,\"first_name\":\"A\",\"screen_name\":\"L\",\"photo_max\":\"P\"}]}")}, .id = "3", .user_name = "A", .username = "L", .avatar = "P", .email = "vk@example.com" },
        .{ .name = "vk", .answers = &.{ok("{\"response\":[]}")}, .fails = "missing response entry" },
        .{ .name = "wakatime", .answers = &.{ok("{\"data\":{\"id\":\"1\",\"display_name\":\"N\",\"username\":\"L\",\"email\":\"u@example.com\",\"photo\":\"P\",\"photo_public\":true,\"is_email_confirmed\":true}}")}, .id = "1", .user_name = "N", .username = "L", .avatar = "P", .email = u },
        .{ .name = "wakatime", .answers = &.{ok("{\"data\":{\"id\":\"1\",\"email\":\"u@example.com\",\"photo\":\"P\"}}")}, .id = "1" },
        .{ .name = "yandex", .answers = &.{ok("{\"id\":\"1\",\"real_name\":\"N\",\"login\":\"L\",\"default_email\":\"u@example.com\",\"default_avatar_id\":\"av\"}")}, .id = "1", .user_name = "N", .username = "L", .avatar = "https://avatars.yandex.net/get-yapic/av/islands-200", .email = u },
        .{ .name = "yandex", .answers = &.{ok("{\"id\":\"1\",\"is_avatar_empty\":true,\"default_avatar_id\":\"av\"}")}, .id = "1" },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var raw: json.Object = .empty;
    try raw.put(a, "email", .{ .string = "vk@example.com" });
    for (cases) |case| {
        errdefer std.debug.print("case {s} {s}\n", .{ case.name, case.answers[0].body });
        var provider = auth.providerByName(case.name).?;
        provider.client_id = "client";
        var fake: Fake = .{ .arena = a, .answers = case.answers };
        var call = fake.call();
        const result = provider.fetchUser(&call, .{ .access_token = "A", .refresh_token = "R", .raw = raw });
        if (case.fails.len > 0) {
            try testing.expectError(error.OAuth2, result);
            try expectEqualStrings(case.fails, call.message);
            continue;
        }
        const user = result catch |err| {
            std.debug.print("{s}\n", .{call.message});
            return err;
        };
        try expectEqualStrings(case.id, user.id);
        try expectEqualStrings(case.user_name, user.name);
        try expectEqualStrings(case.username, user.username);
        try expectEqualStrings(case.avatar, user.avatar_url);
        try expectEqualStrings(case.email, user.email);
        try expectEqualStrings("Bearer A", fake.header(0, "Authorization").?);
        try expectEqualStrings("R", user.refresh_token);
        try expectEqual(case.answers.len, fake.requests.items.len);
    }
}

test "user info requests with their own method and headers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Bytes, auth.Method, Bytes, Bytes }{
        .{ "monday", .POST, "Content-Type", "application/json" },
        .{ "linear", .POST, "Content-Type", "application/json" },
        .{ "notion", .GET, "Notion-Version", "2022-06-28" },
        .{ "trakt", .GET, "trakt-api-key", "client" },
        .{ "twitch", .GET, "Client-Id", "client" },
    }) |case| {
        var provider = auth.providerByName(case[0]).?;
        provider.client_id = "client";
        var fake: Fake = .{ .arena = a, .answers = &.{ok("{}")} };
        var call = fake.call();
        _ = try provider.fetchRawUserInfo(&call, .{ .access_token = "A" });
        try expect(fake.requests.items[0].method == case[1]);
        try expectEqualStrings(case[3], fake.header(0, case[2]).?);
    }
}

test "AuthUser JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var raw: json.Object = .empty;
    try raw.put(a, "b", .{ .integer = 1 });
    try raw.put(a, "a", .null);
    var out: std.Io.Writer.Allocating = .init(a);
    try (auth.User{ .raw_user = raw, .id = "1", .avatar_url = "P" }).writeJson(a, &out.writer);
    try expectEqualStrings("{\"expiry\":\"\",\"rawUser\":{\"a\":null,\"b\":1},\"id\":\"1\",\"name\":\"\",\"username\":\"\",\"avatarURL\":\"P\",\"accessToken\":\"\",\"refreshToken\":\"\",\"email\":\"\",\"avatarUrl\":\"P\"}", out.written());
}

fn b64(a: Allocator, bytes: Bytes) !Bytes {
    const codec = std.base64.url_safe_no_pad.Encoder;
    return codec.encode(try a.alloc(u8, codec.calcSize(bytes.len)), bytes);
}

const edSeed: [32]u8 = @splat(7);

/// A token signed with the Ed25519 key of the tests.
fn edToken(a: Allocator, header: Bytes, claims: Bytes) !Bytes {
    const pair = try Ed25519.KeyPair.generateDeterministic(edSeed);
    const signed = try std.mem.concat(a, u8, &.{ try b64(a, header), ".", try b64(a, claims) });
    const signature = (try pair.sign(signed, null)).toBytes();
    return std.mem.concat(a, u8, &.{ signed, ".", try b64(a, &signature) });
}

fn keySet(a: Allocator) !Bytes {
    const pair = try Ed25519.KeyPair.generateDeterministic(edSeed);
    return std.fmt.allocPrint(a,
        \\{{"keys":[{{"kid":"key1","kty":"OKP","alg":"EdDSA","crv":"Ed25519","x":"{s}"}},
        \\{{"kid":"key2","kty":"RSA","alg":"RS256","e":"AQAB","n":"{s}"}},
        \\{{"kid":"key3","kty":"RSA","alg":"PS256","e":"AQAB","n":"{s}"}}]}}
    , .{ try b64(a, &pair.public_key.toBytes()), rsa_n, rsa_n });
}

test "JWK.PublicKey" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x32 = try b64(a, &@as([32]u8, @splat('a')));
    const x31 = try b64(a, &@as([31]u8, @splat('a')));
    for ([_]struct { jwk.Jwk, bool }{
        .{ .{}, false },
        .{ .{ .kty = "invalid", .alg = "RS256", .e = "AQAB", .n = rsa_n }, false },
        .{ .{ .kty = "RSA", .alg = "RS256", .e = "AQAB", .n = rsa_n }, true },
        .{ .{ .kty = "OKP", .crv = "invalid", .x = x32 }, false },
        .{ .{ .kty = "OKP", .crv = "Ed25519", .x = x31 }, false },
        .{ .{ .kty = "OKP", .crv = "Ed25519", .x = x32 }, true },
    }) |case| {
        const result = case[0].publicKey(a);
        if (!case[1]) {
            try expect(std.meta.isError(result));
            continue;
        }
        switch (try result) {
            .rsa => |key| {
                try testing.expectEqualSlices(u8, &.{ 1, 0, 1 }, key.exponent);
                try expectEqualStrings(rsa_n, try b64(a, key.modulus));
            },
            .ed25519 => |key| try testing.expectEqualSlices(u8, &@as([32]u8, @splat('a')), &key),
        }
    }
}

test "Fetch" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body =
        \\{"keys":[{"kid":"abc","kty":"OKP","crv":"Ed25519","x":"test_x"},
        \\{"kid":"def","kty":"RSA","alg":"RS256","n":"test_n","e":"test_e"}]}
    ;
    for ([_]struct { u16, Bytes, bool }{ .{ 400, "def", true }, .{ 200, "missing", true }, .{ 200, "abc", true }, .{ 200, "def", false } }) |case| {
        var fake: Fake = .{ .arena = a, .answers = &.{.{ .status = case[0], .body = body }} };
        var call = fake.call();
        const result = jwk.fetch(&call, "https://keys", case[1]);
        if (case[2]) {
            try testing.expectError(error.OAuth2, result);
            continue;
        }
        const key = try result;
        try expectEqualStrings("def", key.kid);
        try expectEqualStrings("RSA", key.kty);
        try expectEqualStrings("RS256", key.alg);
        try expectEqualStrings("test_n", key.n);
        try expectEqualStrings("test_e", key.e);
    }
}

test "ValidateTokenSignature" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try keySet(a);
    const ed = try edToken(a, "{\"alg\":\"EdDSA\",\"kid\":\"key1\"}", "{}");
    const flipped = try a.dupe(u8, rs256_token);
    flipped[flipped.len - 10] = if (flipped[flipped.len - 10] == 'A') 'B' else 'A';
    for ([_]struct { Bytes, bool }{
        .{ "", true },
        .{ "abc", true },
        .{ try edToken(a, "{\"alg\":\"EdDSA\",\"kid\":\"missing\"}", "{}"), true },
        .{ ed, false },
        .{ rs256_token, false },
        .{ ps256_token, false },
        .{ flipped, true },
        // The alg of the header is not that of the key.
        .{ try edToken(a, "{\"alg\":\"HS256\",\"kid\":\"key2\"}", "{}"), true },
        .{ try edToken(a, "{\"alg\":\"EdDSA\",\"kid\":\"key1\"}", "{\"exp\":1}"), true },
    }) |case| {
        var fake: Fake = .{ .arena = a, .answers = &.{ok(set)} };
        var call = fake.call();
        const result = jwk.validateTokenSignature(&call, case[0], "https://keys");
        if (case[1]) try expect(std.meta.isError(result)) else try result;
    }
}

fn withIdToken(a: Allocator, text: Bytes) !auth.Token {
    var raw: json.Object = .empty;
    try raw.put(a, "id_token", .{ .string = text });
    return .{ .access_token = "A", .raw = raw };
}

test "Apple reads the verified id_token" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var apple = auth.providerByName("apple").?;
    apple.client_id = "app";
    const header = "{\"alg\":\"EdDSA\",\"kid\":\"key1\"}";
    const claims = "{{\"iss\":\"{s}\",\"aud\":{s},\"exp\":{d},\"iat\":{d},\"sub\":\"1\",\"email\":\"u@example.com\",\"email_verified\":\"true\"}}";
    const issuer = "https://appleid.apple.com";
    const set = try keySet(a);
    for ([_]struct { Bytes, Bytes, i64, i64, bool }{
        .{ issuer, "\"app\"", now + 60, now, true },
        .{ issuer, "[\"x\",\"app\"]", now + 60, now, true },
        .{ "https://other", "\"app\"", now + 60, now, false },
        .{ issuer, "\"other\"", now + 60, now, false },
        // Too old, also with the leeway.
        .{ issuer, "\"app\"", now - 600, now, false },
        // Within the leeway, but the check of the signature has none.
        .{ issuer, "\"app\"", now - 60, now, false },
        .{ issuer, "\"app\"", now + 900, now + 600, false },
    }) |case| {
        const text = try edToken(a, header, try std.fmt.allocPrint(a, claims, .{ case[0], case[1], case[2], case[3] }));
        var fake: Fake = .{ .arena = a, .answers = &.{ok(set)} };
        var call = fake.call();
        const result = apple.fetchUser(&call, try withIdToken(a, text));
        if (!case[4]) {
            try testing.expectError(error.OAuth2, result);
            continue;
        }
        const user = try result;
        try expectEqualStrings("1", user.id);
        try expectEqualStrings("u@example.com", user.email);
        try expectEqualStrings("https://appleid.apple.com/auth/keys", fake.requests.items[0].url);
    }
    var fake: Fake = .{ .arena = a, .answers = &.{} };
    var call = fake.call();
    try testing.expectError(error.OAuth2, apple.fetchUser(&call, .{ .access_token = "A" }));
    try expectEqualStrings("empty id_token", call.message);
}

test "OIDC with the id_token: issuers and key set" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var oidc = auth.providerByName("oidc").?;
    oidc.client_id = "app";
    const text = try edToken(a, "{\"alg\":\"EdDSA\",\"kid\":\"key1\"}", "{\"iss\":\"me\",\"aud\":\"app\",\"sub\":\"1\",\"preferred_username\":\"L\",\"email\":\"u@example.com\",\"email_verified\":true}");
    const token = try withIdToken(a, text);
    const set = try keySet(a);
    {
        // No key set configured: nothing is fetched.
        var fake: Fake = .{ .arena = a, .answers = &.{} };
        var call = fake.call();
        const user = try oidc.fetchUser(&call, token);
        try expectEqualStrings("L", user.username);
        try expectEqualStrings("u@example.com", user.email);
    }
    var extra: json.Object = .empty;
    try extra.put(a, "issuers", .{ .array = &.{ .{ .string = "you" }, .{ .string = "me" } } });
    try extra.put(a, "jwksURL", .{ .string = "https://keys" });
    try oidc.setExtra(a, extra);
    {
        var fake: Fake = .{ .arena = a, .answers = &.{ok(set)} };
        var call = fake.call();
        try expectEqualStrings("1", (try oidc.fetchUser(&call, token)).id);
        try expectEqual(1, fake.requests.items.len);
    }
    {
        try extra.put(a, "issuers", .{ .string = "you them" });
        try oidc.setExtra(a, extra);
        var fake: Fake = .{ .arena = a, .answers = &.{} };
        var call = fake.call();
        try testing.expectError(error.OAuth2, oidc.fetchUser(&call, token));
    }
    {
        // With a user info address the id_token is not looked at.
        oidc.user_info_url = "https://me/userinfo";
        var fake: Fake = .{ .arena = a, .answers = &.{ok("{\"sub\":\"2\",\"email\":\"u@example.com\",\"email_verified\":\"1\"}")} };
        var call = fake.call();
        const user = try oidc.fetchUser(&call, token);
        try expectEqualStrings("2", user.id);
        try expectEqualStrings("u@example.com", user.email);
    }
}

test "Microsoft email claims of the id_token" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const header = "{\"alg\":\"none\"}";
    const both = try edToken(a, header, "{\"verified_primary_email\":\"v@x.y\",\"email\":\"e@x.y\",\"xms_edov\":\"1\"}");
    const plain = try edToken(a, header, "{\"email\":\"e@x.y\"}");
    const edov = try edToken(a, header, "{\"email\":\"e@x.y\",\"xms_edov\":true}");
    for ([_]struct { Bytes, Bytes, Bytes }{
        .{ "any_verified", both, "v@x.y" },
        .{ "any_verified", edov, "e@x.y" },
        .{ "any_verified", plain, "" },
        .{ "verified_primary_email", edov, "" },
        .{ "email_and_xms_edov", edov, "e@x.y" },
        .{ "email_and_xms_edov", plain, "" },
        .{ "email", plain, "e@x.y" },
        .{ "other", plain, "m@x.y" },
    }) |case| {
        var microsoft = auth.providerByName("microsoft").?;
        var extra: json.Object = .empty;
        try extra.put(a, "idTokenEmailClaim", .{ .string = case[0] });
        try microsoft.setExtra(a, extra);
        var fake: Fake = .{ .arena = a, .answers = &.{ok("{\"id\":\"1\",\"mail\":\"m@x.y\"}")} };
        var call = fake.call();
        try expectEqualStrings(case[2], (try microsoft.fetchUser(&call, try withIdToken(a, case[1]))).email);
    }
}

test "Apple client secret" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    var point: [65]u8 = undefined;
    _ = try std.fmt.hexToBytes(&point, ec_public);
    const public = try Ecdsa.PublicKey.fromSec1(&point);
    for ([_]Bytes{ ec_pkcs8, ec_sec1 }) |key| {
        const token = try apple_secret.create(a, testing.io, .{ .client_id = "c", .team_id = "t", .key_id = "k", .private_key = key, .now = now, .duration = 10 });
        const parsed = try id_token.parse(a, token);
        try expectEqualStrings("k", id_token.string(parsed.header, "kid"));
        try expectEqualStrings("ES256", id_token.string(parsed.header, "alg"));
        try id_token.validate(parsed.claims, .{ .now = now, .require_exp = true, .iat = true, .issuer = "t", .audience = "https://appleid.apple.com" });
        try expectEqualStrings("c", id_token.string(parsed.claims, "sub"));
        try expectEqual(now + 10, parsed.claims.get("exp").?.integer);
        try Ecdsa.Signature.fromBytes(parsed.signature[0..64].*).verify(parsed.signed, public);
    }
    try testing.expectError(error.InvalidKey, apple_secret.create(a, testing.io, .{ .client_id = "c", .team_id = "t", .key_id = "k", .private_key = "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----", .now = now, .duration = 10 }));
}

// Throwaway keys made with openssl for these tests only.
const rsa_n = "3ve6oAB4tPhtSNSlXYAZOApp8VmKrmvMRayjyGZODhI2E3m1TH5Aheu8k4jgfNFryhW9Xr25bLAu63reKjN0FwEk5RgfmV0-JrrkEuIu8dGCHkx-LNKUouJjo8gFwEK-nqaBGzfSibmKLasI8o5UU6P-9ee4Qcp4u2V5AgGsgs0";
const rs256_token = "eyJhbGciOiJSUzI1NiIsImtpZCI6ImtleTIiLCJ0eXAiOiJKV1QifQ.e30.DWJ_OYkzCub-fL8wZEQ9UNwLSl5_fR5Oia-yQOrCCUoNGK8eOBPa6F-RbYNM_qsvlHNBcvGtRWJPuu18ZARFZyZoCjjVcCM6rQUZycPsBltCi2977lVv40Sb1-STDEHWzZDyf2Go_dQx-rhBcP3oeVQTuXVTPbQa11weYzT9CU8";
const ps256_token = "eyJhbGciOiJQUzI1NiIsImtpZCI6ImtleTMiLCJ0eXAiOiJKV1QifQ.e30.AdXkdW5-_Gen0Xqs1XkOwlWwf_99l0Z9jkvacVb_VjQpM_BSx8vvPimESqNXtVIm5VJkHR9yGvyYHJ3UW1BTE9SDI0blmT3QdxFYjSa9DP3j_pfDUKZtWGh0Qh-Kye7RlSysNp7UqPHqyCTmGoNZprVR1I15UC9ZPwKyPqgVkyY";
const ec_pkcs8 =
    \\-----BEGIN PRIVATE KEY-----
    \\MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgDpUDCihetPQhcdKc
    \\xlQuNCoMEl2ws5J5fLtCMusv+6ihRANCAARTBAf8CXNcRuyA4SPH0ouwleWp5jjD
    \\O2iGe3IS6QrkHPBpSimcfTYr3oN2DTBNSloBK5G9uNw3pYeqYSygIcIY
    \\-----END PRIVATE KEY-----
;
const ec_sec1 =
    \\-----BEGIN EC PRIVATE KEY-----
    \\MHcCAQEEIA6VAwooXrT0IXHSnMZULjQqDBJdsLOSeXy7QjLrL/uooAoGCCqGSM49
    \\AwEHoUQDQgAEUwQH/AlzXEbsgOEjx9KLsJXlqeY4wztohntyEukK5BzwaUopnH02
    \\K96Ddg0wTUpaASuRvbjcN6WHqmEsoCHCGA==
    \\-----END EC PRIVATE KEY-----
;
const ec_public = "04530407fc09735c46ec80e123c7d28bb095e5a9e638c33b68867b7212e90ae41cf0694a299c7d362bde83760d304d4a5a012b91bdb8dc37a587aa612ca021c218";
