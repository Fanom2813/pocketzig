// Ported from: tools/auth/apple.go, microsoft.go, oidc.go, github.com/golang-jwt/jwt/v5 parser.go, validator.go
//! Reading and checking the id_token of OpenID Connect.
const std = @import("std");
const auth = @import("auth.zig");
const jwk = @import("jwk.zig");
const Provider = @import("Provider.zig");
const json = @import("../json.zig");
const crypto = @import("../security/crypto.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// A token in its parts, not verified.
pub const Parsed = struct {
    header: json.Object,
    claims: json.Object,
    /// "header.claims", what the signature is over.
    signed: Bytes,
    signature: Bytes,
};

pub fn decodeBase64(arena: Allocator, text: Bytes) ![]const u8 {
    const codec = std.base64.url_safe_no_pad.Decoder;
    const out = try arena.alloc(u8, try codec.calcSizeForSlice(text));
    try codec.decode(out, text);
    return out;
}

fn decodeObject(arena: Allocator, text: Bytes) !json.Object {
    const value = try json.parse(arena, try decodeBase64(arena, text), .{});
    return switch (value) {
        .object => |o| o,
        .null => .empty,
        else => error.InvalidToken,
    };
}

pub fn parse(arena: Allocator, token: Bytes) !Parsed {
    var parts = std.mem.splitScalar(u8, token, '.');
    const header = parts.first();
    const claims = parts.next() orelse return error.InvalidToken;
    const signature = parts.next() orelse return error.InvalidToken;
    if (parts.next() != null) return error.InvalidToken;
    const out: Parsed = .{
        .header = try decodeObject(arena, header),
        .claims = try decodeObject(arena, claims),
        .signed = token[0 .. header.len + 1 + claims.len],
        .signature = try decodeBase64(arena, signature),
    };
    const alg = out.header.get("alg") orelse return error.InvalidToken;
    if (alg != .string) return error.InvalidToken;
    for ([_]Bytes{ "HS256", "HS384", "HS512", "ES256", "ES384", "ES512", "RS256", "RS384", "RS512", "PS256", "PS384", "PS512", "EdDSA", "none" }) |known| {
        if (std.mem.eql(u8, alg.string, known)) return out;
    }
    return error.InvalidToken;
}

pub fn string(claims: json.Object, name: Bytes) Bytes {
    const found = claims.get(name) orelse return "";
    return if (found == .string) found.string else "";
}

/// A date claim in whole seconds. Absent and 0 are the same, as in jwt/v5.
fn date(claims: json.Object, name: Bytes) !?f64 {
    const found = claims.get(name) orelse return null;
    const n = found.number() orelse return error.InvalidClaim;
    return if (n == 0) null else @floor(n);
}

pub const Checks = struct {
    now: i64,
    leeway: i64 = 0,
    require_exp: bool = false,
    iat: bool = false,
    issuer: ?Bytes = null,
    audience: ?Bytes = null,
};

fn hasAudience(claims: json.Object, want: Bytes) !bool {
    const found = claims.get("aud") orelse return false;
    switch (found) {
        .string => |s| return crypto.equal(s, want),
        .array => |items| {
            var has = false;
            for (items) |item| {
                if (item != .string) return error.InvalidClaim;
                if (crypto.equal(item.string, want)) has = true;
            }
            return has;
        },
        .null => return false,
        else => return error.InvalidClaim,
    }
}

pub fn validate(claims: json.Object, checks: Checks) !void {
    const now: f64 = @floatFromInt(checks.now);
    const leeway: f64 = @floatFromInt(checks.leeway);
    if (try date(claims, "exp")) |exp| {
        if (now >= exp + leeway) return error.Expired;
    } else if (checks.require_exp) return error.MissingClaim;
    if (try date(claims, "nbf")) |nbf| {
        if (now + leeway < nbf) return error.NotYetValid;
    }
    if (checks.iat) {
        if (try date(claims, "iat")) |iat| {
            if (now + leeway < iat) return error.UsedBeforeIssued;
        }
    }
    if (checks.issuer) |want| {
        const found = claims.get("iss") orelse return error.InvalidIssuer;
        if (found != .string or !std.mem.eql(u8, found.string, want)) return error.InvalidIssuer;
    }
    if (checks.audience) |want| {
        if (!try hasAudience(claims, want)) return error.InvalidAudience;
    }
}

const Checked = struct { text: Bytes, claims: json.Object };

fn checked(call: *auth.Call, token: auth.Token, empty: Bytes, checks: Checks) !Checked {
    const text = token.extra("id_token");
    if (text.len == 0) return call.fail("{s}", .{empty});
    const parsed = parse(call.arena, text) catch |err| return reject(call, err);
    validate(parsed.claims, checks) catch |err| return reject(call, err);
    return .{ .text = text, .claims = parsed.claims };
}

fn reject(call: *auth.Call, err: anyerror) error{ OAuth2, OutOfMemory } {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return call.fail("invalid id_token: {s}", .{@errorName(err)});
}

fn verifySignature(call: *auth.Call, token: Bytes, jwks_url: Bytes) !void {
    jwk.validateTokenSignature(call, token, jwks_url) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        error.OAuth2 => return call.fail("id_token validation failed: {s}", .{call.message}),
        else => return call.fail("id_token validation failed: {s}", .{@errorName(err)}),
    };
}

fn toJson(arena: Allocator, claims: json.Object) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    try (json.Value{ .object = claims }).writeOrdered(arena, &out.writer, true);
    return out.written();
}

/// Apple puts the user in the id_token, which is verified against its keys.
pub fn appleClaims(provider: *const Provider, call: *auth.Call, token: auth.Token) !Bytes {
    const found = try checked(call, token, "empty id_token", .{
        .now = call.now.unix(),
        .leeway = provider.leeway,
        .require_exp = true,
        .iat = true,
        .issuer = "https://appleid.apple.com",
        .audience = provider.client_id,
    });
    try verifySignature(call, found.text, provider.jwks_url);
    return toJson(call.arena, found.claims);
}

/// Go's `cast.ToStringSlice` for what JSON can hold.
fn isListed(arena: Allocator, list: json.Value, want: Bytes) !?bool {
    switch (list) {
        .string => |s| {
            var words = std.mem.tokenizeAny(u8, s, " \t\r\n");
            var any: ?bool = null;
            while (words.next()) |word| any = (any orelse false) or crypto.equal(word, want);
            return any;
        },
        .array => |items| {
            var any: ?bool = null;
            for (items) |item| {
                const text = switch (item) {
                    .string => |s| s,
                    .integer => |n| try std.fmt.allocPrint(arena, "{d}", .{n}),
                    .bool => |b| if (b) "true" else "false",
                    else => "",
                };
                any = (any orelse false) or crypto.equal(text, want);
            }
            return any;
        },
        else => return null,
    }
}

/// The claims of an OIDC provider that has no user info address.
pub fn oidcClaims(provider: *const Provider, call: *auth.Call, token: auth.Token) !Bytes {
    const found = try checked(call, token, "empty or invalid id_token", .{
        .now = call.now.unix(),
        .leeway = provider.leeway,
        .iat = true,
        .audience = provider.client_id,
    });
    if (provider.extra.get("issuers")) |issuers| {
        const listed = try isListed(call.arena, issuers, string(found.claims, "iss"));
        if (listed == false) return call.fail("iss must be one of the configured issuers, got \"{f}\"", .{std.zig.fmtString(string(found.claims, "iss"))});
    }
    const jwks_url = string(provider.extra, "jwksURL");
    if (jwks_url.len > 0) try verifySignature(call, found.text, jwks_url);
    return toJson(call.arena, found.claims);
}

/// The claims of a token that came straight from the token endpoint over TLS, so it is not verified.
/// Null when there is none or it has expired.
pub fn trustedClaims(provider: *const Provider, call: *auth.Call, token: auth.Token) Allocator.Error!?json.Object {
    const text = token.extra("id_token");
    if (text.len == 0) return null;
    const parsed = parse(call.arena, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    validate(parsed.claims, .{ .now = call.now.unix(), .leeway = provider.leeway, .iat = true }) catch return null;
    return parsed.claims;
}
