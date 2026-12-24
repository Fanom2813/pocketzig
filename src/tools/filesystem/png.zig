// Partial port of: image/png/writer.go (BSD license, Copyright The Go Authors) (missing: every image that is not
// 8 bits of red, green, blue and alpha: thumbnails are never anything else)
//! A PNG of pixels in memory, written as Go writes it: without alpha when every pixel is opaque, each row with
//! the filter that leaves the smallest sum, compressed with zlib at the default level.
const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Image = @import("thumb.zig").Image;

const signature = "\x89PNG\r\n\x1a\n";

pub fn write(gpa: Allocator, out: *std.Io.Writer, image: Image) !void {
    const solid = for (0..image.height) |y| {
        const row = image.row(y);
        var x: usize = 3;
        while (x < row.len) : (x += 4) if (row[x] != 0xff) break;
        if (x < row.len) break false;
    } else true;
    const bpp: usize = if (solid) 3 else 4;
    const stride = try std.math.mul(usize, image.width, bpp);

    var data: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer data.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const compress = try gpa.create(flate.Compress);
    defer gpa.destroy(compress);
    compress.* = try .init(&data.writer, window, .zlib, .default);

    // The row before, the row and its four filtered forms, each after the byte that names the filter.
    const rows = try gpa.alloc(u8, try std.math.mul(usize, stride + 1, 6));
    defer gpa.free(rows);
    @memset(rows, 0);
    var previous = rows[0 .. stride + 1];
    var current = rows[stride + 1 ..][0 .. stride + 1];
    var filtered: [4][]u8 = undefined; // Set in the loop below.
    for (&filtered, 2..) |*candidate, i| candidate.* = rows[i * (stride + 1) ..][0 .. stride + 1];

    for (0..image.height) |y| {
        const source = image.row(y);
        if (solid) {
            for (0..image.width) |x| @memcpy(current[1 + x * 3 ..][0..3], source[x * 4 ..][0..3]);
        } else @memcpy(current[1..], source);
        try compress.writer.writeAll(filter(current, previous, &filtered, bpp));
        std.mem.swap([]u8, &previous, &current);
    }
    try compress.finish();

    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], image.width, .big);
    std.mem.writeInt(u32, header[4..8], image.height, .big);
    header[8..13].* = .{ 8, if (solid) 2 else 6, 0, 0, 0 };
    try out.writeAll(signature);
    try chunk(out, "IHDR", &header);
    try chunk(out, "IDAT", data.written());
    try chunk(out, "IEND", "");
}

fn chunk(out: *std.Io.Writer, name: *const [4]u8, data: []const u8) !void {
    try out.writeInt(u32, std.math.cast(u32, data.len) orelse return error.ImageTooLarge, .big);
    try out.writeAll(name);
    try out.writeAll(data);
    var crc: std.hash.Crc32 = .init();
    crc.update(name);
    crc.update(data);
    try out.writeInt(u32, crc.final(), .big);
}

fn paeth(left: u8, up: u8, corner: u8) u8 {
    const p = @as(i16, left) + up - corner;
    const a = @abs(p - left);
    const b = @abs(p - up);
    const c = @abs(p - corner);
    return if (a <= b and a <= c) left else if (b <= c) up else corner;
}

/// The filtered byte as a signed one, without its sign.
fn weight(byte: u8) usize {
    return if (byte < 128) byte else 256 - @as(usize, byte);
}

/// The row with its filter byte, filtered as Go picks it: it tries up, Paeth, none, sub and average and keeps
/// the first of the smallest sums.
fn filter(current: []u8, previous: []const u8, filtered: *[4][]u8, bpp: usize) []const u8 {
    const row = current[1..];
    const above = previous[1..];
    const Kind = enum(u8) { none, sub, up, average, paeth };
    var best: []const u8 = current;
    var best_sum: usize = std.math.maxInt(usize);
    for ([_]Kind{ .up, .paeth, .none, .sub, .average }) |kind| {
        const target = switch (kind) {
            .none => current,
            .sub => filtered[0],
            .up => filtered[1],
            .average => filtered[2],
            .paeth => filtered[3],
        };
        target[0] = @backingInt(kind);
        var sum: usize = 0;
        for (row, above, 0..) |byte, up, i| {
            const left: u8 = if (i >= bpp) row[i - bpp] else 0;
            const corner: u8 = if (i >= bpp) above[i - bpp] else 0;
            const value = byte -% switch (kind) {
                .none => 0,
                .sub => left,
                .up => up,
                .average => @as(u8, @truncate((@as(u16, left) + up) / 2)),
                .paeth => paeth(left, up, corner),
            };
            if (kind != .none) target[1 + i] = value;
            sum += weight(value);
        }
        if (sum < best_sum) {
            best_sum = sum;
            best = target;
        }
    }
    return best;
}
