// Partial port of: forms/apple_client_secret_create.go (missing: the validation of the form)
//! Apple's client secret: a JWT signed with the key of the developer account (ES256).
const std = @import("std");
const json = @import("../json.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const codec = std.base64.url_safe_no_pad.Encoder;

pub const Options = struct {
    client_id: Bytes,
    team_id: Bytes,
    key_id: Bytes,
    /// PEM, "PRIVATE KEY" (PKCS #8) as Apple hands it out, or "EC PRIVATE KEY" (SEC 1).
    private_key: Bytes,
    /// Unix seconds.
    now: i64,
    /// Seconds.
    duration: i64,
};

/// One DER element: its tag, its content, and what follows it.
fn element(der: Bytes, tag: u8) error{InvalidKey}!struct { content: Bytes, rest: Bytes } {
    if (der.len < 2 or der[0] != tag) return error.InvalidKey;
    var len: usize = der[1];
    var start: usize = 2;
    if (len >= 0x80) {
        // A key is far shorter than what two bytes can count.
        const count = len & 0x7f;
        if (count == 0 or count > 2 or der.len < 2 + count) return error.InvalidKey;
        len = 0;
        for (der[2..][0..count]) |b| len = len << 8 | b;
        start += count;
    }
    if (der.len - start < len) return error.InvalidKey;
    return .{ .content = der[start..][0..len], .rest = der[start + len ..] };
}

const oid_ec_public_key = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
const oid_p256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
const sequence = 0x30;
const integer = 0x02;
const octets = 0x04;
const object_id = 0x06;

/// The 32 bytes of the secret in an ECPrivateKey (SEC 1).
fn sec1(der: Bytes) error{InvalidKey}![32]u8 {
    const outer = try element(der, sequence);
    const version = try element(outer.content, integer);
    const secret = (try element(version.rest, octets)).content;
    if (secret.len > 32) return error.InvalidKey;
    var out: [32]u8 = @splat(0);
    @memcpy(out[32 - secret.len ..], secret);
    return out;
}

fn pkcs8(der: Bytes) error{InvalidKey}![32]u8 {
    const outer = try element(der, sequence);
    const version = try element(outer.content, integer);
    const algorithm = try element(version.rest, sequence);
    const kind = try element(algorithm.content, object_id);
    const curve = try element(kind.rest, object_id);
    if (!std.mem.eql(u8, kind.content, &oid_ec_public_key) or !std.mem.eql(u8, curve.content, &oid_p256)) return error.InvalidKey;
    return sec1((try element(algorithm.rest, octets)).content);
}

fn privateKey(arena: Allocator, pem: Bytes) !Ecdsa.KeyPair {
    for ([_]Bytes{ "PRIVATE KEY", "EC PRIVATE KEY" }, 0..) |label, i| {
        const begin = try std.mem.concat(arena, u8, &.{ "-----BEGIN ", label, "-----" });
        const start = (std.mem.find(u8, pem, begin) orelse continue) + begin.len;
        const end = std.mem.findPos(u8, pem, start, "-----END ") orelse return error.InvalidKey;
        const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
        const der = try arena.alloc(u8, (end - start) / 4 * 3 + 3);
        const len = decoder.decode(der, pem[start..end]) catch return error.InvalidKey;
        const bytes = if (i == 0) try pkcs8(der[0..len]) else try sec1(der[0..len]);
        const secret = Ecdsa.SecretKey.fromBytes(bytes) catch return error.InvalidKey;
        return Ecdsa.KeyPair.fromSecretKey(secret) catch error.InvalidKey;
    }
    return error.InvalidKey;
}

fn encode(arena: Allocator, bytes: Bytes) ![]const u8 {
    return codec.encode(try arena.alloc(u8, codec.calcSize(bytes.len)), bytes);
}

/// The signed token. `arena` owns it and what was needed to make it.
pub fn create(arena: Allocator, io: std.Io, options: Options) !Bytes {
    const pair = try privateKey(arena, std.mem.trim(u8, options.private_key, " \t\r\n"));
    var header: std.Io.Writer.Allocating = .init(arena);
    try header.writer.writeAll("{\"alg\":\"ES256\",\"kid\":");
    try json.writeString(&header.writer, options.key_id);
    try header.writer.writeAll(",\"typ\":\"JWT\"}");
    var claims: std.Io.Writer.Allocating = .init(arena);
    const w = &claims.writer;
    try w.writeAll("{\"iss\":");
    try json.writeString(w, options.team_id);
    try w.writeAll(",\"sub\":");
    try json.writeString(w, options.client_id);
    try w.print(",\"aud\":[\"https://appleid.apple.com\"],\"exp\":{d},\"iat\":{d}}}", .{ options.now +| options.duration, options.now });
    const signed = try std.mem.concat(arena, u8, &.{ try encode(arena, header.written()), ".", try encode(arena, claims.written()) });
    var random: [Ecdsa.noise_length]u8 = undefined;
    io.random(&random);
    const signature = (try pair.sign(signed, random)).toBytes();
    return std.mem.concat(arena, u8, &.{ signed, ".", try encode(arena, &signature) });
}
