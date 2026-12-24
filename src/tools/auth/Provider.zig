// Partial port of: tools/auth/base_provider.go, golang.org/x/oauth2 (missing: the http.Client of a token, `Client.send` with `authorization` does that)
//! One OAuth2 provider: a copy of its table entry, filled with the settings of a collection.
//! The strings are borrowed and must live as long as the provider is used.
const Provider = @This();
const std = @import("std");
const auth = @import("auth.zig");
const url = @import("url.zig");
const users = @import("user.zig");
const id_token = @import("id_token.zig");
const json = @import("../json.zig");
const DateTime = @import("../types/DateTime.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

/// What a provider does differently from the others, apart from where its fields are.
pub const Kind = enum {
    plain,
    apple,
    bitbucket,
    box,
    discord,
    gitea,
    gitee,
    github,
    gitlab,
    instagram,
    linear,
    mailcow,
    microsoft,
    monday,
    notion,
    oidc,
    trakt,
    twitch,
    vk,
    wakatime,
    yandex,
};

name: Bytes,
display_name: Bytes = "",
logo: Bytes = "",
order: u8 = 0,
pkce: bool = false,
kind: Kind = .plain,
scopes: []const Bytes = &.{},
auth_url: Bytes = "",
token_url: Bytes = "",
user_info_url: Bytes = "",
jwks_url: Bytes = "",
user: users.Mapping = .{},
client_id: Bytes = "",
client_secret: Bytes = "",
redirect_url: Bytes = "",
/// The custom options of a collection, as they were stored.
extra: json.Object = .empty,
/// How far the clock of an id_token issuer may be off; PB_ID_TOKEN_LEEWAY in PocketBase.
leeway: i64 = 5 * 60,

/// Go's SetExtra. Microsoft needs the "openid" scope to read the email of the id_token.
pub fn setExtra(self: *Provider, arena: Allocator, extra: json.Object) Allocator.Error!void {
    self.extra = extra;
    if (self.kind != .microsoft) return;
    const claim = extra.get("idTokenEmailClaim") orelse return;
    if (claim == .null or (claim == .string and claim.string.len == 0)) return;
    for (self.scopes) |scope| {
        if (std.mem.eql(u8, scope, "openid")) return;
    }
    const scopes = try arena.alloc(Bytes, self.scopes.len + 1);
    @memcpy(scopes[0..self.scopes.len], self.scopes);
    scopes[self.scopes.len] = "openid";
    self.scopes = scopes;
}

/// The address of the consent page. `options` are more query parameters, like those of PKCE.
pub fn buildAuthUrl(self: *const Provider, arena: Allocator, state: Bytes, options: []const url.Param) Allocator.Error!Bytes {
    var params: std.ArrayList(url.Param) = .empty;
    try params.append(arena, .{ .name = "response_type", .value = "code" });
    try params.append(arena, .{ .name = "client_id", .value = self.client_id });
    if (self.redirect_url.len > 0) try params.append(arena, .{ .name = "redirect_uri", .value = self.redirect_url });
    if (self.scopes.len > 0) try params.append(arena, .{ .name = "scope", .value = try std.mem.join(arena, " ", self.scopes) });
    if (state.len > 0) try params.append(arena, .{ .name = "state", .value = state });
    for (options) |option| try url.set(arena, &params, option);
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    // The writer of an arena fails only for want of memory.
    w.writeAll(self.auth_url) catch return error.OutOfMemory;
    w.writeByte(if (std.mem.findScalar(u8, self.auth_url, '?') != null) '&' else '?') catch return error.OutOfMemory;
    url.encode(w, params.items) catch return error.OutOfMemory;
    return out.written();
}

/// Exchanges the code of the redirect for a token. `options` holds the "code_verifier" of PKCE.
pub fn fetchToken(self: *const Provider, call: *auth.Call, code: Bytes, options: []const url.Param) !auth.Token {
    const arena = call.arena;
    var params: std.ArrayList(url.Param) = .empty;
    try params.append(arena, .{ .name = "grant_type", .value = "authorization_code" });
    try params.append(arena, .{ .name = "code", .value = code });
    if (self.redirect_url.len > 0) try params.append(arena, .{ .name = "redirect_uri", .value = self.redirect_url });
    for (options) |option| try url.set(arena, &params, option);

    // Providers want the client in a header or in the body. Like Go, try the header first.
    return self.roundTrip(call, params, true) catch |err| switch (err) {
        error.OAuth2 => self.roundTrip(call, params, false),
        else => err,
    };
}

fn roundTrip(self: *const Provider, call: *auth.Call, base: std.ArrayList(url.Param), in_header: bool) !auth.Token {
    const arena = call.arena;
    var params: std.ArrayList(url.Param) = .empty;
    try params.appendSlice(arena, base.items);
    var headers: std.ArrayList(auth.Header) = .empty;
    try headers.append(arena, .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" });
    if (in_header) {
        var pair: Writer.Allocating = .init(arena);
        url.escape(&pair.writer, self.client_id) catch return error.OutOfMemory;
        pair.writer.writeByte(':') catch return error.OutOfMemory;
        url.escape(&pair.writer, self.client_secret) catch return error.OutOfMemory;
        const codec = std.base64.standard.Encoder;
        const encoded = try arena.alloc(u8, codec.calcSize(pair.written().len));
        try headers.append(arena, .{ .name = "Authorization", .value = try std.mem.concat(arena, u8, &.{ "Basic ", codec.encode(encoded, pair.written()) }) });
    } else {
        if (self.client_id.len > 0) try url.set(arena, &params, .{ .name = "client_id", .value = self.client_id });
        if (self.client_secret.len > 0) try url.set(arena, &params, .{ .name = "client_secret", .value = self.client_secret });
    }
    var body: Writer.Allocating = .init(arena);
    url.encode(&body.writer, params.items) catch return error.OutOfMemory;
    const response = try call.send(.{ .method = .POST, .url = self.token_url, .headers = headers.items, .body = body.written() });
    return parseToken(call, response);
}

fn retrieveFailed(call: *auth.Call, response: auth.Response) error{ OAuth2, OutOfMemory } {
    const status = std.enums.fromInt(std.http.Status, std.math.cast(u10, response.status) orelse 0);
    const phrase = if (status) |s| s.phrase() orelse "" else "";
    return call.fail("oauth2: cannot fetch token: {d} {s}\nResponse: {s}", .{ response.status, phrase, response.body });
}

const Field = enum { access_token, token_type, refresh_token, expires_in, @"error", error_description, error_uri };

fn parseToken(call: *auth.Call, response: auth.Response) !auth.Token {
    const arena = call.arena;
    const failed = response.status < 200 or response.status > 299;
    var media = response.content_type;
    if (std.mem.findScalar(u8, media, ';')) |end| media = media[0..end];
    media = std.mem.trim(u8, media, " \t");

    var fields: std.enums.EnumArray(Field, Bytes) = .initFill("");
    var raw: json.Object = .empty;
    var expires: i64 = 0;
    if (std.ascii.eqlIgnoreCase(media, "application/x-www-form-urlencoded") or std.ascii.eqlIgnoreCase(media, "text/plain")) {
        const values = url.parseQuery(arena, response.body) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (failed) return retrieveFailed(call, response);
            return call.fail("oauth2: cannot parse response: {s}", .{@errorName(err)});
        };
        for (values) |param| {
            try raw.put(arena, param.name, .{ .string = param.value });
            if (std.meta.stringToEnum(Field, param.name)) |field| fields.set(field, param.value);
        }
        expires = std.fmt.parseInt(i64, fields.get(.expires_in), 10) catch 0;
    } else {
        const bad = "oauth2: cannot parse json";
        const parsed: json.Value = json.parse(arena, response.body, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (failed) return retrieveFailed(call, response);
            return call.fail(bad, .{});
        };
        if (parsed != .object) return if (failed) retrieveFailed(call, response) else call.fail(bad, .{});
        raw = parsed.object;
        for (raw.keys(), raw.values()) |key, item| {
            // Go's encoding/json matches the names whatever their case.
            const field = for (std.enums.values(Field)) |field| {
                if (std.ascii.eqlIgnoreCase(key, @tagName(field))) break field;
            } else continue;
            if (item == .null) continue;
            if (field == .expires_in) {
                expires = switch (item) {
                    .integer => |n| n,
                    .string => |s| std.fmt.parseInt(i64, s, 10) catch return call.fail(bad, .{}),
                    else => return call.fail(bad, .{}),
                };
                expires = @min(expires, std.math.maxInt(i32));
            } else {
                if (item != .string) return call.fail(bad, .{});
                fields.set(field, item.string);
            }
        }
    }

    const code = fields.get(.@"error");
    if (code.len > 0) {
        const description = fields.get(.error_description);
        const link = fields.get(.error_uri);
        var out: Writer.Allocating = .init(arena);
        out.writer.print("oauth2: \"{f}\"", .{std.zig.fmtString(code)}) catch return error.OutOfMemory;
        for ([_]Bytes{ description, link }) |more| {
            if (more.len > 0) out.writer.print(" \"{f}\"", .{std.zig.fmtString(more)}) catch return error.OutOfMemory;
        }
        call.message = out.written();
        return error.OAuth2;
    }
    if (failed) return retrieveFailed(call, response);
    if (fields.get(.access_token).len == 0) return call.fail("oauth2: server response missing access_token", .{});

    var token: auth.Token = .{
        .access_token = fields.get(.access_token),
        .token_type = fields.get(.token_type),
        .refresh_token = fields.get(.refresh_token),
        .raw = raw,
    };
    // A number of seconds that no date can hold means no expiry.
    if (expires != 0) {
        if (std.math.mul(i64, expires, std.time.ns_per_s)) |nanos| token.expiry = call.now.add(nanos) else |_| {}
    }
    return token;
}

/// The headers of a request on behalf of the user, followed by `more`.
pub fn authorization(arena: Allocator, token: auth.Token, more: []const auth.Header) Allocator.Error![]const auth.Header {
    const headers = try arena.alloc(auth.Header, more.len + 1);
    headers[0] = .{ .name = "Authorization", .value = try std.mem.concat(arena, u8, &.{ token.scheme(), " ", token.access_token }) };
    @memcpy(headers[1..], more);
    return headers;
}

/// The bytes the provider says about the user, or the claims of the id_token as JSON.
pub fn fetchRawUserInfo(self: *const Provider, call: *auth.Call, token: auth.Token) !Bytes {
    const json_type: auth.Header = .{ .name = "Content-Type", .value = "application/json" };
    var request: auth.Request = .{ .url = self.user_info_url };
    var more: []const auth.Header = &.{};
    switch (self.kind) {
        .apple => return id_token.appleClaims(self, call, token),
        .oidc => if (self.user_info_url.len == 0) return id_token.oidcClaims(self, call, token),
        .monday => {
            request.method = .POST;
            request.body = "{\"query\": \"query { me { id enabled name email is_verified photo_small }}\"}";
            more = &.{json_type};
        },
        .linear => {
            request.method = .POST;
            request.body = "{\"query\": \"query Me { viewer { id displayName name email avatarUrl active } }\"}";
            more = &.{json_type};
        },
        .notion => more = &.{.{ .name = "Notion-Version", .value = "2022-06-28" }},
        .trakt => more = try call.arena.dupe(auth.Header, &.{
            .{ .name = "Content-type", .value = "application/json" },
            .{ .name = "trakt-api-key", .value = self.client_id },
            .{ .name = "trakt-api-version", .value = "2" },
        }),
        .twitch => more = try call.arena.dupe(auth.Header, &.{.{ .name = "Client-Id", .value = self.client_id }}),
        else => {},
    }
    request.headers = try authorization(call.arena, token, more);
    const response = try call.send(request);
    if (response.status >= 400) {
        return call.fail("failed to fetch OAuth2 user profile via {s} ({d}):\n{s}", .{ self.user_info_url, response.status, response.body });
    }
    return response.body;
}

/// The user in the shape PocketBase knows.
pub fn fetchUser(self: *const Provider, call: *auth.Call, token: auth.Token) !auth.User {
    return users.fetch(self, call, token);
}
