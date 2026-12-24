//! SHA-256 with the instructions of the processor when it has them. The std uses them only in a program that is
//! built for such a processor, and many servers have none.
const std = @import("std");
const c = @import("c");
const Std = std.crypto.hash.sha2.Sha256;
const Bytes = []const u8;

pub const HmacSha256 = std.crypto.auth.hmac.Hmac(Sha256);

pub const Sha256 = struct {
    pub const block_length = Std.block_length;
    pub const digest_length = Std.digest_length;
    pub const Options = Std.Options;

    state: Std,

    pub fn init(options: Options) Sha256 {
        return .{ .state = .init(options) };
    }

    pub fn hash(bytes: Bytes, out: *[digest_length]u8, options: Options) void {
        var h: Sha256 = .init(options);
        h.update(bytes);
        h.final(out);
    }

    pub fn update(h: *Sha256, bytes: Bytes) void {
        const s = &h.state;
        // The std fills a block that was begun.
        const begun = if (s.buf_len == 0) 0 else @min(bytes.len, block_length - s.buf_len);
        if (begun > 0) s.update(bytes[0..begun]);
        const rest = bytes[begun..];
        const whole = rest.len - rest.len % block_length;
        if (whole > 0 and c.pz_sha256(&s.s, rest.ptr, whole / block_length)) {
            s.total_len += whole;
            s.update(rest[whole..]);
        } else s.update(rest);
    }

    pub fn final(h: *Sha256, out: *[digest_length]u8) void {
        const s = &h.state;
        // What is left, a one bit, zeros and the length in bits.
        var end: [2 * block_length]u8 = @splat(0);
        const left = s.buf_len;
        @memcpy(end[0..left], s.buf[0..left]);
        end[left] = 0x80;
        const blocks: usize = if (left + 9 <= block_length) 1 else 2;
        std.mem.writeInt(u64, end[blocks * block_length - 8 ..][0..8], s.total_len *% 8, .big);
        if (!c.pz_sha256(&s.s, &end, blocks)) return s.final(out);
        for (s.s, 0..) |word, i| std.mem.writeInt(u32, out[4 * i ..][0..4], word, .big);
    }
};

test "the same as the std for every length and for parts" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);
    var bytes: [400]u8 = undefined;
    random.random().bytes(&bytes);
    for (0..bytes.len) |len| {
        var expected: [32]u8 = undefined;
        var got: [32]u8 = undefined;
        Std.hash(bytes[0..len], &expected, .{});
        Sha256.hash(bytes[0..len], &got, .{});
        try std.testing.expectEqualSlices(u8, &expected, &got);
        var parts: Sha256 = .init(.{});
        const a = random.random().uintAtMost(usize, len);
        const b = random.random().intRangeAtMost(usize, a, len);
        for ([_]Bytes{ bytes[0..a], bytes[a..b], bytes[b..len] }) |part| parts.update(part);
        parts.final(&got);
        try std.testing.expectEqualSlices(u8, &expected, &got);
        std.crypto.auth.hmac.sha2.HmacSha256.create(&expected, bytes[0..len], bytes[a..b]);
        HmacSha256.create(&got, bytes[0..len], bytes[a..b]);
        try std.testing.expectEqualSlices(u8, &expected, &got);
    }
}

test "the search of LIKE stops where strcspn does" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);
    var bytes: [200:0]u8 = undefined;
    for (0..5000) |_| {
        const start = random.random().uintLessThan(usize, 64);
        const len = random.random().uintLessThan(usize, bytes.len - start);
        for (&bytes) |*b| b.* = 'a' + random.random().uintLessThan(u8, 26);
        const text = bytes[start..][0..len];
        bytes[start + len] = 0;
        // Rare letters let it go far.
        const stops: [:0]const u8 = switch (random.random().uintLessThan(u8, 4)) {
            0 => "Zz",
            1 => "%",
            2 => "%%",
            else => "xyz",
        };
        if (random.random().boolean()) for (bytes[start..][0..len]) |*b| {
            if (b.* >= 'x') b.* = 'a';
        };
        try std.testing.expectEqual(std.mem.findAny(u8, text, stops) orelse len, c.pz_strcspn(bytes[start..].ptr, stops));
    }
}
