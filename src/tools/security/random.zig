// Ported from: tools/security/random.go
const std = @import("std");
pub const default_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

pub fn randomString(io: std.Io, out: []u8, alphabet: []const u8) !void {
    if (alphabet.len == 0) return error.EmptyAlphabet;
    // Reject the incomplete interval to avoid modulo bias.
    const threshold = (0 -% alphabet.len) % alphabet.len;
    var pool: [16]usize = undefined;
    var i: usize = pool.len;
    for (out) |*b| {
        while (true) {
            if (i == pool.len) {
                try io.randomSecure(std.mem.asBytes(&pool));
                i = 0;
            }
            const n = pool[i];
            i += 1;
            if (n >= threshold) {
                b.* = alphabet[n % alphabet.len];
                break;
            }
        }
    }
}
pub fn pseudorandomString(random: std.Random, out: []u8, alphabet: []const u8) !void {
    if (alphabet.len == 0) return error.EmptyAlphabet;
    for (out) |*b| b.* = alphabet[random.uintLessThan(usize, alphabet.len)];
}
test "secure and pseudo alphabets" {
    var prng = std.Random.DefaultPrng.init(42);
    for ([_][]const u8{ default_alphabet, "0123456789_", "abcdef123", "!@#$%^&*()" }) |alphabet| {
        for ([_]bool{ true, false }) |secure| {
            var generated: [500][10]u8 = undefined;
            for (&generated, 0..) |*buf, i| {
                var attempt: usize = 1;
                retry: while (true) : (attempt += 1) {
                    if (secure) try randomString(std.testing.io, buf, alphabet) else try pseudorandomString(prng.random(), buf, alphabet);
                    for (buf) |b| try std.testing.expect(std.mem.findScalar(u8, alphabet, b) != null);
                    for (generated[0..i]) |prev| {
                        if (std.mem.eql(u8, &prev, buf)) {
                            try std.testing.expect(attempt <= 3);
                            continue :retry;
                        }
                    }
                    break;
                }
            }
        }
    }
}
