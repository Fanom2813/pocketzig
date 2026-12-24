// Ported from: tools/router/event.go, unmarshal_request_data.go, rereadable_read_closer.go, net/http request.go (ParseForm)
//! The request and the answer of one call, on top of Dusty or, in tests, on plain values. Everything lives in `arena`.
//!
//! An answer is collected in `output`, which borrows what a handler writes, until `flush` or `stream` sends the headers;
//! from then on `sink` takes the bytes. On a real connection each read of the body and each write of the answer has its
//! own deadline (`Limits`), so a slow client can not hold a request for ever and a long transfer is not cut short.
const std = @import("std");
const dusty = @import("dusty");
const Router = @import("Router.zig");
const Pattern = @import("Pattern.zig");
const ApiError = @import("ApiError.zig");
const picker = @import("../picker.zig");
const codec = @import("../json.zig");
const multipart = @import("multipart.zig");
const binding = @import("binding.zig");
const Gzip = @import("../../apis/middlewares/gzip.zig").State;
const Value = codec.Value;
const Self = @This();
const S = []const u8;
const m = std.mem;
const A = m.Allocator;
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
pub const Error = error{ Api, BadRequest, Internal, ReadFailed, WriteFailed, OutOfMemory, InvalidRedirect, MissingFile, TooLarge, UnsupportedContentType };
pub const Pair = struct { key: S, value: S };
pub const Pairs = std.ArrayList(Pair);

arena: A,
api: ?*@import("../../apis/ApiEvent.zig") = null,
method: S = "GET",
/// Escaped, as the client sent it.
path: S = "/",
query_string: S = "",
/// The request headers.
incoming: []const Pair = &.{},
remote: S = "invalid IP",
tls: bool = false,
/// The whole request body, once it has been read.
body: ?S = null,
input: ?*Reader = null,
/// The declared Content-Length; null when the body has none.
length: ?usize = null,
limit: usize = 32 << 20,
temp: ?multipart.Temp = null,
io: ?std.Io = null,
modifiers: picker.Registry = .empty,
search_result: bool = false,
/// The body has only the members of `?fields=` already.
picked: bool = false,
multipart_memory: usize = 16 << 20,
/// The multipart body as it came, to replay it.
envelope: std.ArrayList(multipart.Piece) = .empty,
uploads: std.ArrayList(multipart.File) = .empty,
form: ?[]const Pair = null,
params: ?[]const Pair = null,
values: codec.Object = .empty,
pattern: ?Pattern = null,
path_values: Pairs = .empty,
chain: []const Router.Middleware = &.{},
cursor: usize = 0,
/// What the running handler was bound with.
data: ?*const anyopaque = null,
failure: ?ApiError = null,
code: u10 = 0,
headers: Pairs = .empty,
output: S = "",
sink: ?*Writer = null,
/// Set while the gzip middleware runs.
gzip: ?*Gzip = null,
request: ?*dusty.Request = null,
response: ?*dusty.Response = null,
streaming: ?dusty.StreamingBodyWriter = null,
/// What `sink` writes to on a real connection, once the headers are out.
out: ?*Out = null,
limits: Limits = .{},

/// How long a request may wait, in place of one deadline for all of it. Used with `serveLimited`.
pub const Limits = struct {
    /// The longest wait in one read of the body or one write of the answer.
    step: std.Io.Duration = .fromSeconds(60),
    /// Bytes a second that the client has to manage, counted over the time spent waiting for it. So one byte now
    /// and then does not keep a request open, and a large body does not run out of time.
    rate: u32 = 1024,
    /// For the work of the handler itself (Go's WriteTimeout).
    handler: std.Io.Duration = .fromSeconds(5 * 60),
    /// For an event stream between two events, which has its own idle limit.
    stream: std.Io.Duration = .fromSeconds(24 * 60 * 60),
};

/// The time spent waiting for the client in one direction.
const Pace = struct {
    spent: u64 = 0,
    bytes: u64 = 0,

    /// Before a read or write. Returns when it began.
    fn arm(p: Pace, req: *dusty.Request, limits: Limits) std.Io.Timestamp {
        const now = std.Io.Timestamp.now(req.io, .awake);
        const step = nanoseconds(limits.step);
        const earned = if (limits.rate == 0) step else p.bytes / limits.rate *| std.time.ns_per_s;
        const left = @min(step, (step +| earned) -| p.spent);
        req.setTimeout(.{ .deadline = .{ .raw = now.addDuration(.fromNanoseconds(left)), .clock = .awake } });
        return now;
    }

    /// After it: what it took counts, and `rest` is the deadline until the next one.
    fn done(p: *Pace, req: *dusty.Request, began: std.Io.Timestamp, bytes: usize, rest: std.Io.Duration) void {
        p.spent +|= nanoseconds(began.durationTo(.now(req.io, .awake)));
        p.bytes +|= bytes;
        allow(req, rest);
    }

    fn nanoseconds(d: std.Io.Duration) u64 {
        // A clock that went back counts as no time.
        return std.math.cast(u64, d.toNanoseconds()) orelse 0;
    }
};

fn allow(req: *dusty.Request, rest: std.Io.Duration) void {
    req.setTimeout(.{ .duration = .{ .raw = rest, .clock = .awake } });
}

/// The most that one deadline has to cover.
const piece = 64 * 1024;

/// The request body, each read of it under its own deadline.
const Body = struct {
    inner: *Reader,
    req: *dusty.Request,
    limits: Limits,
    pace: Pace = .{},
    interface: Reader,

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const b: *Body = @alignCast(@fieldParentPtr("interface", r));
        const began = b.pace.arm(b.req, b.limits);
        var n: usize = 0;
        defer b.pace.done(b.req, began, n, b.limits.handler);
        n = try b.inner.stream(w, limit.min(.limited(piece)));
        return n;
    }
};

/// A streamed answer, each write of it under its own deadline.
const Out = struct {
    inner: *Writer,
    req: *dusty.Request,
    limits: Limits,
    /// The deadline between two writes.
    rest: std.Io.Duration,
    pace: Pace = .{},
    interface: Writer,
    buffer: [4096]u8,

    fn send(o: *Out, bytes: S) Writer.Error!void {
        var left = bytes;
        while (left.len != 0) {
            const part = left[0..@min(left.len, piece)];
            const began = o.pace.arm(o.req, o.limits);
            var n: usize = 0;
            defer o.pace.done(o.req, began, n, o.rest);
            try o.inner.writeAll(part);
            n = part.len;
            left = left[part.len..];
        }
    }

    fn drain(w: *Writer, data: []const S, splat: usize) Writer.Error!usize {
        const o: *Out = @alignCast(@fieldParentPtr("interface", w));
        if (w.end != 0) {
            try o.send(w.buffered());
            w.end = 0;
            return 0;
        }
        for (data, 0..) |part, i| {
            if (part.len == 0) continue;
            if (i == data.len - 1 and splat == 0) break;
            try o.send(part);
            return part.len;
        }
        return 0;
    }

    fn flush(w: *Writer) Writer.Error!void {
        const o: *Out = @alignCast(@fieldParentPtr("interface", w));
        try o.send(w.buffered());
        w.end = 0;
        const began = o.pace.arm(o.req, o.limits);
        defer o.pace.done(o.req, began, 0, o.rest);
        try o.inner.flush();
    }
};

/// Stops the watch of `watchGone`. Call it before what the callback uses goes away.
pub const Watch = struct {
    io: ?std.Io = null,
    task: ?std.Io.Future(void) = null,

    pub fn stop(w: *Watch) void {
        const io = w.io orelse return;
        if (w.task) |*task| task.cancel(io);
        w.task = null;
    }
};

/// Calls `gone` when the client closes the connection, which a handler that only writes, an event stream, would
/// otherwise see at its next write. The connection is not used for another request afterwards.
/// Without a connection, as in tests, nothing is watched.
pub fn watchGone(e: *Self, context: anytype, comptime gone: fn (@TypeOf(context)) void) Error!Watch {
    const req = e.request orelse return .{};
    const res = e.response orelse return .{};
    res.keepalive = false;
    // The socket, also under TLS: whatever still comes is thrown away unread, so the TLS state is not touched.
    const Reading = struct {
        fn run(socket: std.Io.net.Stream, io: std.Io, ctx: @TypeOf(context)) void {
            var buffer: [64]u8 = undefined;
            var reader = socket.reader(io, &buffer);
            _ = reader.interface.discardRemaining() catch {
                if (reader.err) |err| if (err == error.Canceled) return;
            };
            gone(ctx);
        }
    };
    const tcp = req.transport.tcp_reader orelse return .{};
    const task = req.io.concurrent(Reading.run, .{ tcp.stream, req.io, context }) catch return error.Internal;
    return .{ .io = req.io, .task = task };
}

pub fn next(e: *Self) Error!void {
    if (e.cursor >= e.chain.len) return;
    const h = e.chain[e.cursor];
    e.cursor += 1;
    e.data = h.data;
    try h.call(e);
}
pub fn written(e: *const Self) bool {
    return e.code != 0;
}
pub fn status(e: *const Self) u10 {
    return e.code;
}
pub fn remoteIP(e: *const Self) S {
    return e.remote;
}
pub fn isTLS(e: *const Self) bool {
    return e.tls;
}
pub fn setPathValue(e: *Self, key: S, value: S) Error!void {
    for (e.path_values.items) |*pair| {
        if (eq(pair.key, key)) {
            pair.value = try e.arena.dupe(u8, value);
            return;
        }
    }
    try e.path_values.append(e.arena, .{ .key = try e.arena.dupe(u8, key), .value = try e.arena.dupe(u8, value) });
}

pub fn pathValue(e: *const Self, key: S) Error!S {
    for (e.path_values.items) |pair| if (eq(pair.key, key)) return pair.value;
    const p = e.pattern orelse return "";
    return Pattern.decode(e.arena, p.capture(e.path, key));
}
pub fn set(e: *Self, key: S, value: Value) Error!void {
    try e.values.put(e.arena, key, value);
}
pub fn setAll(e: *Self, obj: codec.Object) Error!void {
    for (obj.keys(), obj.values()) |key, value| try e.set(key, value);
}
pub fn getAll(e: *const Self) Error!codec.Object {
    return e.values.clone(e.arena);
}
pub fn get(e: *const Self, key: S) ?Value {
    return e.values.get(key);
}
fn eq(x: S, y: S) bool {
    return m.eql(u8, x, y);
}
/// The first header of that name, "" without one.
pub fn requestHeader(e: *const Self, name: S) S {
    for (e.incoming) |h| if (std.ascii.eqlIgnoreCase(name, h.key)) return h.value;
    return "";
}
pub fn responseHeader(e: *const Self, name: S) S {
    for (e.headers.items) |h| if (std.ascii.eqlIgnoreCase(name, h.key)) return h.value;
    return "";
}
/// As Go writes headers: what would end the line becomes a space.
fn headerValue(a: A, value: S) A.Error!S {
    for (value, 0..) |c, i| {
        if ((c >= 32 and c != 127) or c == '\t') continue;
        const clean = try a.dupe(u8, value);
        for (clean[i..]) |*x| if ((x.* < 32 and x.* != '\t') or x.* == 127) {
            x.* = ' ';
        };
        return clean;
    }
    return value;
}
/// Adds one more header of that name. `key` and `value` are borrowed until the answer is sent.
pub fn addHeader(e: *Self, key: S, value: S) Error!void {
    if (key.len == 0) return error.BadRequest;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and m.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return error.BadRequest;
    // Room for the headers of a usual answer, so that the list does not grow several times.
    if (e.headers.capacity == 0) try e.headers.ensureTotalCapacity(e.arena, 12);
    try e.headers.append(e.arena, .{ .key = key, .value = try headerValue(e.arena, value) });
}
/// Sets a header, in place of the first of that name.
pub fn header(e: *Self, key: S, value: S) Error!void {
    for (e.headers.items) |*h| if (std.ascii.eqlIgnoreCase(key, h.key)) {
        h.value = try headerValue(e.arena, value);
        return;
    };
    try e.addHeader(key, value);
}
pub fn removeHeader(e: *Self, key: S) void {
    var i = e.headers.items.len;
    while (i > 0) {
        i -= 1;
        if (std.ascii.eqlIgnoreCase(key, e.headers.items[i].key)) _ = e.headers.orderedRemove(i);
    }
}
pub fn cookie(e: *const Self, name: S) ?S {
    var it = m.splitScalar(u8, e.requestHeader("Cookie"), ';');
    while (it.next()) |raw| {
        const item = m.trim(u8, raw, " \t");
        const i = m.findScalar(u8, item, '=') orelse continue;
        if (!eq(item[0..i], name)) continue;
        const value = item[i + 1 ..];
        return if (value.len > 1 and value[0] == '"' and value[value.len - 1] == '"') value[1 .. value.len - 1] else value;
    }
    return null;
}
pub fn setCookie(e: *Self, name: S, value: S, attributes: S) Error!void {
    if (name.len == 0 or m.findAny(u8, name, " =;") != null or m.findScalar(u8, value, ';') != null) return error.BadRequest;
    try e.addHeader("Set-Cookie", try m.concat(e.arena, u8, &.{ name, "=", value, if (attributes.len == 0) "" else "; ", attributes }));
}
/// Every pair of the query, repeated keys included. Pairs that can not be read are left out.
pub fn query(e: *Self) Error![]const Pair {
    if (e.params) |v| return v;
    var list: Pairs = .empty;
    _ = try binding.parsePairs(e.arena, e.query_string, &list);
    e.params = list.items;
    return list.items;
}
pub fn queryFirst(e: *Self, key: S) Error!S {
    for (try e.query()) |item| if (eq(item.key, key)) return item.value;
    return "";
}
pub fn fileFS(e: *Self, dir: std.Io.Dir, path: S) Error!void {
    try @import("static.zig").serve(e, dir, path);
}
/// Sets the status; only the first one counts.
pub fn noContent(e: *Self, code: u10) void {
    if (!e.written()) e.code = code;
}
/// Appends to the body. A buffered answer borrows `bytes` until it is sent.
pub fn write(e: *Self, bytes: S) Error!void {
    if (e.sink) |w| return w.writeAll(bytes);
    e.output = if (e.output.len == 0) bytes else try m.concat(e.arena, u8, &.{ e.output, bytes });
}
pub fn blob(e: *Self, code: u10, mime: S, bytes: S) Error!void {
    if (e.responseHeader("Content-Type").len == 0) try e.header("Content-Type", mime);
    e.noContent(code);
    try e.write(bytes);
}
pub fn string(e: *Self, code: u10, text: S) Error!void {
    try e.blob(code, "text/plain; charset=utf-8", text);
}
pub fn html(e: *Self, code: u10, text: S) Error!void {
    try e.blob(code, "text/html; charset=utf-8", text);
}
/// Go's encoding of a string value.
pub fn xml(e: *Self, code: u10, text: S) Error!void {
    var out: Writer.Allocating = .init(e.arena);
    try out.writer.writeAll("<string>");
    for (text) |c| switch (c) {
        '&' => try out.writer.writeAll("&amp;"),
        '<' => try out.writer.writeAll("&lt;"),
        '>' => try out.writer.writeAll("&gt;"),
        '"' => try out.writer.writeAll("&#34;"),
        '\'' => try out.writer.writeAll("&#39;"),
        '\t' => try out.writer.writeAll("&#x9;"),
        '\n' => try out.writer.writeAll("&#xA;"),
        '\r' => try out.writer.writeAll("&#xD;"),
        else => try out.writer.writeByte(c),
    };
    try out.writer.writeAll("</string>");
    try e.xmlEncoded(code, out.written());
}
/// An XML document that the caller encoded, after the XML header.
pub fn xmlEncoded(e: *Self, code: u10, encoded: S) Error!void {
    try e.blob(code, "application/xml; charset=utf-8", try m.concat(e.arena, u8, &.{ "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n", encoded }));
}
/// Whether `json` cuts an answer with this status down to the `fields` of the query.
pub fn picksFields(e: *Self, code: u10) Error!bool {
    return code >= 200 and code < 300 and e.query_string.len != 0 and (try e.queryFirst("fields")).len != 0;
}
/// JSON, cut down to the `fields` of the query when it is a success.
pub fn json(e: *Self, code: u10, value: Value) Error!void {
    var v = value;
    if (try e.picksFields(code)) {
        const fields = try e.queryFirst("fields");
        v = picker.pickWith(e.arena, v, fields, e.search_result, e.modifiers) catch |err| switch (err) {
            error.InvalidModifierData => value,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadRequest,
        };
    }
    var out: Writer.Allocating = try .initCapacity(e.arena, 512);
    v.write(e.arena, &out.writer) catch return error.WriteFailed;
    try e.blob(code, "application/json", out.written());
}
pub fn redirect(e: *Self, code: u10, url: S) Error!void {
    if (code < 300 or code > 399) return error.InvalidRedirect;
    try e.header("Location", url);
    e.noContent(code);
}
pub fn fail(e: *Self, code: u10, message: S, raw: ApiError.Raw) Error {
    e.failure = ApiError.standard(e.arena, code, message, raw) catch return error.OutOfMemory;
    return error.Api;
}
pub fn apiError(e: *Self, code: u10, message: S, raw: ApiError.Raw) Error {
    e.failure = ApiError.init(e.arena, code, message, raw) catch return error.OutOfMemory;
    return error.Api;
}
pub fn badRequestError(e: *Self, message: S, raw: ApiError.Raw) Error {
    return e.fail(400, message, raw);
}
pub fn unauthorizedError(e: *Self, message: S, raw: ApiError.Raw) Error {
    return e.fail(401, message, raw);
}
pub fn forbiddenError(e: *Self, message: S, raw: ApiError.Raw) Error {
    return e.fail(403, message, raw);
}
pub fn notFoundError(e: *Self, message: S, raw: ApiError.Raw) Error {
    return e.fail(404, message, raw);
}
pub fn tooManyRequestsError(e: *Self, message: S, raw: ApiError.Raw) Error {
    return e.fail(429, message, raw);
}
pub fn internalServerError(e: *Self, message: S, raw: ApiError.Raw) Error {
    return e.fail(500, message, raw);
}
/// Writes the answer of a failed call, unless one has been started.
pub fn handleError(e: *Self, err: Error) Error!void {
    if (e.written()) return;
    const failure = e.failure orelse switch (err) {
        error.TooLarge => try ApiError.init(e.arena, 413, "Request entity too large", .none),
        error.UnsupportedContentType => try ApiError.standard(e.arena, 400, "Unsupported Content-Type", .none),
        error.Internal, error.OutOfMemory, error.WriteFailed => try ApiError.standard(e.arena, 500, "", .{ .cause = err }),
        else => try ApiError.from(e.arena, .{ .cause = err }),
    };
    // As Go: an answer to HEAD has the status and the type of the error and no body.
    if (std.mem.eql(u8, e.method, "HEAD")) {
        if (e.responseHeader("Content-Type").len == 0) try e.header("Content-Type", "application/json");
        return e.noContent(failure.status);
    }
    var out: Writer.Allocating = .init(e.arena);
    failure.write(e.arena, &out.writer) catch return error.WriteFailed;
    try e.blob(failure.status, "application/json", out.written());
}
test "handleError: no body for HEAD" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var e: Self = .{ .arena = arena.allocator(), .method = "HEAD" };
    try e.handleError(error.TooLarge);
    try std.testing.expectEqual(413, e.status());
    try std.testing.expectEqualStrings("application/json", e.responseHeader("Content-Type"));
    try std.testing.expectEqualStrings("", e.output);
}
fn commit(e: *Self, res: *dusty.Response) Error!void {
    res.status = @TypeOf(res.status).fromCode(if (e.code == 0) 200 else e.code) catch return error.Internal;
    for (e.headers.items) |h| res.headers.add(h.key, h.value) catch return error.WriteFailed;
}
/// Sends the headers and what has been written; later writes go out as they come.
pub fn flush(e: *Self) Error!void {
    e.noContent(200);
    if (e.gzip) |g| try g.announce(e);
    if (e.response) |res| if (e.streaming == null) {
        try e.commit(res);
        // No buffer of its own: `Out` has it, or the connection's write buffer.
        e.streaming = res.stream(&.{}) catch return error.WriteFailed;
        if (e.streaming) |*streaming| {
            const req = e.request orelse return error.Internal;
            const event_stream = m.startsWith(u8, e.responseHeader("Content-Type"), "text/event-stream");
            const out = try e.arena.create(Out);
            out.* = .{
                .inner = &streaming.interface,
                .req = req,
                .limits = e.limits,
                .rest = if (event_stream) e.limits.stream else e.limits.handler,
                .interface = .{ .buffer = &out.buffer, .vtable = &.{ .drain = Out.drain, .flush = Out.flush } },
                .buffer = undefined,
            };
            allow(req, out.rest);
            e.out = out;
            e.sink = &out.interface;
        }
    };
    const w = e.sink orelse return;
    if (e.gzip) |g| try g.start(e);
    if (e.output.len != 0) {
        try (e.sink orelse w).writeAll(e.output);
        e.output = "";
    }
    if (e.gzip) |g| try g.flush();
    try w.flush();
}
pub fn stream(e: *Self, code: u10, mime: S, source: *Reader) Error!void {
    try e.header("Content-Type", mime);
    e.noContent(code);
    if (eq(e.method, "HEAD")) return;
    try e.flush();
    if (e.sink) |w| {
        _ = try source.streamRemaining(w);
    } else try e.write(source.allocRemaining(e.arena, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    });
}
/// Stream the original wire bytes again, including parts kept on disk.
pub fn reread(e: *Self, w: *Writer) Error!void {
    if (e.form != null and e.envelope.items.len != 0) return multipart.replay(e, w);
    try w.writeAll(try e.readBody());
}
/// Borrow the original buffer or cache one bounded read for subsequent binds.
pub fn readBody(e: *Self) Error!S {
    if ((e.length orelse 0) > e.limit) return error.TooLarge;
    if (e.body) |b| return if (b.len > e.limit) error.TooLarge else b;
    if (e.form != null and e.envelope.items.len != 0) {
        var out: Writer.Allocating = .init(e.arena);
        try multipart.replay(e, &out.writer);
        e.body = out.written();
        return out.written();
    }
    const r = e.input orelse return "";
    if (e.length) |len| {
        if (r.bufferedLen() == len) {
            const bytes = r.buffered();
            r.toss(len);
            e.body = bytes;
            return bytes;
        }
        // Grows with what arrives: the declared length is only what the client says.
        var list: std.ArrayList(u8) = .empty;
        var size = @min(len, piece);
        while (true) {
            try list.ensureTotalCapacityPrecise(e.arena, size);
            const part = list.unusedCapacitySlice()[0 .. size - list.items.len];
            if (try r.readSliceShort(part) != part.len) return error.ReadFailed;
            list.items.len = size;
            if (size == len) break;
            size = @min(len, size *| 2);
        }
        e.body = list.items;
        return list.items;
    }
    // One more than the limit, to tell a body at the limit from a longer one.
    const bytes = r.allocRemaining(e.arena, .limited(e.limit +| 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.TooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
    };
    if (bytes.len > e.limit) return error.TooLarge;
    e.body = bytes;
    return bytes;
}
pub const infer = binding.infer;
/// Go's BindBody into a map: always an object; a form value becomes a bool or a number when its text is exactly one.
pub fn bindBody(e: *Self) Error!Value {
    return .{ .object = try binding.object(e) };
}
/// Go's BindBody into `any`: a JSON body may be any value.
pub fn bindAny(e: *Self) Error!Value {
    return binding.any(e);
}
/// Go's BindBody into a struct. The caller sets the defaults. Strings borrow the request or its arena.
pub fn bindInto(e: *Self, dst: anytype) Error!void {
    try binding.into(e, dst);
}
pub fn findUploadedFiles(e: *Self, key: S) Error![]const multipart.File {
    if (!m.startsWith(u8, e.requestHeader("Content-Type"), "multipart/")) return error.MissingFile;
    _ = try binding.form(e);
    var files: std.ArrayList(multipart.File) = .empty;
    for (e.uploads.items) |file| {
        if (!eq(file.key, key)) continue;
        var result = file;
        const io = e.io orelse return error.Internal;
        var head: [@import("../filesystem/mimetype.zig").read_limit]u8 = undefined;
        const n = try file.readAt(io, 0, &head);
        result.name = @import("../filesystem/file.zig").normalizeName(e.arena, io, .{ .bytes = head[0..n] }, file.original_name) catch return error.Internal;
        try files.append(e.arena, result);
    }
    if (files.items.len == 0) return error.MissingFile;
    return files.items;
}
/// Closes the temporary files of the uploads; they have no name on disk any more.
pub fn deinit(e: *Self) void {
    if (e.temp) |temp| {
        for (e.uploads.items) |file| file.close(temp);
    }
}
/// Use dusty.Server(Adapter) with its route table empty. Dusty invokes
/// notFound for every method. Only this mux assigns routes and path values.
pub const Adapter = struct {
    mux: Router.Mux,
    tmp: ?std.Io.Dir = null,

    pub fn notFound(self: *Adapter, req: *dusty.Request, res: *dusty.Response) !void {
        try serve(self.mux, req, res, self.tmp);
    }
};

/// Install as the sole Dusty handler. All request slices expire on return.
pub fn serve(mux: Router.Mux, req: *dusty.Request, res: *dusty.Response, tmp: ?std.Io.Dir) !void {
    return serveWith(mux, req, res, tmp);
}

/// `handler` has `serve(e, after)`, as `Router.Mux` has.
pub fn serveWith(handler: anytype, req: *dusty.Request, res: *dusty.Response, tmp: ?std.Io.Dir) !void {
    return serveLimited(handler, req, res, tmp, .{});
}

/// `serveWith` with other deadlines than the usual ones.
pub fn serveLimited(handler: anytype, req: *dusty.Request, res: *dusty.Response, tmp: ?std.Io.Dir, limits: Limits) !void {
    const a = req.arena;
    // The server's own deadline was for the head.
    allow(req, limits.handler);
    var incoming: Pairs = try .initCapacity(a, req.headers.count());
    var headers = req.headers.iterator();
    while (headers.next()) |h| incoming.appendAssumeCapacity(.{ .key = h.key, .value = h.value });
    // Only the parts of a multipart body are looked for in the reader's buffer.
    const form_data = m.startsWith(u8, req.headers.get("Content-Type") orelse "", "multipart/form-data");
    var reader = try req.reader(&.{});
    var body: Body = .{
        .inner = &reader.interface,
        .req = req,
        .limits = limits,
        .interface = .{ .vtable = &.{ .stream = Body.stream }, .buffer = try a.alloc(u8, if (form_data) 16384 else 0), .seek = 0, .end = 0 },
    };
    var e: Self = .{
        .arena = a,
        .io = req.io,
        .request = req,
        .response = res,
        .input = &body.interface,
        .limits = limits,
        .incoming = incoming.items,
        .path = req.url[0 .. m.findScalar(u8, req.url, '?') orelse req.url.len],
        .method = req.method.name(),
        .query_string = req.query_string,
        // A body without a length is in chunks, or there is none. A decoded one has another length.
        .length = if (req.content_encoding != .identity) null else req.content_length orelse
            if (req.headers.get("Transfer-Encoding") == null) 0 else null,
        .tls = req.secure,
        .remote = try formatIP(a, req.remote_address),
        .temp = if (tmp) |dir| .{ .dir = dir, .io = req.io } else null,
    };
    defer e.deinit();
    try handler.serve(&e, null);
    if (e.streaming) |*writer| {
        if (e.out) |out| {
            try out.interface.flush();
            _ = out.pace.arm(req, limits);
        }
        return writer.end();
    }
    // A large answer goes out piece by piece, so that the client has to keep reading.
    if (e.output.len > piece and req.method != .head) return e.sendLarge(req, res);
    try e.commit(res);
    res.body = e.output;
    // Dusty writes it, and reads what is left of the request body, under this.
    allow(req, limits.step);
}
fn sendLarge(e: *Self, req: *dusty.Request, res: *dusty.Response) !void {
    try e.header("Content-Length", try e.arena.print("{d}", .{e.output.len}));
    try e.commit(res);
    var writer = try res.stream(&.{});
    var pace: Pace = .{};
    var left = e.output;
    while (left.len != 0) {
        const part = left[0..@min(left.len, piece)];
        const began = pace.arm(req, e.limits);
        writer.interface.writeAll(part) catch return writer.err orelse error.Unexpected;
        pace.done(req, began, part.len, e.limits.step);
        left = left[part.len..];
    }
    try writer.end();
}
/// Go's RemoteIP: IPv6 written out in full.
pub fn formatIP(a: A, address: std.Io.net.IpAddress) Error!S {
    switch (address) {
        .ip4 => |ip| return a.print("{d}.{d}.{d}.{d}", .{ ip.bytes[0], ip.bytes[1], ip.bytes[2], ip.bytes[3] }),
        .ip6 => |ip| {
            const out = try a.alloc(u8, 39);
            const hex = "0123456789abcdef";
            var n: usize = 0;
            for (ip.bytes, 0..) |b, i| {
                if (i != 0 and i % 2 == 0) {
                    out[n] = ':';
                    n += 1;
                }
                out[n..][0..2].* = .{ hex[b >> 4], hex[b & 15] };
                n += 2;
            }
            return out;
        },
    }
}

test "EventBindBody and UnmarshalRequestData preserve repeats, types and payload precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var e: Self = .{
        .arena = arena.allocator(),
        .query_string = "q=a+b&q=c%2Bd",
        .incoming = &.{.{ .key = "Content-Type", .value = "application/x-www-form-urlencoded;charset=abc" }},
        .method = "POST",
        .body = "a=1&b=-456&c=test&mixed=true&mixed=123&mixed=test&n=01&@jsonPayload=%7B%22a%22%3A123%7D",
    };
    for (0..2) |_| {
        const obj = (try e.bindBody()).object;
        try std.testing.expect((obj.get("a") orelse return error.Missing).integer == 123);
        try std.testing.expect((obj.get("b") orelse return error.Missing).float == -456);
        try std.testing.expectEqualStrings("01", (obj.get("n") orelse return error.Missing).string);
        const mixed = (obj.get("mixed") orelse return error.Missing).array;
        try std.testing.expect(mixed[0].bool and mixed[1].float == 123 and eq(mixed[2].string, "test"));
        const q = (obj.get("q") orelse return error.Missing).array;
        try std.testing.expect(eq(q[0].string, "a b") and eq(q[1].string, "c+d"));
    }
}
test "EventBindBody multipart, FindUploadedFiles and reread" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var source: Reader = .fixed("--x\r\nContent-Disposition: form-data; name=\"@jsonPayload\"\r\n\r\n{\"a\":123}\r\n--x\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\n-456\r\n--x\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\ntest\r\n--x--\r\n");
    var e: Self = .{ .arena = arena.allocator(), .io = std.testing.io, .input = &source, .incoming = &.{.{ .key = "Content-Type", .value = "multipart/form-data; boundary=x" }} };
    defer e.deinit();
    for (0..2) |_| {
        const v = try e.bindBody();
        try std.testing.expect((v.get("a") orelse return error.Missing).integer == 123);
        try std.testing.expect((v.get("b") orelse return error.Missing).float == -456);
        try std.testing.expectEqualStrings("test", (try e.findUploadedFiles("f"))[0].memory);
    }
}
test "Event JSON fields, status, written, cookies and store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var e: Self = .{ .arena = arena.allocator(), .query_string = "fields=a", .tls = true };
    try std.testing.expect(e.isTLS() and !e.written() and e.status() == 0);
    try e.set("a", .{ .integer = 123 });
    try e.set("b", .{ .bool = true });
    try e.setCookie("test", "123", "Path=/");
    try e.json(200, .{ .object = e.values });
    try std.testing.expectEqualStrings("{\"a\":123}", e.output);
    try std.testing.expectEqualStrings("test=123; Path=/", e.responseHeader("Set-Cookie"));
    try std.testing.expect(e.written() and e.status() == 200);
    try std.testing.expectError(error.InvalidRedirect, e.redirect(400, "/"));
}
test "Event response helpers preserve explicit content types except stream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (0..5) |i| {
        var e: Self = .{ .arena = arena.allocator() };
        try e.header("Content-Type", "custom");
        var r: Reader = .fixed("test");
        switch (i) {
            0 => try e.string(234, "test"),
            1 => try e.html(234, "test"),
            2 => try e.blob(234, "binary", "test"),
            3 => try e.xml(234, "test"),
            else => try e.stream(234, "binary", &r),
        }
        try std.testing.expectEqualStrings(if (i == 4) "binary" else "custom", e.responseHeader("Content-Type"));
        try std.testing.expect(e.code == 234);
        try std.testing.expectEqualStrings(if (i == 3) "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<string>test</string>" else "test", e.output);
    }
}

test "EventBindBody content types, empty, unsupported and reread" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body_json = "{\"a\":123,\"b\":-456,\"c\":\"test\"}";
    const body_xml = "<?xml version=\"1.0\" encoding=\"UTF-8\" ?>\n<root>\n<a>123</a><b>-456</b><c>test</c></root>";
    const form_body = "a=123&b=-456&c=test";
    for ([_]struct { S, S }{
        .{ "", body_json },                                              .{ "application/rtf", body_json },
        .{ "application/json;charset=emptybody", "" },                   .{ "application/json", body_json },
        .{ "application/json;charset=abc", body_json },                  .{ "text/xml", body_xml },
        .{ "text/xml;charset=abc", body_xml },                           .{ "application/xml", body_xml },
        .{ "application/xml;charset=abc", body_xml },                    .{ "application/x-www-form-urlencoded", form_body },
        .{ "application/x-www-form-urlencoded;charset=abc", form_body }, .{ "application/json", body_json ++ ",something" },
    }, 0..) |tc, i| {
        var e: Self = .{ .arena = arena.allocator(), .method = "POST", .body = tc[1], .incoming = &.{.{ .key = "Content-Type", .value = tc[0] }} };
        for (0..2) |_| {
            var dst: struct { a: i64 = 0, b: i64 = 0, c: S = "" } = .{};
            if (i < 2) {
                try std.testing.expectError(error.UnsupportedContentType, e.bindInto(&dst));
            } else try e.bindInto(&dst);
            if (i <= 2) {
                try std.testing.expect(dst.a == 0 and dst.b == 0 and dst.c.len == 0);
            } else try std.testing.expect(dst.a == 123 and dst.b == -456 and eq(dst.c, "test"));
        }
    }
}

test "EventJSON, JSONPickError and JSONIgnoredError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try codec.parse(a, "{\"a\":123,\"b\":true,\"c\":\"test\",\"d\":\"\xc3\",\"e\":{\"a\":1,\"a\":2}}", .{});
    for ([_]u10{ 200, 200, 400 }, 0..) |code, i| {
        var e: Self = .{ .arena = a, .query_string = "fields=a,c" };
        if (i != 0) try e.header("Content-Type", "application/test");
        try e.json(code, v);
        try std.testing.expectEqualStrings(if (i == 0) "application/json" else "application/test", e.responseHeader("Content-Type"));
        try std.testing.expectEqualStrings(if (code == 200) "{\"a\":123,\"c\":\"test\"}" else "{\"a\":123,\"b\":true,\"c\":\"test\",\"d\":\"�\",\"e\":{\"a\":2}}", e.output);
    }
    var invalid: Self = .{ .arena = a, .query_string = "fields=a:excerpt(-1)" };
    try std.testing.expectError(error.BadRequest, invalid.json(200, v));
    const Broken = struct {
        fn factory(_: A, _: []const S) anyerror!picker.Modifier {
            return .{ .apply = apply };
        }
        fn apply(_: ?*anyopaque, _: A, _: Value) anyerror!Value {
            return error.InvalidModifierData;
        }
    };
    var ignored: Self = .{ .arena = a, .query_string = "fields=a:broken_ignore" };
    try ignored.modifiers.put(a, "broken_ignore", Broken.factory);
    try ignored.json(200, try codec.parse(a, "{\"a\":\"test\"}", .strict));
    try std.testing.expectEqualStrings("{\"a\":\"test\"}", ignored.output);
}

test "EventRemoteIP, SetAllGetAll, SetCookie, Flush, Redirect and NoContent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e: Self = .{ .arena = a };
    try std.testing.expectEqualStrings("invalid IP", e.remoteIP());
    for ([_]S{ "[::2]:80", "[0000:0000:0000:0000:0000:0000:0000:0002]:80" }) |addr| {
        e.remote = try formatIP(a, try std.Io.net.IpAddress.parseLiteral(addr));
        try std.testing.expectEqualStrings("0000:0000:0000:0000:0000:0000:0000:0002", e.remoteIP());
    }
    e.remote = try formatIP(a, try std.Io.net.IpAddress.parseLiteral("1.2.3.4:8090"));
    try std.testing.expectEqualStrings("1.2.3.4", e.remoteIP());
    try e.setAll((try codec.parse(a, "{\"a\":123,\"b\":456}", .strict)).object);
    const all = try e.getAll();
    try std.testing.expect((all.get("a") orelse return error.Missing).integer == 123);
    try std.testing.expect((all.get("b") orelse return error.Missing).integer == 456);
    try e.setCookie("test", "a", "");
    try std.testing.expectEqualStrings("test=a", e.responseHeader("set-cookie"));
    try e.header("Location", "test");
    try e.redirect(302, "/other");
    try std.testing.expectEqualStrings("/other", e.responseHeader("location"));
    try e.flush();
    e.noContent(204);
    try std.testing.expect(e.code == 302 and e.output.len == 0);
}

test "FindUploadedFilesMissing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var e: Self = .{ .arena = arena.allocator(), .body = "--x--\r\n", .incoming = &.{.{ .key = "Content-Type", .value = "multipart/form-data; boundary=x" }} };
    try std.testing.expectError(error.MissingFile, e.findUploadedFiles("test"));
}

test "UnmarshalRequestData inference and typed fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{ "", "a", "b", "c", "0.0", "-0.0", "000.1", "000001", "-000001", "1.6E-35", "-1.6E-35", "10e100", "1_000_000", "1.000.000", " 123 ", "0b1", "0xFF", "1234A", "Infinity", "-Infinity", "undefined", "null" }) |s| {
        try std.testing.expectEqualStrings(s, (try infer(a, s)).string);
    }
    for ([_]S{ "1", "2", "3", "2.1", "-3.4", "0", "-0", "0.0001" }) |s| try std.testing.expect((try infer(a, s)) == .float);
    var e: Self = .{ .arena = a, .method = "POST", .body = "int8Tag=-1&int8Tag=2&list=4&list=5&list=&nested.flag=true&value=0001", .incoming = &.{.{ .key = "Content-Type", .value = "application/x-www-form-urlencoded" }} };
    var dst: struct {
        number: i8 = 0,
        list: []const i8 = &.{},
        nested: struct { flag: bool = false } = .{},
        value: S = "",
        pub const form_names = .{ .number = "int8Tag" };
    } = .{};
    try e.bindInto(&dst);
    try std.testing.expect(dst.number == -1 and dst.nested.flag and eq(dst.value, "0001"));
    try std.testing.expect(m.eql(i8, dst.list, &.{ 4, 5, 0 }));
}

test "EventError and all status helpers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fields: @import("../validation/validation.zig").Errors = .{};
    try fields.field(a, "a", ApiError.invalid);
    try fields.field(a, "b", ApiError.invalid);
    const raw: ApiError.Raw = .{ .fields = fields };
    var e: Self = .{ .arena = a };
    try e.handleError(e.apiError(123, "message_test", raw));
    try std.testing.expectEqualStrings("{\"data\":{\"a\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"},\"b\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"}},\"message\":\"Message_test.\",\"status\":123}", e.output);
    e = .{ .arena = a };
    try e.handleError(e.badRequestError("message_test", raw));
    try std.testing.expectEqualStrings("{\"data\":{\"a\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"},\"b\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"}},\"message\":\"Message_test.\",\"status\":400}", e.output);
    e = .{ .arena = a };
    try e.handleError(e.notFoundError("message_test", raw));
    try std.testing.expectEqualStrings("{\"data\":{\"a\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"},\"b\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"}},\"message\":\"Message_test.\",\"status\":404}", e.output);
    e = .{ .arena = a };
    try e.handleError(e.forbiddenError("message_test", raw));
    try std.testing.expectEqualStrings("{\"data\":{\"a\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"},\"b\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"}},\"message\":\"Message_test.\",\"status\":403}", e.output);
    e = .{ .arena = a };
    try e.handleError(e.unauthorizedError("message_test", raw));
    try std.testing.expectEqualStrings("{\"data\":{\"a\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"},\"b\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"}},\"message\":\"Message_test.\",\"status\":401}", e.output);
    e = .{ .arena = a };
    try e.handleError(e.tooManyRequestsError("message_test", raw));
    try std.testing.expectEqualStrings("{\"data\":{\"a\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"},\"b\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"}},\"message\":\"Message_test.\",\"status\":429}", e.output);
    e = .{ .arena = a };
    try e.handleError(e.internalServerError("message_test", raw));
    try std.testing.expectEqualStrings("{\"data\":{\"a\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"},\"b\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"}},\"message\":\"Message_test.\",\"status\":500}", e.output);
}

test "a header can not carry a second line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var e: Self = .{ .arena = arena.allocator() };
    try e.redirect(302, "/a\r\nSet-Cookie: x=1");
    try std.testing.expectEqualStrings("/a  Set-Cookie: x=1", e.responseHeader("Location"));
    try std.testing.expectError(error.BadRequest, e.header("Bad Name", "x"));
}
