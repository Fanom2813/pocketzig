// Partial port of: github.com/disintegration/imaging resize.go (MIT license, Copyright 2012 Grigory Dryapak)
// (missing: every filter but Linear, the only one PocketBase asks for)
//! imaging.Resize with the Linear filter: a triangle over the values as they are (not over linear light),
//! weighted by alpha; what lies outside the picture is left out and the rest counts for more. One pass across
//! and one down, in f64 as Go has it, so that the pixels are the same as Go's.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("thumb.zig").Image;

/// The source pixels of one destination pixel: `len` of them from `first` on, their weights from `at` on.
const Span = struct { first: usize, at: usize, len: usize };

const Weights = struct {
    spans: []Span,
    values: []f64,

    /// precomputeWeights. All weights of a triangle inside the picture are above zero or at its ends zero, so
    /// those of one destination pixel are of pixels in a row.
    fn init(gpa: Allocator, to: u32, from: u32) !Weights {
        const du = @as(f64, @floatFromInt(from)) / @as(f64, @floatFromInt(to));
        const scale = @max(du, 1.0);
        const reach = @ceil(scale);
        // Two sides and the middle. `reach` is at most `from`, which is a u32.
        const most = @min(from, @as(usize, @intFromFloat(reach)) * 2 + 1);
        const spans = try gpa.alloc(Span, to);
        errdefer gpa.free(spans);
        const values = try gpa.alloc(f64, try std.math.mul(usize, to, most));
        var at: usize = 0;
        for (spans, 0..) |*span, v| {
            const fu = (@as(f64, @floatFromInt(v)) + 0.5) * du - 0.5;
            const last = @as(f64, @floatFromInt(from - 1));
            // Both are clamped to the picture.
            var u: usize = @intFromFloat(std.math.clamp(@ceil(fu - reach), 0, last));
            const end: usize = @intFromFloat(std.math.clamp(@floor(fu + reach), 0, last));
            span.* = .{ .first = u, .at = at, .len = 0 };
            var sum: f64 = 0;
            while (u <= end) : (u += 1) {
                const weight = 1.0 - @abs((@as(f64, @floatFromInt(u)) - fu) / scale);
                if (weight <= 0) {
                    if (span.len == 0) span.first = u + 1;
                    continue;
                }
                sum += weight;
                values[at] = weight;
                at += 1;
                span.len += 1;
            }
            if (sum != 0) for (values[span.at..at]) |*weight| {
                weight.* /= sum;
            };
        }
        return .{ .spans = spans, .values = values };
    }

    fn deinit(weights: Weights, gpa: Allocator) void {
        gpa.free(weights.spans);
        gpa.free(weights.values);
    }
};

/// One destination pixel while it is summed up.
const Sum = struct {
    color: @Vector(3, f64) = @splat(0),
    alpha: f64 = 0,

    fn add(sum: *Sum, pixel: *const [4]u8, weight: f64) void {
        const weighted = @as(f64, @floatFromInt(pixel[3])) * weight;
        const color: @Vector(3, f64) = .{ @floatFromInt(pixel[0]), @floatFromInt(pixel[1]), @floatFromInt(pixel[2]) };
        sum.color += color * @as(@Vector(3, f64), @splat(weighted));
        sum.alpha += weighted;
    }

    fn store(sum: Sum, pixel: *[4]u8) void {
        if (sum.alpha == 0) {
            pixel.* = @splat(0);
            return;
        }
        const inverse = 1.0 / sum.alpha;
        inline for (0..3) |i| pixel[i] = clamp(sum.color[i] * inverse);
        pixel[3] = clamp(sum.alpha);
    }
};

/// Rounds half up, into a byte.
fn clamp(value: f64) u8 {
    return std.math.lossyCast(u8, value + 0.5);
}

fn across(gpa: Allocator, source: Image, width: u32) !Image {
    const weights: Weights = try .init(gpa, width, source.width);
    defer weights.deinit(gpa);
    const image: Image = try .alloc(gpa, width, source.height);
    for (0..source.height) |y| {
        const from = source.row(y);
        const to = image.row(y);
        for (weights.spans, 0..) |span, x| {
            var sum: Sum = .{};
            for (weights.values[span.at..][0..span.len], span.first..) |weight, u| sum.add(from[u * 4 ..][0..4], weight);
            sum.store(to[x * 4 ..][0..4]);
        }
    }
    return image;
}

fn down(gpa: Allocator, source: Image, height: u32) !Image {
    const weights: Weights = try .init(gpa, height, source.height);
    defer weights.deinit(gpa);
    const image: Image = try .alloc(gpa, source.width, height);
    for (weights.spans, 0..) |span, y| {
        const to = image.row(y);
        for (0..source.width) |x| {
            var sum: Sum = .{};
            for (weights.values[span.at..][0..span.len], span.first..) |weight, v| sum.add(source.row(v)[x * 4 ..][0..4], weight);
            sum.store(to[x * 4 ..][0..4]);
        }
    }
    return image;
}

/// A new picture of `gpa`; neither side of either is 0. A side that stays is not passed over, as in imaging.
pub fn linear(gpa: Allocator, source: Image, width: u32, height: u32) !Image {
    if (source.width != width and source.height != height) {
        const first = try across(gpa, source, width);
        defer first.free(gpa);
        return down(gpa, first, height);
    }
    return if (source.width != width) across(gpa, source, width) else down(gpa, source, height);
}
