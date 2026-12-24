// Ported from: apis/middlewares_gzip.go
// PocketBase derives this middleware from labstack/echo middleware/compress.go.
// Unlike Go, an event stream and an answer that is already encoded are left as they are.
const std = @import("std");
const Event = @import("../../tools/router/Event.zig");
const Router = @import("../../tools/router/Router.zig");
const worker = @import("../../tools/worker.zig");
const flate = std.compress.flate;
const Writer = std.Io.Writer;
const S = []const u8;
/// A buffered body longer than this is compressed on a worker.
const inline_limit = 64 << 10;
pub const middleware: Router.Middleware = .{ .id = "pbGzip", .call = defaults };
/// `level` is that of Go: -2 Huffman only, -1 and 0 the default, 1 to 9.
pub const Options = struct { min_length: usize = 0, level: i8 = -1 };
fn defaults(e: *Event) Event.Error!void {
    try apply(e, .{});
}

const Encoder = union(enum) {
    none,
    full: *flate.Compress,
    huffman: *flate.Compress.Huffman,

    /// Writes the gzip header to `out`, which needs a buffer.
    fn init(a: std.mem.Allocator, out: *Writer, level: i8) Event.Error!Encoder {
        const buffer = try a.alloc(u8, flate.max_window_len);
        _ = try out.writableSliceGreedy(16);
        if (level == -2) {
            const h = try a.create(flate.Compress.Huffman);
            h.* = try .init(out, buffer, .gzip);
            return .{ .huffman = h };
        }
        const c = try a.create(flate.Compress);
        c.* = try .init(out, buffer, .gzip, switch (level) {
            1 => .level_1,
            2 => .level_2,
            3 => .level_3,
            4 => .level_4,
            5 => .level_5,
            7 => .level_7,
            8 => .level_8,
            9 => .level_9,
            else => .level_6,
        });
        return .{ .full = c };
    }
    fn writer(self: Encoder) ?*Writer {
        return switch (self) {
            .none => null,
            .full => |c| &c.writer,
            .huffman => |h| &h.writer,
        };
    }
    fn finish(self: Encoder) Writer.Error!void {
        switch (self) {
            .none => {},
            .full => |c| try c.finish(),
            .huffman => |h| try h.finish(),
        }
    }
};

/// Whether the answer as it is so far may be encoded.
fn encodable(e: *const Event) bool {
    return !std.mem.startsWith(u8, e.responseHeader("Content-Type"), "text/event-stream") and
        e.responseHeader("Content-Encoding").len == 0;
}

fn mark(e: *Event) Event.Error!void {
    e.removeHeader("Content-Length");
    try e.header("Content-Encoding", "gzip");
}

/// Lives while the rest of the chain runs; `Event.flush` calls into it.
pub const State = struct {
    options: Options,
    decided: bool = false,
    /// The headers say gzip.
    marked: bool = false,
    /// Where the compressed bytes of a streamed answer go.
    raw: ?*Writer = null,
    encoder: Encoder = .none,

    /// Before the headers are sent: a flushed answer is compressed however short it is.
    pub fn announce(g: *State, e: *Event) Event.Error!void {
        if (g.decided) return;
        g.decided = true;
        if (e.streaming != null or !encodable(e)) return;
        try mark(e);
        g.marked = true;
    }
    /// Once there is a sink: what is written from now on goes through the compressor.
    pub fn start(g: *State, e: *Event) Event.Error!void {
        if (!g.marked or g.raw != null) return;
        const raw = e.sink orelse return;
        g.encoder = try .init(e.arena, raw, g.options.level);
        g.raw = raw;
        e.sink = g.encoder.writer();
    }
    pub fn flush(g: *State) Event.Error!void {
        if (g.encoder.writer()) |w| try w.flush();
    }
    fn end(g: *State, e: *Event) Event.Error!void {
        if (g.raw) |raw| {
            e.sink = raw;
            return g.encoder.finish();
        }
        if (!g.marked) {
            if (e.streaming != null or e.output.len == 0 or e.output.len < g.options.min_length or !encodable(e)) return;
            try mark(e);
        }
        const request = e.request;
        if (request != null and e.output.len > inline_limit) {
            const io = worker.io(request.?.io);
            var job = io.concurrent(compress, .{ e.arena, e.output, g.options.level }) catch return error.Internal;
            e.output = try job.await(io);
        } else e.output = try compress(e.arena, e.output, g.options.level);
    }
};

fn compress(a: std.mem.Allocator, bytes: S, level: i8) Event.Error!S {
    var out: Writer.Allocating = try .initCapacity(a, 512);
    const encoder: Encoder = try .init(a, &out.writer, level);
    if (encoder.writer()) |w| try w.writeAll(bytes);
    try encoder.finish();
    return out.written();
}

pub fn apply(e: *Event, options: Options) Event.Error!void {
    try e.addHeader("Vary", "Accept-Encoding");
    if (std.mem.find(u8, e.requestHeader("Accept-Encoding"), "gzip") == null) return e.next();
    var state: State = .{ .options = options };
    const outer = e.gzip;
    e.gzip = &state;
    defer e.gzip = outer;
    // What was written before an error still has to be finished; an error answer written later is not compressed.
    e.next() catch |err| {
        try state.end(e);
        return err;
    };
    try state.end(e);
}

fn gunzip(a: std.mem.Allocator, bytes: S) !S {
    var input: std.Io.Reader = .fixed(bytes);
    var stream: flate.Decompress = .init(&input, .gzip, try a.alloc(u8, flate.max_window_len));
    return stream.reader.allocRemaining(a, .unlimited);
}

var streamed_out: *Writer = undefined; // set by the test before the chain runs
fn streamed(e: *Event) Event.Error!void {
    try e.write("first ");
    // What `flush` does with the stream of a real response.
    e.sink = streamed_out;
    try e.flush();
    // A flush leaves all that was written readable.
    if (e.sink == null) return error.Internal;
    try e.write("second");
}

test "Gzip levels and flushed stream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try a.alloc(u8, 200_000);
    for (text, 0..) |*c, i| c.* = @truncate(i / 7); // any byte will do
    for ([_]i8{ -2, -1, 0, 1, 9 }) |level| {
        try std.testing.expectEqualSlices(u8, text, try gunzip(a, try compress(a, text, level)));
    }
    var out: Writer.Allocating = .init(a);
    var e: Event = .{
        .arena = a,
        .incoming = &.{.{ .key = "Accept-Encoding", .value = "gzip" }},
        .chain = &.{.{ .call = streamed }},
    };
    streamed_out = &out.writer;
    try apply(&e, .{ .min_length = 1000 });
    try std.testing.expectEqualStrings("gzip", e.responseHeader("Content-Encoding"));
    try std.testing.expectEqualStrings("first second", try gunzip(a, out.written()));
}

test "Gzip threshold and SSE" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (0..3) |i| {
        var e: Event = .{ .arena = arena.allocator(), .incoming = &.{.{ .key = "Accept-Encoding", .value = "gzip" }} };
        e.chain = switch (i) {
            0 => &.{.{ .call = sse }},
            else => &.{.{ .call = plain }},
        };
        try apply(&e, .{ .min_length = if (i == 1) 5 else 4 });
        try std.testing.expect(std.mem.startsWith(u8, e.output, "\x1f\x8b") == (i == 2));
        if (i == 2) try std.testing.expectEqualStrings("true", try gunzip(arena.allocator(), e.output));
    }
}

fn sse(e: *Event) Event.Error!void {
    try e.blob(200, "text/event-stream", "true");
}
fn plain(e: *Event) Event.Error!void {
    try e.blob(200, "application/json", "true");
}
