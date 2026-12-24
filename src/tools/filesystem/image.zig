// Partial port of: github.com/disintegration/imaging io.go (MIT license, Copyright 2012 Grigory Dryapak): reading
// and JPEG writing, done by C libraries (missing: TIFF)
//! The only calls into the image libraries: Wuffs reads, stb writes JPEG. Nothing of C leaves this
//! file; the pixels that go out are of the allocator that came in.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const thumb = @import("thumb.zig");
const Image = thumb.Image;
const Bytes = []const u8;

const Kind = enum { jpeg, png, gif, webp, bmp };

fn sniff(data: Bytes) !Kind {
    if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return .jpeg;
    if (std.mem.startsWith(u8, data, "GIF87a") or std.mem.startsWith(u8, data, "GIF89a")) return .gif;
    if (data.len >= 12 and std.mem.startsWith(u8, data, "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return .webp;
    if (std.mem.startsWith(u8, data, "BM")) return .bmp;
    return error.UnknownImageFormat;
}

/// A Wuffs decoder that has read the header of one picture. It points into the bytes it was given.
const Decoder = struct {
    memory: []align(16) u8,
    base: *c.wuffs_base__image_decoder,
    in: c.wuffs_base__io_buffer,
    config: c.wuffs_base__image_config,

    fn init(decoder: *Decoder, gpa: Allocator, data: Bytes) !void {
        const kind = try sniff(data);
        const size = switch (kind) {
            .jpeg => c.sizeof__wuffs_jpeg__decoder(),
            .png => c.sizeof__wuffs_png__decoder(),
            .gif => c.sizeof__wuffs_gif__decoder(),
            .webp => c.sizeof__wuffs_webp__decoder(),
            .bmp => c.sizeof__wuffs_bmp__decoder(),
        };
        decoder.memory = try gpa.alignedAlloc(u8, .@"16", size);
        errdefer gpa.free(decoder.memory);
        decoder.base = switch (kind) {
            inline else => |k| base: {
                const name = @tagName(k);
                // The one cast: memory of the size and alignment Wuffs asks for, which initialize fills.
                const own: *@field(c, "wuffs_" ++ name ++ "__decoder") = @ptrCast(decoder.memory.ptr);
                try check(@field(c, "wuffs_" ++ name ++ "__decoder__initialize")(own, size, c.WUFFS_VERSION, 0));
                break :base @field(c, "wuffs_" ++ name ++ "__decoder__upcast_as__wuffs_base__image_decoder")(own) orelse return error.ImageDecoder;
            },
        };
        // Wuffs only reads from the source buffer of a decoder.
        decoder.in = .{ .data = .{ .ptr = @constCast(data.ptr), .len = data.len }, .meta = .{ .wi = data.len, .ri = 0, .pos = 0, .closed = true } };
        // Go gives each pixel the colour sample that covers it; Wuffs would blend the samples.
        if (kind == .jpeg) try check(c.wuffs_base__image_decoder__set_quirk(decoder.base, c.WUFFS_BASE__QUIRK_QUALITY, std.math.maxInt(u64)));
        decoder.config = std.mem.zeroes(c.wuffs_base__image_config);
        try check(c.wuffs_base__image_decoder__decode_image_config(decoder.base, &decoder.config, &decoder.in));
    }

    fn deinit(decoder: *Decoder, gpa: Allocator) void {
        gpa.free(decoder.memory);
    }

    fn dimensions(decoder: *Decoder) thumb.Dimensions {
        return .{
            .width = c.wuffs_base__pixel_config__width(&decoder.config.pixcfg),
            .height = c.wuffs_base__pixel_config__height(&decoder.config.pixcfg),
        };
    }
};

/// Also a truncated picture is an error: all of it is there, so a wish for more is one.
fn check(status: c.wuffs_base__status) !void {
    if (status.repr != null) return error.InvalidImage;
}

pub fn probe(gpa: Allocator, data: Bytes) !thumb.Dimensions {
    var decoder: Decoder = undefined; // Filled by init.
    try decoder.init(gpa, data);
    defer decoder.deinit(gpa);
    return decoder.dimensions();
}

/// The first picture. Of a GIF that is its first frame alone, which may be smaller than the whole, as in Go.
/// The caller has checked with `probe` that it is not too large.
pub fn decode(gpa: Allocator, data: Bytes) !Image {
    var decoder: Decoder = undefined; // Filled by init.
    try decoder.init(gpa, data);
    defer decoder.deinit(gpa);
    const size = decoder.dimensions();
    var frame = std.mem.zeroes(c.wuffs_base__frame_config);
    try check(c.wuffs_base__image_decoder__decode_frame_config(decoder.base, &frame, &decoder.in));
    const bounds = c.wuffs_base__frame_config__bounds(&frame);
    c.wuffs_base__pixel_config__set(&decoder.config.pixcfg, c.WUFFS_BASE__PIXEL_FORMAT__RGBA_NONPREMUL, c.WUFFS_BASE__PIXEL_SUBSAMPLING__NONE, size.width, size.height);
    const image: Image = try .alloc(gpa, size.width, size.height);
    errdefer image.free(gpa);
    // A frame may leave pixels unset.
    @memset(image.pixels, 0);
    var buffer = std.mem.zeroes(c.wuffs_base__pixel_buffer);
    try check(c.wuffs_base__pixel_buffer__set_from_slice(&buffer, &decoder.config.pixcfg, .{ .ptr = image.pixels.ptr, .len = image.pixels.len }));
    const work_len = std.math.cast(usize, c.wuffs_base__image_decoder__workbuf_len(decoder.base).max_incl) orelse return error.ImageTooLarge;
    const work = try gpa.alloc(u8, work_len);
    defer gpa.free(work);
    try check(c.wuffs_base__image_decoder__decode_frame(decoder.base, &buffer, &decoder.in, c.WUFFS_BASE__PIXEL_BLEND__SRC, .{ .ptr = work.ptr, .len = work.len }, null));
    if (lossyWebp(data)) asGoReadsVp8(image.pixels);
    if (bounds.min_incl_x == 0 and bounds.min_incl_y == 0 and bounds.max_excl_x == size.width and bounds.max_excl_y == size.height) return image;
    // Go refuses a frame that reaches out of the picture.
    if (bounds.max_excl_x > size.width or bounds.max_excl_y > size.height or bounds.min_incl_x >= bounds.max_excl_x or bounds.min_incl_y >= bounds.max_excl_y) return error.InvalidImage;
    const rect: thumb.Rect = .{ .x = bounds.min_incl_x, .y = bounds.min_incl_y, .width = bounds.max_excl_x - bounds.min_incl_x, .height = bounds.max_excl_y - bounds.min_incl_y };
    const own: Image = try .alloc(gpa, rect.width, rect.height);
    const part = image.view(rect);
    for (0..rect.height) |y| @memcpy(own.row(y), part.row(y));
    image.free(gpa);
    return own;
}

/// Whether the colours of a WebP are stored as VP8 has them, not without loss.
fn lossyWebp(data: Bytes) bool {
    if (data.len < 12 or !std.mem.eql(u8, data[8..12], "WEBP")) return false;
    var rest = data[12..];
    while (rest.len >= 8) {
        if (std.mem.eql(u8, rest[0..4], "VP8 ")) return true;
        const len = std.mem.readInt(u32, rest[4..8], .little);
        // Chunks of odd length have a byte after them.
        const next = 8 + @as(u64, len) + (len & 1);
        if (next >= rest.len) break;
        rest = rest[@intCast(next)..]; // Below the length.
    }
    return false;
}

/// VP8 stores colours in the narrow range of video (16 to 235). The reader of Go hands them on as if they were
/// of the full range of JPEG, so PocketBase's thumbs of such a picture are paler than the picture. The same
/// thumbs come out of the true colours by going back to what was stored and reading it as Go does.
fn asGoReadsVp8(pixels: []u8) void {
    var at: usize = 0;
    while (at + 4 <= pixels.len) : (at += 4) {
        const r: f32 = @floatFromInt(pixels[at]);
        const g: f32 = @floatFromInt(pixels[at + 1]);
        const b: f32 = @floatFromInt(pixels[at + 2]);
        const y: i32 = @intFromFloat(16.5 + (65.481 * r + 128.553 * g + 24.966 * b) / 255.0);
        const cb: i32 = @intFromFloat(128.5 + (-37.797 * r - 74.203 * g + 112.0 * b) / 255.0);
        const cr: i32 = @intFromFloat(128.5 + (112.0 * r - 93.786 * g - 18.214 * b) / 255.0);
        // color.YCbCrToRGB of Go.
        const light = y * 0x10101;
        const blue = cb - 128;
        const red = cr - 128;
        pixels[at] = std.math.lossyCast(u8, (light + 91881 * red) >> 16);
        pixels[at + 1] = std.math.lossyCast(u8, (light - 22554 * blue - 46802 * red) >> 16);
        pixels[at + 2] = std.math.lossyCast(u8, (light + 116130 * blue) >> 16);
    }
}

test "the colours of a lossy WebP are those that Go reads" {
    // Black and white become the ends of the narrow range.
    var pixels = [_]u8{ 0, 0, 0, 9, 255, 255, 255, 200 };
    asGoReadsVp8(&pixels);
    try std.testing.expectEqualSlices(u8, &.{ 16, 16, 16, 9, 235, 235, 235, 200 }, &pixels);
    try std.testing.expect(lossyWebp("RIFF\x00\x00\x00\x00WEBPVP8 \x00\x00\x00\x00"));
    try std.testing.expect(lossyWebp("RIFF\x00\x00\x00\x00WEBPVP8X\x01\x00\x00\x00ab" ++ "VP8 \x00\x00\x00\x00"));
    try std.testing.expect(!lossyWebp("RIFF\x00\x00\x00\x00WEBPVP8L\x04\x00\x00\x00VP8 "));
}

/// Where stb writes, and the first failure of it.
const Sink = struct {
    out: *std.Io.Writer,
    failed: bool = false,
};

fn sinkWrite(context: ?*anyopaque, data: ?*anyopaque, size: c_int) callconv(.c) void {
    // `writeJpeg` passes its Sink; stb gives the bytes it has and how many they are.
    const sink: *Sink = @ptrCast(@alignCast(context.?));
    const bytes: [*]const u8 = @ptrCast(data.?);
    if (sink.failed) return;
    sink.out.writeAll(bytes[0..@intCast(size)]) catch {
        sink.failed = true;
    };
}

/// JPEG has no alpha: as in Go what is transparent comes out over black.
pub fn writeJpeg(gpa: Allocator, out: *std.Io.Writer, image: Image, quality: u8) !void {
    // The most that JPEG can name.
    if (image.width > std.math.maxInt(u16) or image.height > std.math.maxInt(u16)) return error.ImageTooLarge;
    const rgb = try gpa.alloc(u8, try std.math.mul(usize, @as(usize, image.width) * image.height, 3));
    defer gpa.free(rgb);
    var at: usize = 0;
    for (0..image.height) |y| {
        const row = image.row(y);
        for (0..image.width) |x| {
            const alpha = row[x * 4 + 3];
            for (row[x * 4 ..][0..3]) |value| {
                rgb[at] = @truncate((@as(u32, value) * 0x101 * (@as(u32, alpha) * 0x101) / 0xffff) >> 8); // Below 256.
                at += 1;
            }
        }
    }
    var sink: Sink = .{ .out = out };
    // Both are at most 65535.
    if (c.stbi_write_jpg_to_func(sinkWrite, &sink, @intCast(image.width), @intCast(image.height), 3, rgb.ptr, quality) == 0) return error.JpegEncode;
    if (sink.failed) return error.WriteFailed;
}
