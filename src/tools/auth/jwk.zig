// Ported from: tools/auth/internal/jwk/jwk.go
//! JSON Web Key Sets and the signatures their keys verify.
const std = @import("std");
const auth = @import("auth.zig");
const id_token = @import("id_token.zig");
const json = @import("../json.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const rsa = std.crypto.Certificate.rsa;
const Ed25519 = std.crypto.sign.Ed25519;
const sha2 = std.crypto.hash.sha2;

pub const Jwk = struct {
    kty: Bytes = "",
    kid: Bytes = "",
    use: Bytes = "",
    alg: Bytes = "",
    // RSA
    e: Bytes = "",
    n: Bytes = "",
    // Ed25519 (OKP)
    crv: Bytes = "",
    x: Bytes = "",

    pub const PublicKey = union(enum) {
        rsa: struct { exponent: Bytes, modulus: Bytes },
        ed25519: [Ed25519.PublicKey.encoded_length]u8,
    };

    pub fn publicKey(key: Jwk, arena: Allocator) !PublicKey {
        if (std.mem.eql(u8, key.kty, "RSA")) {
            return .{ .rsa = .{ .exponent = try decode(arena, key.e), .modulus = try decode(arena, key.n) } };
        }
        if (std.mem.eql(u8, key.kty, "OKP")) {
            if (!std.mem.eql(u8, key.crv, "Ed25519")) return error.UnsupportedCurve;
            const x = try decode(arena, key.x);
            if (x.len != Ed25519.PublicKey.encoded_length) return error.InvalidKeyLength;
            return .{ .ed25519 = x[0..Ed25519.PublicKey.encoded_length].* };
        }
        return error.UnsupportedKeyType;
    }

    fn decode(arena: Allocator, text: Bytes) ![]const u8 {
        return id_token.decodeBase64(arena, std.mem.trimEnd(u8, text, "="));
    }
};

/// The first key of the set at `jwks_url` with this kid and an alg.
pub fn fetch(call: *auth.Call, jwks_url: Bytes, kid: Bytes) !Jwk {
    const response = try call.send(.{ .url = jwks_url });
    if (response.status >= 400) {
        return call.fail("failed to fetch JSON Web Key Set from {s} ({d}):\n{s}", .{ jwks_url, response.status, response.body });
    }
    const root = json.parse(call.arena, response.body, .strict) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return call.fail("failed to read the JSON Web Key Set: {s}", .{@errorName(err)}),
    };
    const bad = "failed to read the JSON Web Key Set";
    if (root != .object and root != .null) return call.fail(bad, .{});
    const keys: json.Value = root.get("keys") orelse .null;
    if (keys != .array and keys != .null) return call.fail(bad, .{});
    var found: ?Jwk = null;
    for (if (keys == .array) keys.array else &.{}) |item| {
        if (item != .object) return call.fail(bad, .{});
        var key: Jwk = .{};
        inline for (@typeInfo(Jwk).@"struct".field_names) |name| {
            if (item.object.get(name)) |value| switch (value) {
                .string => |s| @field(key, name) = s,
                .null => {},
                else => return call.fail(bad, .{}),
            };
        }
        if (found == null and std.mem.eql(u8, key.kid, kid) and key.alg.len > 0) found = key;
    }
    return found orelse call.fail("missing JWK with kid \"{f}\" and non-empty alg", .{std.zig.fmtString(kid)});
}

/// Whether `signature` over `signed` is that of the key, by the method `alg`.
pub fn verify(alg: Bytes, key: Jwk.PublicKey, signed: Bytes, signature: Bytes) !void {
    switch (key) {
        .ed25519 => |bytes| {
            if (!std.mem.eql(u8, alg, "EdDSA")) return error.InvalidKeyType;
            if (signature.len != Ed25519.Signature.encoded_length) return error.InvalidSignature;
            const public = try Ed25519.PublicKey.fromBytes(bytes);
            // Go verifies without the cofactor.
            try Ed25519.Signature.fromBytes(signature[0..Ed25519.Signature.encoded_length].*).verifyStrict(signed, public);
        },
        .rsa => |parts| {
            if (alg.len != 5) return error.InvalidKeyType;
            const pss = std.mem.startsWith(u8, alg, "PS");
            if (!pss and !std.mem.startsWith(u8, alg, "RS")) return error.InvalidKeyType;
            var modulus = parts.modulus;
            while (modulus.len > 0 and modulus[0] == 0) modulus = modulus[1..];
            var exponent = parts.exponent;
            while (exponent.len > 0 and exponent[0] == 0) exponent = exponent[1..];
            const public = try rsa.PublicKey.fromBytes(exponent, modulus);
            if (std.mem.eql(u8, alg[2..], "256")) return verifyRsa(sha2.Sha256, pss, public, modulus.len, signed, signature);
            if (std.mem.eql(u8, alg[2..], "384")) return verifyRsa(sha2.Sha384, pss, public, modulus.len, signed, signature);
            if (std.mem.eql(u8, alg[2..], "512")) return verifyRsa(sha2.Sha512, pss, public, modulus.len, signed, signature);
            return error.InvalidKeyType;
        },
    }
}

fn verifyRsa(comptime Hash: type, pss: bool, public: rsa.PublicKey, size: usize, signed: Bytes, signature: Bytes) !void {
    if (signature.len != size) return error.InvalidSignature;
    // std knows the size of the key at compile time only. These are the sizes in use.
    switch (size) {
        inline 128, 256, 384, 512 => |len| {
            const sig = signature[0..len];
            if (pss) {
                // A key of 1024 bits is too short for PSS with SHA-512.
                if (len < 2 * Hash.digest_length + 2) return error.InvalidSignature;
                try rsa.PSSSignature.verify(len, sig, signed, public, Hash);
            } else try rsa.PKCS1v1_5Signature.verify(len, sig, signed, public, Hash);
        },
        else => return error.UnsupportedKeySize,
    }
}

/// Checks `token` against the key of the set at `jwks_url` that its header names.
pub fn validateTokenSignature(call: *auth.Call, token: Bytes, jwks_url: Bytes) !void {
    const parsed = try id_token.parse(call.arena, token);
    const kid = id_token.string(parsed.header, "kid");
    if (kid.len == 0) return error.MissingKid;
    const key = try fetch(call, jwks_url, kid);
    if (!std.mem.eql(u8, id_token.string(parsed.header, "alg"), key.alg)) return error.InvalidSigningMethod;
    try verify(key.alg, try key.publicKey(call.arena), parsed.signed, parsed.signature);
    try id_token.validate(parsed.claims, .{ .now = call.now.unix() });
}
