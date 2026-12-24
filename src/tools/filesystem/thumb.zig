// Partial port of: tools/filesystem/filesystem.go createThumb (the files are read and written by
// Filesystem.createThumb; missing: TIFF and BMP output, which the API never makes thumbs of), and of
// github.com/disintegration/imaging resize.go, tools.go, transform.go and io.go (MIT license, Copyright 2012
// Grigory Dryapak): the sizes, anchors and EXIF orientation
//! Thumbnails: the size format, what to cut and to scale, the orientation of the camera and the output format.
const std = @import("std");
const Allocator = std.mem.Allocator;
const codec = @import("image.zig");
const png = @import("png.zig");
const gif = @import("gif.zig");
const resize = @import("resize.zig");
const worker = @import("../worker.zig");
const Bytes = []const u8;

pub const Dimensions = struct { width: u32, height: u32 };

/// 8 bits of red, green, blue and alpha per pixel, not multiplied with alpha. A part of a picture is a view of it.
pub const Image = struct {
    width: u32,
    height: u32,
    /// Bytes from one row to the next.
    stride: usize,
    pixels: []u8,

    pub fn alloc(gpa: Allocator, width: u32, height: u32) !Image {
        const stride = try std.math.mul(usize, width, 4);
        return .{ .width = width, .height = height, .stride = stride, .pixels = try gpa.alloc(u8, try std.math.mul(usize, stride, height)) };
    }

    /// Only for a picture that `alloc` made, not for a view.
    pub fn free(image: Image, gpa: Allocator) void {
        gpa.free(image.pixels);
    }

    pub fn row(image: Image, y: usize) []u8 {
        return image.pixels[y * image.stride ..][0 .. @as(usize, image.width) * 4];
    }

    pub fn view(image: Image, rect: Rect) Image {
        const start = rect.y * image.stride + @as(usize, rect.x) * 4;
        return .{ .width = rect.width, .height = rect.height, .stride = image.stride, .pixels = image.pixels[start..] };
    }
};

pub const Rect = struct { x: u32, y: u32, width: u32, height: u32 };

pub const Size = struct {
    width: u32,
    height: u32,
    mode: Mode = .center,

    pub const Mode = enum { center, top, bottom, fit };
};

/// "0xH", "Wx0", "WxH", "WxHt", "WxHb" or "WxHf".
pub fn parseSize(text: Bytes) !Size {
    var mode: Size.Mode = .center;
    var numbers = text;
    if (text.len > 0) {
        const last: ?Size.Mode = switch (text[text.len - 1]) {
            't' => .top,
            'b' => .bottom,
            'f' => .fit,
            else => null,
        };
        if (last) |found| {
            mode = found;
            numbers = text[0 .. text.len - 1];
        }
    }
    const width, const height = std.mem.cutScalar(u8, numbers, 'x') orelse return error.InvalidThumbSize;
    const size: Size = .{ .width = try number(width), .height = try number(height), .mode = mode };
    if (size.width == 0 and size.height == 0) return error.ZeroThumbSize;
    return size;
}

fn number(text: Bytes) !u32 {
    if (text.len == 0) return error.InvalidThumbSize;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidThumbSize;
    // Digits only: what does not fit is past every limit.
    return std.fmt.parseInt(u32, text, 10) catch std.math.maxInt(u32);
}

/// Cut `before`, scale to `resize`, cut `after`; each only when it is there.
pub const Plan = struct {
    before: ?Rect = null,
    resize: ?Dimensions = null,
    after: ?Rect = null,

    pub fn result(plan: Plan, source: Dimensions) Dimensions {
        if (plan.after) |rect| return .{ .width = rect.width, .height = rect.height };
        if (plan.resize) |to| return to;
        if (plan.before) |rect| return .{ .width = rect.width, .height = rect.height };
        return source;
    }
};

fn float(value: u32) f64 {
    return @floatFromInt(value);
}

fn truncated(value: f64) u32 {
    return std.math.lossyCast(u32, value);
}

/// imaging.Resize: a side of 0 keeps the proportions, rounded half up and at least 1.
fn scaled(source: Dimensions, width: u32, height: u32) Dimensions {
    var to: Dimensions = .{ .width = width, .height = height };
    if (width == 0) to.width = truncated(@max(1.0, @floor(float(height) * float(source.width) / float(source.height) + 0.5)));
    if (height == 0) to.height = truncated(@max(1.0, @floor(float(to.width) * float(source.height) / float(source.width) + 0.5)));
    return to;
}

/// The resize step, or none when the size stays.
fn step(source: Dimensions, to: Dimensions) ?Dimensions {
    return if (std.meta.eql(source, to)) null else to;
}

/// imaging.CropAnchor with the anchors that PocketBase uses.
fn anchored(source: Dimensions, width: u32, height: u32, mode: Size.Mode) Rect {
    const spare_x = @as(i64, source.width) - width;
    const spare_y = @as(i64, source.height) - height;
    const x = @divTrunc(spare_x, 2);
    const y = switch (mode) {
        .top => 0,
        .bottom => spare_y,
        .center, .fit => @divTrunc(spare_y, 2),
    };
    // What of the rectangle is inside the picture.
    const left = std.math.clamp(x, 0, source.width);
    const top = std.math.clamp(y, 0, source.height);
    const right = std.math.clamp(x + width, 0, source.width);
    const bottom = std.math.clamp(y + height, 0, source.height);
    // All four are inside 0 and the u32 sides.
    return .{ .x = @intCast(left), .y = @intCast(top), .width = @intCast(right - left), .height = @intCast(bottom - top) };
}

/// What createThumb does with a picture of this size: imaging's Resize, Fit or Fill.
pub fn planFor(source: Dimensions, size: Size) Plan {
    if (size.width == 0 or size.height == 0) return .{ .resize = step(source, scaled(source, size.width, size.height)) };
    const aspect = float(source.width) / float(source.height);
    const wanted = float(size.width) / float(size.height);
    const target: Dimensions = .{ .width = size.width, .height = size.height };

    if (size.mode == .fit) {
        if (source.width <= size.width and source.height <= size.height) return .{};
        const to = if (aspect > wanted)
            scaled(source, size.width, truncated(float(size.width) / aspect))
        else
            scaled(source, truncated(float(size.height) * aspect), size.height);
        return .{ .resize = step(source, to) };
    }

    if (std.meta.eql(source, target)) return .{};
    if (source.width >= 100 and source.height >= 100) {
        const rect = if (aspect < wanted)
            anchored(source, source.width, truncated(@max(1.0, float(source.width) * float(size.height) / float(size.width)) + 0.5), size.mode)
        else
            anchored(source, truncated(@max(1.0, float(source.height) * float(size.width) / float(size.height)) + 0.5), source.height, size.mode);
        return .{ .before = rect, .resize = step(.{ .width = rect.width, .height = rect.height }, target) };
    }
    // Small pictures are scaled first and cut after.
    const to = if (aspect < wanted) scaled(source, size.width, 0) else scaled(source, 0, size.height);
    const rect = anchored(to, size.width, size.height, size.mode);
    const whole: Rect = .{ .x = 0, .y = 0, .width = to.width, .height = to.height };
    return .{ .resize = step(source, to), .after = if (std.meta.eql(rect, whole)) null else rect };
}

/// The EXIF orientation of a JPEG, 1 to 8; 0 without one.
pub fn orientation(data: Bytes) u4 {
    return readOrientation(data) catch 0;
}

fn readOrientation(data: Bytes) !u4 {
    var in: std.Io.Reader = .fixed(data);
    if (try in.takeInt(u16, .big) != 0xffd8) return 0;
    while (true) {
        const marker = try in.takeInt(u16, .big);
        const size = try in.takeInt(u16, .big);
        if (marker >> 8 != 0xff) return 0;
        if (marker == 0xffe1) break;
        if (size < 2) return 0;
        try in.discardAll(size - 2);
    }
    if (try in.takeInt(u32, .big) != 0x45786966) return 0; // "Exif"
    try in.discardAll(2);
    const endian: std.lang.Endian = switch (try in.takeInt(u16, .big)) {
        0x4d4d => .big,
        0x4949 => .little,
        else => return 0,
    };
    try in.discardAll(2);
    const offset = try in.takeInt(u32, endian);
    if (offset < 8) return 0;
    try in.discardAll(offset - 8);
    var tags = try in.takeInt(u16, endian);
    while (tags > 0) : (tags -= 1) {
        if (try in.takeInt(u16, endian) != 0x0112) {
            try in.discardAll(10);
            continue;
        }
        try in.discardAll(6);
        const value = try in.takeInt(u16, endian);
        return if (value >= 1 and value <= 8) @intCast(value) else 0; // Checked in the condition.
    }
    return 0;
}

/// The picture turned upright, as a new one of `gpa`; null when it already is.
pub fn upright(gpa: Allocator, image: Image, turn: u4) !?Image {
    if (turn < 2 or turn > 8) return null;
    const sideways = turn >= 5;
    const out: Image = try .alloc(gpa, if (sideways) image.height else image.width, if (sideways) image.width else image.height);
    const right = image.width - 1;
    const bottom = image.height - 1;
    for (0..out.height) |y| {
        const row = out.row(y);
        for (0..out.width) |x| {
            const from: struct { usize, usize } = switch (turn) {
                2 => .{ right - x, y }, // flipped left to right
                3 => .{ right - x, bottom - y }, // turned by 180
                4 => .{ x, bottom - y }, // flipped top to bottom
                5 => .{ y, x }, // transposed
                6 => .{ y, bottom - x }, // turned by 90 clockwise
                7 => .{ right - y, bottom - x }, // transversed
                else => .{ right - y, x }, // turned by 90 counter clockwise
            };
            @memcpy(row[x * 4 ..][0..4], image.row(from[1])[from[0] * 4 ..][0..4]);
        }
    }
    return out;
}

pub const Format = enum {
    jpeg,
    gif,
    png,

    /// By the stored type of the original; all the others, WebP too, become PNG.
    pub fn of(content_type: Bytes) !Format {
        if (std.mem.eql(u8, content_type, "image/jpeg")) return .jpeg;
        if (std.mem.eql(u8, content_type, "image/gif")) return .gif;
        // Go keeps these two; there is no encoder for them here.
        if (std.mem.eql(u8, content_type, "image/tiff") or std.mem.eql(u8, content_type, "image/bmp")) return error.UnsupportedThumbFormat;
        return .png;
    }

    pub fn contentType(format: Format) Bytes {
        return switch (format) {
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .png => "image/png",
        };
    }
};

pub const default_max_pixels = 100 << 20;

pub const Options = struct {
    size: Size,
    /// The stored type of the original.
    content_type: Bytes,
    /// PB_THUMBS_MAX_SOURCE_PIXELS, 0 for the default. Also the limit of the thumb itself, which Go does not
    /// have.
    max_pixels: u64 = 0,
};

pub const Thumb = struct {
    /// Of the `gpa` given to `make`.
    bytes: []u8,
    content_type: Bytes,
};

/// The thumb of the encoded picture `source`, made on a worker thread. `gpa` must be thread safe.
pub fn make(gpa: Allocator, io: std.Io, source: Bytes, options: Options) anyerror!Thumb {
    const on = worker.io(io);
    var task = on.concurrent(render, .{ gpa, source, options }) catch return render(gpa, source, options);
    return task.await(on);
}

fn checkPixels(size: Dimensions, limit: u64) !void {
    // Two u32 fit in a u64.
    if (@as(u64, size.width) * size.height > limit) return error.ImageTooLarge;
}

/// `make` on the calling thread.
pub fn render(gpa: Allocator, source: Bytes, options: Options) anyerror!Thumb {
    const format: Format = try .of(options.content_type);
    const limit = if (options.max_pixels == 0) default_max_pixels else options.max_pixels;
    try checkPixels(try codec.probe(gpa, source), limit);

    var picture: Image = try codec.decode(gpa, source);
    defer picture.free(gpa);
    if (try upright(gpa, picture, orientation(source))) |turned| {
        picture.free(gpa);
        picture = turned;
    }
    if (picture.width == 0 or picture.height == 0) return error.InvalidImage;

    const dimensions: Dimensions = .{ .width = picture.width, .height = picture.height };
    const plan = planFor(dimensions, options.size);
    // Before anything of that size is made: the step in between can be larger than the result.
    if (plan.resize) |to| {
        try checkPixels(to, limit);
        // The picture between the two passes: the new width, the old height.
        const height = if (plan.before) |rect| rect.height else dimensions.height;
        try checkPixels(.{ .width = to.width, .height = height }, limit);
    }
    try checkPixels(plan.result(dimensions), limit);

    var view = picture;
    if (plan.before) |rect| view = view.view(rect);
    var resized: ?Image = null;
    defer if (resized) |image| image.free(gpa);
    if (plan.resize) |to| {
        resized = try resize.linear(gpa, view, to.width, to.height);
        view = resized.?; // Set in the line above.
    }
    if (plan.after) |rect| view = view.view(rect);

    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer out.deinit();
    switch (format) {
        .jpeg => try codec.writeJpeg(gpa, &out.writer, view, 95),
        .gif => try gif.write(gpa, &out.writer, view),
        .png => try png.write(gpa, &out.writer, view),
    }
    return .{ .bytes = try out.toOwnedSlice(), .content_type = format.contentType() };
}

test {
    _ = codec;
    _ = @import("thumb_test.zig");
}
