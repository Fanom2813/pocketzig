// Partial port of: image/gif/writer.go, compress/lzw/writer.go, image/draw/draw.go (drawPaletted) and
// image/color/palette/gen.go (Plan9) (BSD license, Copyright The Go Authors) (missing: everything but one still
// picture with the palette that Go takes for it)
//! A GIF of one picture as `gif.Encode` of Go writes it: the 256 colours of Plan 9 with Floyd-Steinberg dithering.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("thumb.zig").Image;

pub const palette: [256][3]u8 = plan9();

fn plan9() [256][3]u8 {
    @setEvalBranchQuota(10_000);
    var colors: [256][3]u8 = undefined; // Every entry is set below.
    var i: usize = 0;
    for (0..4) |r| {
        for (0..4) |v| {
            var j: usize = (v + 16 - r) % 16;
            for (0..4) |g| {
                for (0..4) |b| {
                    const den: usize = @max(r, g, b);
                    const num = 17 * (4 * den + v);
                    colors[i + j % 16] = if (den == 0) @splat(17 * v) else .{ r * num / den, g * num / den, b * num / den };
                    j += 1;
                }
            }
            i += 16;
        }
    }
    return colors;
}

pub fn write(gpa: Allocator, out: *std.Io.Writer, image: Image) !void {
    const width = std.math.cast(u16, image.width) orelse return error.ImageTooLarge;
    const height = std.math.cast(u16, image.height) orelse return error.ImageTooLarge;
    try out.writeAll("GIF89a");
    try out.writeInt(u16, width, .little);
    try out.writeInt(u16, height, .little);
    // A table of 256 colours for all, no background, no aspect ratio.
    try out.writeAll(&.{ 0x87, 0, 0 });
    for (palette) |color| try out.writeAll(&color);
    // The picture: at 0,0, without a table of its own, codes of 8 bits to start with.
    try out.writeByte(0x2c);
    try out.writeInt(u32, 0, .little);
    try out.writeInt(u16, width, .little);
    try out.writeInt(u16, height, .little);
    try out.writeAll(&.{ 0, 8 });

    const indexes = try dither(gpa, image);
    defer gpa.free(indexes);
    try compress(gpa, out, indexes);
    // The end of the blocks and of the file.
    try out.writeAll(&.{ 0, 0x3b });
}

/// The index in the palette of each pixel, row after row. Colours are 16 bits and already multiplied with alpha.
fn dither(gpa: Allocator, image: Image) ![]u8 {
    const count = try std.math.mul(usize, image.width, image.height);
    const indexes = try gpa.alloc(u8, count);
    errdefer gpa.free(indexes);
    const errors = try gpa.alloc([4]i32, (@as(usize, image.width) + 2) * 2);
    defer gpa.free(errors);
    @memset(errors, @splat(0));
    var current = errors[0 .. image.width + 2];
    var next = errors[image.width + 2 ..];
    for (0..image.height) |y| {
        const row = image.row(y);
        for (0..image.width) |x| {
            const pixel = row[x * 4 ..][0..4];
            const alpha = @as(u32, pixel[3]) * 0x101;
            var wanted: [4]i32 = undefined; // All four are set below.
            for (&wanted, 0..) |*channel, c| {
                const value: u32 = if (c == 3) alpha else @as(u32, pixel[c]) * 0x101 * alpha / 0xffff;
                // The values are at most 0xffff.
                channel.* = std.math.clamp(@as(i32, @intCast(value)) + @divTrunc(current[x + 1][c], 16), 0, 0xffff);
            }
            var best: usize = 0;
            var best_sum: u32 = std.math.maxInt(u32);
            for (palette, 0..) |color, index| {
                var sum: u32 = 0;
                for (wanted, 0..) |channel, c| {
                    const d: u32 = @bitCast(channel - (if (c == 3) 0xffff else @as(i32, color[c]) * 0x101));
                    sum +%= (d *% d) >> 2;
                }
                if (sum < best_sum) {
                    best = index;
                    best_sum = sum;
                    if (sum == 0) break;
                }
            }
            indexes[y * image.width + x] = @truncate(best); // Below 256.
            for (0..4) |c| {
                const err = wanted[c] - (if (c == 3) 0xffff else @as(i32, palette[best][c]) * 0x101);
                next[x][c] += err * 3;
                next[x + 1][c] += err * 5;
                next[x + 2][c] += err;
                current[x + 2][c] += err * 7;
            }
        }
        std.mem.swap([][4]i32, &current, &next);
        @memset(next, @splat(0));
    }
    return indexes;
}

/// Codes of up to 12 bits, lowest bit first, in blocks of up to 255 bytes.
const Codes = struct {
    out: *std.Io.Writer,
    bits: u32 = 0,
    count: u5 = 0,
    width: u5 = 9,
    block: [255]u8 = undefined, // Only what was written is sent.
    len: u8 = 0,

    fn put(codes: *Codes, code: u32) !void {
        codes.bits |= code << codes.count;
        codes.count += codes.width;
        while (codes.count >= 8) {
            try codes.byte(@truncate(codes.bits));
            codes.bits >>= 8;
            codes.count -= 8;
        }
    }

    fn byte(codes: *Codes, value: u8) !void {
        codes.block[codes.len] = value;
        codes.len += 1;
        if (codes.len == codes.block.len) try codes.flush();
    }

    fn flush(codes: *Codes) !void {
        if (codes.len == 0) return;
        try codes.out.writeByte(codes.len);
        try codes.out.writeAll(codes.block[0..codes.len]);
        codes.len = 0;
    }
};

const clear_code = 256;
const end_code = 257;
const max_code = 4095;
const table_size = 4 * 4096;
/// No entry has this value: its code part would be 0, which is never one of a sequence.
const no_entry = 0;

/// LZW as Go writes it.
fn compress(gpa: Allocator, out: *std.Io.Writer, indexes: []const u8) !void {
    // Each entry is a sequence (20 bits: a code and the byte after it) and the code for it (12 bits).
    const table = try gpa.alloc(u32, table_size);
    defer gpa.free(table);
    @memset(table, no_entry);
    var codes: Codes = .{ .out = out };
    var last_code: u32 = end_code;
    var overflow: u32 = 512;
    try codes.put(clear_code);
    if (indexes.len > 0) {
        var code: u32 = indexes[0];
        next: for (indexes[1..]) |literal| {
            const key = code << 8 | literal;
            var slot = ((key >> 12) ^ key) % table_size;
            while (table[slot] != no_entry) : (slot = (slot + 1) % table_size) {
                if (table[slot] >> 12 == key) {
                    code = table[slot] & max_code;
                    continue :next;
                }
            }
            try codes.put(code);
            code = literal;
            if (try grow(&codes, &last_code, &overflow)) {
                @memset(table, no_entry);
                continue;
            }
            table[slot] = key << 12 | last_code;
        }
        try codes.put(code);
        _ = try grow(&codes, &last_code, &overflow);
    } else try codes.put(clear_code);
    try codes.put(end_code);
    if (codes.count > 0) try codes.byte(@truncate(codes.bits));
    try codes.flush();
}

/// One code more is in use. True when there are no more and the table starts again.
fn grow(codes: *Codes, last_code: *u32, overflow: *u32) !bool {
    last_code.* += 1;
    if (last_code.* == overflow.*) {
        codes.width += 1;
        overflow.* <<= 1;
    }
    if (last_code.* != max_code) return false;
    try codes.put(clear_code);
    codes.width = 9;
    last_code.* = end_code;
    overflow.* = 512;
    return true;
}
