// Partial port of: tools/filesystem/filesystem_test.go (CreateThumb without the files, which are in
// filesystem_test.zig), github.com/disintegration/imaging resize_test.go (the sizes) and io_test.go (orientation)
const std = @import("std");
const testing = std.testing;
const thumb = @import("thumb.zig");
const codec = @import("image.zig");
const png = @import("png.zig");
const gif = @import("gif.zig");
const resize = @import("resize.zig");
const Image = thumb.Image;
const expectEqual = testing.expectEqual;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Kind = enum { png, jpeg, gif };

/// An opaque picture of one colour, encoded, of the arena.
pub fn picture(arena: Allocator, kind: Kind, width: u32, height: u32, color: [3]u8) !Bytes {
    const image: Image = try .alloc(arena, width, height);
    for (0..@as(usize, width) * height) |i| image.pixels[i * 4 ..][0..4].* = .{ color[0], color[1], color[2], 0xff };
    var out: std.Io.Writer.Allocating = .init(arena);
    switch (kind) {
        .png => try png.write(arena, &out.writer, image),
        .jpeg => try codec.writeJpeg(arena, &out.writer, image, 95),
        .gif => try gif.write(arena, &out.writer, image),
    }
    return out.written();
}

/// The 1x1 WebP of the Go tests.
pub const webp = [_]u8{
    82, 73, 70,  70, 36, 0,   0, 0,   87,  69,  66, 80, 86, 80, 56, 32,
    24, 0,  0,   0,  48, 1,   0, 157, 1,   42,  1,  0,  1,  0,  2,  0,
    52, 37, 164, 0,  3,  112, 0, 254, 251, 253, 80, 0,
};

/// A 2x2 BMP of 24 bits: red, green above blue, white.
const bmp = "BM\x46\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00\x28\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x00\x01\x00\x18\x00" ++
    "\x00\x00\x00\x00\x10\x00\x00\x00\x13\x0b\x00\x00\x13\x0b\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\xff\x00\x00\xff\xff\xff\x00\x00" ++ "\x00\x00\xff\x00\xff\x00\x00\x00";

test "thumb sizes" {
    for ([_]struct { Bytes, u32, u32, thumb.Size.Mode }{
        .{ "0x100", 0, 100, .center },      .{ "300x0", 300, 0, .center },
        .{ "300x100", 300, 100, .center },  .{ "300x100t", 300, 100, .top },
        .{ "300x100b", 300, 100, .bottom }, .{ "300x100f", 300, 100, .fit },
    }) |case| {
        try expectEqual(thumb.Size{ .width = case[1], .height = case[2], .mode = case[3] }, try thumb.parseSize(case[0]));
    }
    for ([_]Bytes{ "", "invalid", "100", "x100", "100x", "100x100x", "-1x2", "+1x2", "1x2c" }) |text| {
        try testing.expectError(error.InvalidThumbSize, thumb.parseSize(text));
    }
    try testing.expectError(error.ZeroThumbSize, thumb.parseSize("0x0"));
    try expectEqual(std.math.maxInt(u32), (try thumb.parseSize("99999999999x1")).width);
}

test "what is cut and scaled" {
    const D = thumb.Dimensions;
    const Case = struct { D, Bytes, thumb.Plan, D };
    for ([_]Case{
        // Resize: a side of 0 is rounded half up and at least 1.
        .{ .{ .width = 5, .height = 5 }, "0x100", .{ .resize = .{ .width = 100, .height = 100 } }, .{ .width = 100, .height = 100 } },
        .{ .{ .width = 300, .height = 200 }, "100x0", .{ .resize = .{ .width = 100, .height = 67 } }, .{ .width = 100, .height = 67 } },
        .{ .{ .width = 1000, .height = 1 }, "10x0", .{ .resize = .{ .width = 10, .height = 1 } }, .{ .width = 10, .height = 1 } },
        // Fit: never larger, and the sides are cut off, not rounded.
        .{ .{ .width = 5, .height = 5 }, "100x100f", .{}, .{ .width = 5, .height = 5 } },
        .{ .{ .width = 300, .height = 200 }, "100x100f", .{ .resize = .{ .width = 100, .height = 66 } }, .{ .width = 100, .height = 66 } },
        .{ .{ .width = 200, .height = 300 }, "100x100f", .{ .resize = .{ .width = 66, .height = 100 } }, .{ .width = 66, .height = 100 } },
        // Fill of a large picture: cut at the anchor, then scaled.
        .{ .{ .width = 300, .height = 200 }, "100x100", .{ .before = .{ .x = 50, .y = 0, .width = 200, .height = 200 }, .resize = .{ .width = 100, .height = 100 } }, .{ .width = 100, .height = 100 } },
        .{ .{ .width = 200, .height = 300 }, "100x100t", .{ .before = .{ .x = 0, .y = 0, .width = 200, .height = 200 }, .resize = .{ .width = 100, .height = 100 } }, .{ .width = 100, .height = 100 } },
        .{ .{ .width = 200, .height = 300 }, "100x100b", .{ .before = .{ .x = 0, .y = 100, .width = 200, .height = 200 }, .resize = .{ .width = 100, .height = 100 } }, .{ .width = 100, .height = 100 } },
        .{ .{ .width = 200, .height = 301 }, "100x100", .{ .before = .{ .x = 0, .y = 50, .width = 200, .height = 200 }, .resize = .{ .width = 100, .height = 100 } }, .{ .width = 100, .height = 100 } },
        // Fill of a small one: scaled, then cut.
        .{ .{ .width = 10, .height = 20 }, "20x10", .{ .resize = .{ .width = 20, .height = 40 }, .after = .{ .x = 0, .y = 15, .width = 20, .height = 10 } }, .{ .width = 20, .height = 10 } },
        .{ .{ .width = 5, .height = 5 }, "100x100", .{ .resize = .{ .width = 100, .height = 100 } }, .{ .width = 100, .height = 100 } },
        .{ .{ .width = 4, .height = 4 }, "4x4", .{}, .{ .width = 4, .height = 4 } },
    }) |case| {
        const plan = thumb.planFor(case[0], try thumb.parseSize(case[1]));
        try expectEqual(case[2], plan);
        try expectEqual(case[3], plan.result(case[0]));
    }
}

/// A JPEG segment with nothing but the EXIF orientation.
fn exif(comptime endian: std.lang.Endian, value: u16) [34]u8 {
    var data = ("\xff\xd8\xff\xe1\x00\x1eExif\x00\x00" ++ (if (endian == .big) "MM\x00\x2a" else "II\x2a\x00")).* ++ @as([18]u8, @splat(0));
    std.mem.writeInt(u32, data[16..20], 8, endian);
    std.mem.writeInt(u16, data[20..22], 1, endian);
    std.mem.writeInt(u16, data[22..24], 0x0112, endian);
    std.mem.writeInt(u16, data[30..32], value, endian);
    return data;
}

test "EXIF orientation" {
    for (0..10) |value| {
        const expected: u4 = if (value >= 1 and value <= 8) @intCast(value) else 0;
        try expectEqual(expected, thumb.orientation(&exif(.big, @intCast(value))));
        try expectEqual(expected, thumb.orientation(&exif(.little, @intCast(value))));
    }
    // TestReadOrientationFails
    for ([_]Bytes{
        "",                                                                       "\xff\xe1",
        "\xff\xd8",                                                               "\xff\xd8\xff",
        "\xff\xd8\xff\xe1\x00",                                                   "\xff\xd8\x00\xe1\x00\x00",
        "\xff\xd8\xff\xe0\x00\x01",                                               "\xff\xd8\xff\xe1\x00\x10ABCDEF",
        "\xff\xd8\xff\xe1\x00\x10Exif\x00\x00XX\x00\x00",                         "\xff\xd8\xff\xe1\x00\x10Exif\x00\x00MM\x00\x2a\x00\x00\x00\x07",
        "\xff\xd8\xff\xe1\x00\x10Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x01",
    }) |data| try expectEqual(0, thumb.orientation(data));
}

test "turning upright" {
    // Two by three, each pixel its number.
    var pixels: [24]u8 = undefined;
    for (0..6) |i| pixels[i * 4 ..][0..4].* = @splat(@intCast(i));
    const source: Image = .{ .width = 2, .height = 3, .stride = 8, .pixels = &pixels };
    for ([_]struct { u4, u32, []const u8 }{
        .{ 2, 2, &.{ 1, 0, 3, 2, 5, 4 } }, .{ 3, 2, &.{ 5, 4, 3, 2, 1, 0 } },
        .{ 4, 2, &.{ 4, 5, 2, 3, 0, 1 } }, .{ 5, 3, &.{ 0, 2, 4, 1, 3, 5 } },
        .{ 6, 3, &.{ 4, 2, 0, 5, 3, 1 } }, .{ 7, 3, &.{ 5, 3, 1, 4, 2, 0 } },
        .{ 8, 3, &.{ 1, 3, 5, 0, 2, 4 } },
    }) |case| {
        const turned = (try thumb.upright(testing.allocator, source, case[0])).?;
        defer turned.free(testing.allocator);
        try expectEqual(case[1], turned.width);
        for (case[2], 0..) |expected, i| try expectEqual(expected, turned.pixels[i * 4]);
    }
    try expectEqual(null, try thumb.upright(testing.allocator, source, 1));
    try expectEqual(null, try thumb.upright(testing.allocator, source, 0));
}

test "every input format is read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const color: [3]u8 = .{ 200, 100, 50 };
    for ([_]Kind{ .png, .jpeg, .gif }) |kind| {
        const data = try picture(a, kind, 7, 3, color);
        try expectEqual(thumb.Dimensions{ .width = 7, .height = 3 }, try codec.probe(testing.allocator, data));
        const image = try codec.decode(testing.allocator, data);
        defer image.free(testing.allocator);
        // PNG keeps the colour, JPEG nearly, GIF has only those of its palette.
        const off: u8 = switch (kind) {
            .png => 0,
            .jpeg => 4,
            .gif => 60,
        };
        for (color, image.pixels[0..3]) |expected, got| try testing.expect(@abs(@as(i16, expected) - got) <= off);
        try expectEqual(255, image.pixels[3]);
        // Cut short.
        try testing.expect(std.meta.isError(codec.decode(testing.allocator, data[0 .. data.len / 2])));
    }
    const small = try codec.decode(testing.allocator, &webp);
    defer small.free(testing.allocator);
    try expectEqual(1, small.width);
    const four = try codec.decode(testing.allocator, bmp);
    defer four.free(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 }, four.pixels);
    try testing.expectError(error.UnknownImageFormat, codec.probe(testing.allocator, "sub1"));
    try testing.expectError(error.InvalidImage, codec.probe(testing.allocator, "\x89PNG\r\n\x1a\nbroken"));
}

test "alpha and the camera orientation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // PNG with alpha comes back as it was.
    const image: Image = try .alloc(a, 31, 17);
    var random: std.Random.DefaultPrng = .init(1);
    random.random().bytes(image.pixels);
    var out: std.Io.Writer.Allocating = .init(a);
    try png.write(a, &out.writer, image);
    try expectEqual(6, out.written()[25]);
    try testing.expectEqualSlices(u8, image.pixels, (try codec.decode(a, out.written())).pixels);
    // What is transparent is black in a JPEG.
    for (0..31 * 17) |i| image.pixels[i * 4 ..][0..4].* = .{ 255, 255, 255, 0 };
    out.clearRetainingCapacity();
    try codec.writeJpeg(a, &out.writer, image, 95);
    try testing.expect((try codec.decode(a, out.written())).pixels[0] < 3);

    // A wide JPEG that the camera held sideways gives a high thumb.
    const wide = try picture(a, .jpeg, 40, 20, .{ 10, 20, 30 });
    const turned = try std.mem.concat(a, u8, &.{ &exif(.big, 6), wide[2..] });
    const made = try thumb.render(a, turned, .{ .size = try thumb.parseSize("10x0"), .content_type = "image/jpeg" });
    try expectEqual(thumb.Dimensions{ .width = 10, .height = 20 }, try codec.probe(a, made.bytes));
}

test "scaling keeps the values and weighs them by alpha" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Black and white give the middle value, not the middle light.
    const image: Image = try .alloc(a, 2, 1);
    image.pixels[0..8].* = .{ 0, 0, 0, 255, 255, 255, 255, 255 };
    const middle = try resize.linear(a, image, 1, 1);
    try testing.expect(middle.pixels[0] >= 127 and middle.pixels[0] <= 128);
    // The colour of what is transparent does not count.
    image.pixels[0..8].* = .{ 0, 255, 0, 0, 255, 0, 0, 255 };
    const half = try resize.linear(a, image, 1, 1);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0 }, half.pixels[0..3]);
    try testing.expect(half.pixels[3] >= 127 and half.pixels[3] <= 128);
}

test "resize as imaging does" { // TestResize, "Resize 4x4 2x2 linear" and the 0 sides, and the edges
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Three pixels to two: the outer weights of each are 1 and 1/3, those of the missing pixel are left out.
    const image: Image = try .alloc(a, 3, 1);
    image.pixels[0..12].* = .{ 0, 0, 0, 255, 90, 90, 90, 255, 240, 240, 240, 255 };
    const two = try resize.linear(a, image, 2, 1);
    // (0*5/6 + 90*1/2) / (4/3) and the mirror of it.
    try expectEqual(34, two.pixels[0]);
    try expectEqual(184, two.pixels[4]);
    // Up to six: the ends stay what they are.
    const six = try resize.linear(a, image, 6, 1);
    try expectEqual(0, six.pixels[0]);
    try expectEqual(240, six.pixels[5 * 4]);
}

test "the first frame of a GIF alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A picture of 8 by 8 whose frame is 2 by 1 at 3,4: white and black.
    const data = "GIF89a\x08\x00\x08\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff" ++
        "\x2c\x03\x00\x04\x00\x02\x00\x01\x00\x00\x02\x02\x0c\x0a\x00\x3b";
    try expectEqual(thumb.Dimensions{ .width = 8, .height = 8 }, try codec.probe(testing.allocator, data));
    const image = try codec.decode(a, data);
    try expectEqual(2, image.width);
    try expectEqual(1, image.height);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 0, 0, 0, 255 }, image.pixels);
}

/// The pixels of what gif.write wrote, as indexes in the palette.
fn readGif(arena: Allocator, data: Bytes) !Bytes {
    const image = try codec.decode(arena, data);
    return image.pixels;
}

test "GIF with the palette of Plan 9" {
    try expectEqual([3]u8{ 0, 0, 0 }, gif.palette[0]);
    try expectEqual([3]u8{ 0, 0, 0x44 }, gif.palette[1]);
    try expectEqual([3]u8{ 255, 255, 255 }, gif.palette[255]);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Colours of the palette come out as they are; noise fills the table of the codes more than once.
    var random: std.Random.DefaultPrng = .init(2);
    const image: Image = try .alloc(arena.allocator(), 120, 90);
    for (0..120 * 90) |i| {
        image.pixels[i * 4 ..][0..3].* = gif.palette[random.random().int(u8)];
        image.pixels[i * 4 + 3] = 0xff;
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try gif.write(testing.allocator, &out.writer, image);
    try testing.expectEqualSlices(u8, image.pixels, try readGif(arena.allocator(), out.written()));
}

fn thumbOf(gpa: Allocator, source: Bytes, content_type: Bytes) !void {
    const made = try thumb.render(gpa, source, .{ .size = try thumb.parseSize("20x10"), .content_type = content_type });
    gpa.free(made.bytes);
}

test "thumbs without memory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const data = try picture(arena.allocator(), .png, 5, 5, .{ 1, 2, 3 });
    for ([_]Bytes{ "image/png", "image/gif", "image/jpeg" }) |content_type| {
        try testing.checkAllAllocationFailures(testing.allocator, thumbOf, .{ data, content_type });
    }
}

test "output type, limits and the worker" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const data = try picture(arena.allocator(), .png, 5, 5, .{ 1, 2, 3 });
    for ([_][2]Bytes{ .{ "image/jpeg", "\xff\xd8\xff" }, .{ "image/gif", "GIF89a" }, .{ "image/png", "\x89PNG" }, .{ "image/webp", "\x89PNG" }, .{ "", "\x89PNG" } }) |case| {
        const made = try thumb.make(testing.allocator, testing.io, data, .{ .size = .{ .width = 3, .height = 3 }, .content_type = case[0] });
        defer testing.allocator.free(made.bytes);
        try testing.expect(std.mem.startsWith(u8, made.bytes, case[1]));
    }
    const options: thumb.Options = .{ .size = .{ .width = 100, .height = 100 }, .content_type = "image/bmp" };
    try testing.expectError(error.UnsupportedThumbFormat, thumb.render(testing.allocator, data, options));
    // TestFilesystemCreateThumbWithMaxPixelsLimit: 25 pixels, the thumb of 4 by 4.
    for ([_]struct { u64, bool }{ .{ 0, false }, .{ 24, true }, .{ 25, false }, .{ 26, false } }) |case| {
        const result = thumb.render(testing.allocator, data, .{ .size = .{ .width = 4, .height = 4 }, .content_type = "image/png", .max_pixels = case[0] });
        if (case[1]) try testing.expectError(error.ImageTooLarge, result) else testing.allocator.free((try result).bytes);
    }
    // A thumb size past the limit.
    const huge: thumb.Options = .{ .size = .{ .width = std.math.maxInt(u32), .height = 0 }, .content_type = "image/png" };
    try testing.expectError(error.ImageTooLarge, thumb.render(testing.allocator, data, huge));
}
