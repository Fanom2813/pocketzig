// Ported from: tools/security/encrypt.go (PocketBase 32-byte keys)
const std = @import("std");
const gcm = std.crypto.aead.aes_gcm;
const codec = std.base64.standard;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Caller owns the encoded nonce, ciphertext and tag.
pub fn encrypt(allocator: Allocator, io: std.Io, msg: Bytes, key: Bytes) !Bytes {
    if (key.len != 32) return error.InvalidKey;
    const raw = try allocator.alloc(u8, msg.len + 28);
    defer allocator.free(raw);
    try io.randomSecure(raw[0..12]);
    const end = msg.len + 12;
    const Gcm = gcm.Aes256Gcm;
    Gcm.encrypt(raw[12..end], raw[end..][0..16], msg, "", raw[0..12].*, key[0..Gcm.key_length].*);
    return codec.Encoder.encode(try allocator.alloc(u8, codec.Encoder.calcSize(raw.len)), raw);
}
/// Caller owns plaintext.
pub fn decrypt(allocator: Allocator, encoded: Bytes, key: Bytes) ![]u8 {
    if (key.len != 32) return error.InvalidKey;
    const n = codec.Decoder.calcSizeForSlice(encoded) catch return error.InvalidCiphertext;
    if (n < 28) return error.InvalidCiphertext;
    const raw = try allocator.alloc(u8, n);
    defer allocator.free(raw);
    codec.Decoder.decode(raw, encoded) catch return error.InvalidCiphertext;
    const msg = try allocator.alloc(u8, n - 28);
    errdefer allocator.free(msg);
    const Gcm = gcm.Aes256Gcm;
    try Gcm.decrypt(msg, raw[12 .. n - 16], raw[n - 16 ..][0..16].*, "", raw[0..12].*, key[0..Gcm.key_length].*);
    return msg;
}
test "Encrypt and Decrypt" {
    const allocator = std.testing.allocator;
    const key = "abcdabcdabcdabcdabcdabcdabcdabcd";
    try std.testing.expectError(error.InvalidKey, encrypt(allocator, std.testing.io, "", ""));
    try std.testing.expectError(error.InvalidKey, encrypt(allocator, std.testing.io, "123", "test"));
    try std.testing.expectError(error.InvalidKey, decrypt(allocator, "", ""));
    try std.testing.expectError(error.InvalidKey, decrypt(allocator, "123", "test"));
    try std.testing.expectError(error.InvalidCiphertext, decrypt(allocator, "8kcEqilvvYKYcfnSr0aSC54gmnQCsB02SaB8ATlnA==", key));
    const ct = try encrypt(allocator, std.testing.io, "123", key);
    defer allocator.free(ct);
    for ([_]Bytes{ ct, "8kcEqilvv+YKYcfnSr0aSC54gmnQCsB02SaB8ATlnA==" }) |s| {
        const msg = try decrypt(allocator, s, key);
        defer allocator.free(msg);
        try std.testing.expectEqualStrings("123", msg);
    }
}

test "PocketBase key size and authentication failure" {
    const allocator = std.testing.allocator;
    for ([_]Bytes{ "1234567890123456", "123456789012345678901234" }) |key| {
        try std.testing.expectError(error.InvalidKey, encrypt(allocator, std.testing.io, "123", key));
        try std.testing.expectError(error.InvalidKey, decrypt(allocator, "", key));
    }
    const key = "abcdabcdabcdabcdabcdabcdabcdabcd";
    try std.testing.expectError(error.InvalidCiphertext, decrypt(allocator, "AAAA", key));
    try std.testing.expectError(error.AuthenticationFailed, decrypt(allocator, "9kcEqilvv+YKYcfnSr0aSC54gmnQCsB02SaB8ATlnA==", key));
}

test "encryption frees all it takes when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            const key = "abcdabcdabcdabcdabcdabcdabcdabcd";
            const sealed = try encrypt(gpa, std.testing.io, "123", key);
            defer gpa.free(sealed);
            gpa.free(try decrypt(gpa, sealed, key));
        }
    }.run, .{});
}
