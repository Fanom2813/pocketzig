// Partial port of: tools/filesystem/blob/reader.go (only reading an object of S3 from any place)
//! The content of a stored object as a reader that can seek: the request is sent when the first byte is
//! asked for, and again after a seek, then for the bytes from there on. It must stay where it is while
//! `interface` is used.
const Source = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const S3 = @import("S3.zig");
const Driver = @import("Driver.zig");
const Bytes = []const u8;

driver: Driver,
/// Holds what each request needs.
arena: Allocator,
key: Bytes,
size: u64,
offset: u64 = 0,
object: ?S3.Object = null,
/// Why the reader says error.ReadFailed.
failure: ?anyerror = null,
interface: std.Io.Reader,

pub fn init(s3: *const S3, arena: Allocator, key: Bytes, size: u64, buffer: []u8) Source {
    return .{
        .driver = .{ .s3 = s3 },
        .arena = arena,
        .key = key,
        .size = size,
        .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
    };
}

pub fn seekTo(source: *Source, offset: u64) void {
    source.close();
    source.offset = offset;
    source.interface.seek = 0;
    source.interface.end = 0;
}

pub fn close(source: *Source) void {
    if (source.object) |object| object.close();
    source.object = null;
}

fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
    // The vtable is only that of the `interface` of a Source, so the parent has its alignment.
    const source: *Source = @alignCast(@fieldParentPtr("interface", reader));
    if (source.object == null) {
        // S3 refuses a range that starts past the end.
        if (source.offset >= source.size) return error.EndOfStream;
        source.open() catch |err| {
            source.failure = err;
            return error.ReadFailed;
        };
    }
    return source.object.?.body().stream(writer, limit); // Set above.
}

fn open(source: *Source) !void {
    const offset = std.math.cast(i64, source.offset) orelse return error.InvalidOffset;
    var call: S3.Call = .{ .arena = source.arena };
    const found = source.driver.newRangeReader(&call, source.key, offset, -1) catch |err| return Driver.normalizeError(err, call.response_error);
    source.object = found.object;
}
