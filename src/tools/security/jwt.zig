// Ported from: tools/security/jwt.go
const std = @import("std");
const json = @import("../json.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const codec = std.base64.url_safe_no_pad;
const Hmac = @import("sha256.zig").HmacSha256;

fn decode(allocator: Allocator, source: Bytes) !Bytes {
    const out = try allocator.alloc(u8, try codec.Decoder.calcSizeForSlice(source));
    try codec.Decoder.decode(out, source);
    return out;
}
// jwt/v5 signs encoding/json v1 bytes, including its HTML and JS escapes.
fn signingBytes(allocator: Allocator, source: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    for (source, 0..) |b, i| {
        if (i < start) continue;
        const escape: Bytes = switch (b) {
            '<' => "\\u003c",
            '>' => "\\u003e",
            '&' => "\\u0026",
            0xe2 => if (std.mem.startsWith(u8, source[i..], "\u{2028}")) "\\u2028" else if (std.mem.startsWith(u8, source[i..], "\u{2029}")) "\\u2029" else continue,
            else => continue,
        };
        try out.appendSlice(allocator, source[start..i]);
        try out.appendSlice(allocator, escape);
        start = i + @as(usize, if (b == 0xe2) 3 else 1);
    }
    if (start == 0) return source;
    try out.appendSlice(allocator, source[start..]);
    return out.items;
}
/// Arena owns token and scratch. Both input times use nanoseconds.
pub fn createNanos(arena: Allocator, payload: json.Object, key: Bytes, now_ns: i96, duration_ns: i64) !Bytes {
    const expires = std.math.lossyCast(i64, @divFloor(@as(i128, now_ns) + duration_ns, 1_000_000_000));
    return create(arena, payload, key, expires, 0);
}
/// Arena owns token and scratch. Both input times use seconds.
pub fn create(allocator: Allocator, payload: json.Object, key: Bytes, now: i64, duration: i64) !Bytes {
    var claims: json.Value = .{ .object = .empty };
    try claims.object.put(allocator, "exp", .{ .integer = now +| duration });
    for (payload.keys(), payload.values()) |k, v| try claims.object.put(allocator, k, v);
    var body = std.Io.Writer.Allocating.init(allocator);
    try @import("../types/json.zig").write(allocator, claims, &body.writer);
    var out = std.Io.Writer.Allocating.init(allocator);
    try out.writer.writeAll("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.");
    try codec.Encoder.encodeWriter(&out.writer, try signingBytes(allocator, body.written()));
    var mac: [32]u8 = undefined;
    Hmac.create(&mac, out.written(), key);
    try out.writer.writeByte('.');
    try codec.Encoder.encodeWriter(&out.writer, &mac);
    return out.written();
}
/// The parts of a token beside its claims, borrowed from the token and the arena.
pub const Parts = struct {
    algorithm: Bytes,
    signed: Bytes,
    signature: Bytes,

    /// Checks the signature and the times of claims that `parseUnverified` gave.
    pub fn verify(parts: Parts, claims: json.Object, key: Bytes, now: i64) !void {
        if (!std.mem.eql(u8, parts.algorithm, "HS256")) return error.InvalidToken;
        var mac: [32]u8 = undefined;
        Hmac.create(&mac, parts.signed, key);
        if (parts.signature.len != 32 or !std.crypto.timing_safe.eql([32]u8, mac, parts.signature[0..32].*)) return error.InvalidSignature;
        try validate(claims, now, false);
    }
};
fn parse(allocator: Allocator, token: Bytes, out: *json.Object) !Parts {
    var parts = std.mem.splitScalar(u8, token, '.');
    const header = parts.next().?; // A split gives at least one part.
    const body = parts.next() orelse return error.InvalidToken;
    const sig = parts.next() orelse return error.InvalidToken;
    if (parts.next() != null) return error.InvalidToken;
    const header_value = try json.parse(allocator, try decode(allocator, header), .{});
    const claims = try json.parse(allocator, try decode(allocator, body), .{});
    if (claims != .object) return error.InvalidToken;
    out.* = claims.object;
    const alg = header_value.get("alg") orelse return error.InvalidToken;
    if (alg != .string) return error.InvalidToken;
    return .{ .algorithm = alg.string, .signed = token[0 .. header.len + 1 + body.len], .signature = try decode(allocator, sig) };
}
fn validate(claims: json.Object, now: i64, check_iat: bool) !void {
    for ([_]Bytes{ "exp", "nbf", "iat" }, 0..) |k, i| {
        if (i == 2 and !check_iat) break;
        const v = claims.get(k) orelse continue;
        const n = v.number() orelse return error.InvalidTime;
        if (n == 0) continue;
        const t: f64 = @floatFromInt(now);
        if (i == 0 and t >= @floor(n)) return error.Expired;
        if (i != 0 and t < @floor(n)) return error.NotYetValid;
    }
}
pub fn verify(allocator: Allocator, token: Bytes, key: Bytes, now: i64) !json.Object {
    var claims: json.Object = .empty;
    const parts = try parse(allocator, token, &claims);
    try parts.verify(claims, key, now);
    return claims;
}
/// Never authorize from these claims. Like Go, retain parsed claims on time errors.
pub fn parseUnverified(allocator: Allocator, token: Bytes, now: i64, out: *json.Object) !Parts {
    out.* = .empty;
    const parts = try parse(allocator, token, out);
    for ([_]Bytes{ "HS256", "HS384", "HS512", "ES256", "ES384", "ES512", "RS256", "RS384", "RS512", "PS256", "PS384", "PS512", "EdDSA", "none" }) |method| {
        if (std.mem.eql(u8, parts.algorithm, method)) break;
    } else return error.InvalidToken;
    try validate(out.*, now, true);
    return parts;
}
test "ParseJWT and ParseUnverifiedJWT" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const now = 1800000000;
    const tokens = [_]Bytes{
        "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJuYW1lIjoidGVzdCJ9",
        "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJuYW1lIjoidGVzdCIsImV4cCI6MTUxNjIzOTAyMn0.xYHirwESfSEW3Cq2BL47CEASvD_p_ps3QCA54XtNktU",
        "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJuYW1lIjoidGVzdCJ9.ml0QsTms3K9wMygTu41ZhKlTyjmW9zHQtoS8FUsCCjU",
        "eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.eyJuYW1lIjoidGVzdCIsImV4cCI6MjUyNDYwNDQ2MX0.VIEO73GP5QRQOSfHgQhaqeuYqcx59vL3xlxmFP-fytQ",
    };
    for (tokens, 0..) |token, i| {
        var claims: json.Object = .empty;
        if (parseUnverified(allocator, token, now, &claims)) |_| {
            try std.testing.expect(i >= 2);
        } else |_| try std.testing.expect(i < 2);
        try std.testing.expect(claims.count() == ([_]usize{ 0, 2, 1, 2 })[i]);
        if (i > 0) try std.testing.expectEqualStrings("test", claims.get("name").?.string);
        if (verify(allocator, token, "test", now)) |v| {
            try std.testing.expect(i >= 2 and v.count() == claims.count());
            try std.testing.expectEqualStrings("test", v.get("name").?.string);
            if (i == 3) try std.testing.expect(v.get("exp").?.integer == 2524604461);
        } else |_| try std.testing.expect(i < 2);
        if (i == 1 or i == 3) try std.testing.expectError(error.InvalidSignature, verify(allocator, token, "invalid", now));
    }
}
test "NewJWT" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var payload: json.Object = .empty;
    try std.testing.expectError(error.Expired, verify(allocator, try create(allocator, payload, "", 100, 0), "", 100));
    for ([_]Bytes{ "", "test" }) |key| {
        if (key.len > 0) try payload.put(allocator, "name", .{ .string = "test" });
        const claims = try verify(allocator, try create(allocator, payload, key, 100, 10), key, 100);
        try std.testing.expect(claims.get("exp").?.integer == 110);
        if (key.len > 0) try std.testing.expectEqualStrings("test", claims.get("name").?.string);
    }
}

test "subsecond expiration, iat, nbf and payload overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var claims: json.Object = .empty;
    try claims.put(allocator, "iat", .{ .integer = 101 });
    const token = try createNanos(allocator, claims, "key", 100_900_000_000, 200_000_000);
    const verified = try verify(allocator, token, "key", 100);
    try std.testing.expect(verified.get("exp").?.integer == 101);
    var unverified: json.Object = .empty;
    try std.testing.expectError(error.NotYetValid, parseUnverified(allocator, token, 100, &unverified));
    try std.testing.expect(unverified.count() == 2);
    try claims.put(allocator, "nbf", .{ .integer = 101 });
    try claims.put(allocator, "exp", .{ .integer = 105 });
    const updated = try create(allocator, claims, "key", 100, 0);
    try std.testing.expectError(error.NotYetValid, verify(allocator, updated, "key", 100));
    _ = try verify(allocator, updated, "key", 101);
    try std.testing.expectError(error.Expired, verify(allocator, updated, "key", 105));
}
