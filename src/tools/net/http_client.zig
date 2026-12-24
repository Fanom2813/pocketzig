// Partial port of: net/http/client.go, net/http/transfer.go (missing: proxies from the environment, HTTP/2, non-ASCII host names, a cookie jar)
//! The one HTTP client of the program: HTTP/1.1 over `conn.zig`, redirects and gzip as Go's
//! default client does them, and a bounded pool of idle connections. It needs the zio runtime.
//!
//! Dusty's client is not used: it takes a request body only as a slice (S3 uploads are streams),
//! has one time limit and none for connecting, and none for reading a streamed body.
const std = @import("std");
const conn_module = @import("conn.zig");
const api = @import("client.zig");
const Conn = conn_module.Conn;
const Limit = conn_module.Limit;
const Trust = conn_module.Trust;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const Header = std.http.Header;

/// The most a response head, or the trailers of a chunked body, may be.
const max_head = 64 * 1024;
/// What is read of an unused body to keep its connection.
const max_drain = 4 * 1024;

pub const Body = union(enum) {
    none,
    bytes: Bytes,
    /// Read once, so such a request is never repeated. Without a length it is sent in chunks.
    stream: struct { reader: *Reader, length: ?u64 = null },
};

pub const Request = struct {
    method: Bytes = "GET",
    url: Bytes,
    /// "Host", "Content-Length" and "Transfer-Encoding" are written by the client, whatever is here.
    headers: []const Header = &.{},
    body: Body = .none,
    /// From the call to the end of the body, redirects included. Null for none.
    timeout: ?Io.Duration = .fromSeconds(120),
    max_redirects: u8 = 10,
};

pub const Config = struct {
    /// Resolving, connecting and the handshake.
    connect_timeout: ?Io.Duration = .fromSeconds(30),
    /// The longest wait in one read or write.
    stall_timeout: ?Io.Duration = .fromSeconds(60),
    max_idle: usize = 32,
    max_idle_per_host: usize = 8,
    idle_timeout: Io.Duration = .fromSeconds(90),
    user_agent: Bytes = "Go-http-client/1.1",
    /// Which addresses may be connected to, redirects included. `address.isPublic` for a URL that a stranger
    /// chose; null for any.
    allow: ?Conn.Allow = null,
};

/// Where a request goes. All strings are in the arena.
const Target = struct {
    secure: bool,
    /// Without brackets.
    host: Bytes,
    port: u16,
    /// Path and query as they go into the request line.
    path: Bytes,
    /// "user:password" of the URL.
    userinfo: ?Bytes,

    fn url(t: Target, arena: Allocator) !Bytes {
        const ip6 = std.mem.findScalar(u8, t.host, ':') != null;
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "{s}://{s}{s}{s}", .{ if (t.secure) "https" else "http", if (ip6) "[" else "", t.host, if (ip6) "]" else "" });
        if (t.port != @as(u16, if (t.secure) 443 else 80)) try out.print(arena, ":{d}", .{t.port});
        try out.appendSlice(arena, t.path);
        return out.items;
    }
};

/// Encodes what may not stand in a request line. Control characters are refused, as by Go.
fn escapePath(arena: Allocator, out: *std.ArrayList(u8), text: Bytes) !void {
    for (text) |c| {
        if (c < 0x20 or c == 0x7f) return error.InvalidUrl;
        if (c == ' ' or c >= 0x80 or c == '"' or c == '<' or c == '>') try out.print(arena, "%{X:0>2}", .{c}) else try out.append(arena, c);
    }
}

fn parseTarget(arena: Allocator, text: Bytes) !Target {
    const at = std.mem.find(u8, text, "://") orelse return error.UnsupportedScheme;
    const secure = if (std.ascii.eqlIgnoreCase(text[0..at], "https")) true else if (std.ascii.eqlIgnoreCase(text[0..at], "http")) false else return error.UnsupportedScheme;
    var rest = text[at + 3 ..];
    rest = rest[0 .. std.mem.findScalar(u8, rest, '#') orelse rest.len];
    const slash = std.mem.findAny(u8, rest, "/?") orelse rest.len;
    var authority = rest[0..slash];
    var userinfo: ?Bytes = null;
    if (std.mem.findScalarLast(u8, authority, '@')) |i| {
        const raw = try arena.dupe(u8, authority[0..i]);
        userinfo = std.Uri.percentDecodeInPlace(raw);
        authority = authority[i + 1 ..];
    }
    var host = authority;
    var port_text: Bytes = "";
    if (authority.len > 0 and authority[0] == '[') {
        const end = std.mem.findScalar(u8, authority, ']') orelse return error.InvalidUrl;
        host = authority[1..end];
        const after = authority[end + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.InvalidUrl;
            port_text = after[1..];
        }
        if (std.mem.findScalar(u8, host, ':') == null) return error.InvalidUrl;
    } else if (std.mem.findScalar(u8, authority, ':')) |i| {
        host = authority[0..i];
        port_text = authority[i + 1 ..];
    }
    if (!conn_module.validHost(host)) return error.InvalidUrl;
    var port: u16 = if (secure) 443 else 80;
    if (port_text.len > 0) {
        for (port_text) |c| if (!std.ascii.isDigit(c)) return error.InvalidUrl;
        port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidUrl;
    }
    var path: std.ArrayList(u8) = .empty;
    if (slash == rest.len or rest[slash] == '?') try path.append(arena, '/');
    try escapePath(arena, &path, rest[slash..]);
    return .{ .secure = secure, .host = try arena.dupe(u8, host), .port = port, .path = path.items, .userinfo = userinfo };
}

/// RFC 3986: `reference` seen from `base`.
fn resolve(arena: Allocator, base: Target, reference: Bytes) !Target {
    const colon = std.mem.findAny(u8, reference, ":/?#");
    if (colon != null and reference[colon.?] == ':') return parseTarget(arena, reference);
    if (std.mem.startsWith(u8, reference, "//")) {
        return parseTarget(arena, try std.mem.concat(arena, u8, &.{ if (base.secure) "https:" else "http:", reference }));
    }
    const ref = reference[0 .. std.mem.findScalar(u8, reference, '#') orelse reference.len];
    var next = base;
    next.userinfo = base.userinfo;
    if (ref.len == 0) return next;
    const base_path = base.path[0 .. std.mem.findScalar(u8, base.path, '?') orelse base.path.len];
    const query = std.mem.findScalar(u8, ref, '?') orelse ref.len;
    var merged: std.ArrayList(u8) = .empty;
    if (query == 0) {
        try merged.appendSlice(arena, base_path);
    } else if (ref[0] != '/') {
        // A path of a target starts with "/".
        try merged.appendSlice(arena, base_path[0 .. std.mem.findScalarLast(u8, base_path, '/').? + 1]);
    }
    try merged.appendSlice(arena, ref[0..query]);

    // Dot segments.
    var segments: std.ArrayList(Bytes) = .empty;
    var parts = std.mem.splitScalar(u8, merged.items, '/');
    _ = parts.next();
    while (parts.next()) |part| {
        const dot = std.mem.eql(u8, part, ".");
        const dots = std.mem.eql(u8, part, "..");
        if (dots) _ = segments.pop();
        if (!dot and !dots) {
            try segments.append(arena, part);
        } else if (parts.peek() == null) try segments.append(arena, "");
    }
    var path: std.ArrayList(u8) = .empty;
    for (segments.items) |segment| {
        try path.append(arena, '/');
        try escapePath(arena, &path, segment);
    }
    if (path.items.len == 0) try path.append(arena, '/');
    try escapePath(arena, &path, ref[query..]);
    next.path = path.items;
    return next;
}

fn isToken(text: Bytes) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    }
    return true;
}

fn isAny(name: Bytes, list: []const Bytes) bool {
    for (list) |item| if (std.ascii.eqlIgnoreCase(name, item)) return true;
    return false;
}

fn findHeader(headers: []const Header, name: Bytes) ?Bytes {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

/// Go's `http.Cookie` as read from "Set-Cookie".
pub const Cookie = struct {
    name: Bytes,
    value: Bytes,
    quoted: bool = false,
    path: Bytes = "",
    domain: Bytes = "",
    /// As written; the date is not parsed here.
    expires: Bytes = "",
    /// 0: not given; -1: "delete now".
    max_age: i64 = 0,
    secure: bool = false,
    http_only: bool = false,
    partitioned: bool = false,
    same_site: enum { unset, default, lax, strict, none } = .unset,
    raw: Bytes = "",

    fn parse(line: Bytes) ?Cookie {
        var parts = std.mem.splitScalar(u8, line, ';');
        const pair = std.mem.trim(u8, parts.first(), " \t");
        const equals = std.mem.findScalar(u8, pair, '=') orelse return null;
        var cookie: Cookie = .{ .name = std.mem.trim(u8, pair[0..equals], " \t"), .value = pair[equals + 1 ..], .raw = line };
        if (!isToken(cookie.name)) return null;
        if (cookie.value.len > 1 and cookie.value[0] == '"' and cookie.value[cookie.value.len - 1] == '"') {
            cookie.value = cookie.value[1 .. cookie.value.len - 1];
            cookie.quoted = true;
        }
        for (cookie.value) |c| {
            if (c < 0x20 or c >= 0x7f or c == '"' or c == ';' or c == '\\') return null;
        }
        while (parts.next()) |part| {
            const attribute = std.mem.trim(u8, part, " \t");
            const at = std.mem.findScalar(u8, attribute, '=') orelse attribute.len;
            const key = attribute[0..at];
            const value = attribute[@min(at + 1, attribute.len)..];
            if (std.ascii.eqlIgnoreCase(key, "path")) {
                cookie.path = value;
            } else if (std.ascii.eqlIgnoreCase(key, "domain")) {
                cookie.domain = value;
            } else if (std.ascii.eqlIgnoreCase(key, "expires")) {
                cookie.expires = value;
            } else if (std.ascii.eqlIgnoreCase(key, "max-age")) {
                const seconds = std.fmt.parseInt(i64, value, 10) catch continue;
                if (seconds != 0 and value[0] == '0') continue;
                cookie.max_age = if (seconds <= 0) -1 else seconds;
            } else if (std.ascii.eqlIgnoreCase(key, "secure")) {
                cookie.secure = true;
            } else if (std.ascii.eqlIgnoreCase(key, "httponly")) {
                cookie.http_only = true;
            } else if (std.ascii.eqlIgnoreCase(key, "partitioned")) {
                cookie.partitioned = true;
            } else if (std.ascii.eqlIgnoreCase(key, "samesite")) {
                cookie.same_site = if (std.ascii.eqlIgnoreCase(value, "lax")) .lax else if (std.ascii.eqlIgnoreCase(value, "strict")) .strict else if (std.ascii.eqlIgnoreCase(value, "none")) .none else .default;
            }
        }
        return cookie;
    }
};

const Framing = union(enum) {
    done,
    length: u64,
    chunk_size,
    chunk: u64,
    close,
};

const Head = struct {
    status: u16,
    headers: []const Header,
    framing: Framing,
    keep_alive: bool,
    gzip: bool,
};

/// One line without its end, from a reader whose buffer bounds it. `budget` bounds many of them.
fn takeLine(reader: *Reader, budget: *usize) !Bytes {
    const line = reader.takeDelimiterInclusive('\n') catch |err| return switch (err) {
        error.StreamTooLong => error.HeadersTooLarge,
        else => |e| e,
    };
    if (line.len > budget.*) return error.HeadersTooLarge;
    budget.* -= line.len;
    return std.mem.trimEnd(u8, line[0 .. line.len - 1], "\r");
}

fn readHead(arena: Allocator, reader: *Reader, method: Bytes, got_bytes: *bool) !Head {
    var budget: usize = max_head;
    var interim: usize = 0;
    while (true) {
        const first = takeLine(reader, &budget) catch |err| {
            if (reader.bufferedLen() > 0) got_bytes.* = true;
            return err;
        };
        got_bytes.* = true;
        if (first.len < 12 or !std.mem.startsWith(u8, first, "HTTP/1.") or first[8] != ' ') return error.InvalidResponse;
        const http11 = first[7] == '1';
        var status: u16 = 0;
        for (first[9..12]) |c| {
            if (!std.ascii.isDigit(c)) return error.InvalidResponse;
            status = status * 10 + (c - '0');
        }
        var headers: std.ArrayList(Header) = .empty;
        var length: ?u64 = null;
        var chunked = false;
        var gzip = false;
        var close = false;
        var keep = false;
        while (true) {
            const line = try takeLine(reader, &budget);
            if (line.len == 0) break;
            const colon = std.mem.findScalar(u8, line, ':') orelse return error.InvalidResponse;
            // A space before the colon and folded lines are refused.
            if (!isToken(line[0..colon])) return error.InvalidResponse;
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.mem.findAny(u8, value, "\r\x00") != null) return error.InvalidResponse;
            const header: Header = .{ .name = try arena.dupe(u8, line[0..colon]), .value = try arena.dupe(u8, value) };
            if (std.ascii.eqlIgnoreCase(header.name, "content-length")) {
                for (value) |c| if (!std.ascii.isDigit(c)) return error.InvalidResponse;
                const number = std.fmt.parseInt(u64, value, 10) catch return error.InvalidResponse;
                if (length != null and length != number) return error.InvalidResponse;
                if (length != null) continue;
                length = number;
            } else if (std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) {
                if (chunked or !std.ascii.eqlIgnoreCase(value, "chunked")) return error.UnsupportedTransferEncoding;
                chunked = true;
                continue;
            } else if (std.ascii.eqlIgnoreCase(header.name, "connection")) {
                var tokens = std.mem.splitScalar(u8, value, ',');
                while (tokens.next()) |token| {
                    const t = std.mem.trim(u8, token, " \t");
                    if (std.ascii.eqlIgnoreCase(t, "close")) close = true;
                    if (std.ascii.eqlIgnoreCase(t, "keep-alive")) keep = true;
                }
            } else if (std.ascii.eqlIgnoreCase(header.name, "content-encoding")) {
                gzip = std.ascii.eqlIgnoreCase(value, "gzip");
            }
            try headers.append(arena, header);
        }
        if (status >= 100 and status < 200) {
            // 101 would leave HTTP.
            if (status == 101 or interim == 5) return error.InvalidResponse;
            interim += 1;
            continue;
        }
        const bodyless = std.mem.eql(u8, method, "HEAD") or status == 204 or status == 304;
        var framing: Framing = if (bodyless) .done else if (chunked) .chunk_size else if (length) |n| (if (n == 0) .done else .{ .length = n }) else .close;
        // Two ways to say where the body ends: the connection is not used again.
        const keep_alive = !close and (http11 or keep) and framing != .close and !(chunked and length != null);
        if (framing == .close and status < 200) framing = .done;
        return .{ .status = status, .headers = headers.items, .framing = framing, .keep_alive = keep_alive, .gzip = gzip };
    }
}

/// A response. Everything is in the arena given to `send`; `close` it exactly once.
pub const Response = struct {
    client: *Client,
    status: u16,
    /// Without "Transfer-Encoding", and for a body that was decompressed without the two that describe it.
    headers: []const Header,
    /// The last one, after redirects.
    url: Bytes,
    /// The body, decompressed when the client asked for gzip. After `error.ReadFailed`, `readError` says why.
    body: *Reader,

    conn: ?*Conn,
    target: Target,
    keep_alive: bool,
    framing: Framing,
    deadline: Io.Timeout,
    err: ?anyerror = null,
    raw: Reader,
    gzip: ?*std.compress.flate.Decompress = null,

    pub fn header(r: *const Response, name: Bytes) ?Bytes {
        return findHeader(r.headers, name);
    }

    pub fn cookies(r: *const Response, arena: Allocator) ![]const Cookie {
        var out: std.ArrayList(Cookie) = .empty;
        for (r.headers) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "set-cookie")) continue;
            if (Cookie.parse(h.value)) |cookie| try out.append(arena, cookie);
        }
        return out.items;
    }

    pub fn readError(r: *const Response) anyerror {
        if (r.err) |err| return err;
        if (r.gzip) |gzip| return gzip.err orelse error.ReadFailed;
        return error.ReadFailed;
    }

    /// The whole body, at most `max` bytes.
    pub fn readAll(r: *Response, arena: Allocator, max: usize) ![]u8 {
        const out = r.body.allocRemaining(arena, .limited(max +| 1)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => error.BodyTooLarge,
            error.ReadFailed => r.readError(),
        };
        if (out.len > max) return error.BodyTooLarge;
        return out;
    }

    pub fn close(r: *Response) void {
        const conn = r.conn orelse return;
        r.conn = null;
        // A short rest, such as the end of a chunked body, is read so that the connection can serve again.
        if (r.framing != .done and r.keep_alive and r.err == null) {
            var limit: Limit = .{};
            limit.arm(conn_module.after(conn.io, .fromMilliseconds(100)));
            _ = r.raw.discardShort(max_drain) catch {
                // A cancel by someone else is kept for the caller.
                if (!limit.fired() and r.err != null and r.err.? == error.Canceled) conn.io.recancel();
            };
            limit.clear();
        }
        if (r.framing == .done and r.keep_alive and r.err == null) {
            r.client.release(conn, r.target);
        } else conn.destroy();
    }

    fn fail(r: *Response, err: anyerror) Reader.StreamError {
        r.err = err;
        return error.ReadFailed;
    }

    fn streamRaw(raw: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        // `raw` is only ever this field.
        const r: *Response = @alignCast(@fieldParentPtr("raw", raw));
        if (r.framing == .done) return error.EndOfStream;
        const conn = r.conn orelse return r.fail(error.ResponseClosed);
        if (r.err != null) return error.ReadFailed;
        var timer: Limit = .{};
        timer.arm(conn_module.earlier(r.deadline, conn_module.after(conn.io, r.client.config.stall_timeout)));
        defer timer.clear();
        return r.decode(conn, w, limit) catch |err| switch (err) {
            error.EndOfStream => if (r.framing == .done) error.EndOfStream else r.fail(error.TruncatedBody),
            error.WriteFailed => error.WriteFailed,
            else => |e| r.fail(if (timer.fired()) error.Timeout else if (e == error.ReadFailed) conn.readError() else e),
        };
    }

    fn decode(r: *Response, conn: *Conn, w: *Writer, limit: std.Io.Limit) !usize {
        const in = conn.reader;
        while (true) switch (r.framing) {
            .done => return error.EndOfStream,
            .length => |left| {
                const n = try in.stream(w, limit.min(.limited64(left)));
                r.framing = if (n == left) .done else .{ .length = left - n };
                return n;
            },
            .chunk_size => {
                var budget: usize = max_head;
                const line = try takeLine(in, &budget);
                const digits = std.mem.trim(u8, line[0 .. std.mem.findScalar(u8, line, ';') orelse line.len], " \t");
                if (digits.len == 0 or digits.len > 16) return error.InvalidChunk;
                for (digits) |c| if (!std.ascii.isHex(c)) return error.InvalidChunk;
                const size = std.fmt.parseInt(u64, digits, 16) catch return error.InvalidChunk;
                if (size > 0) {
                    r.framing = .{ .chunk = size };
                    continue;
                }
                while ((try takeLine(in, &budget)).len > 0) {}
                r.framing = .done;
            },
            .chunk => |left| {
                if (left == 0) {
                    var budget: usize = 2;
                    if ((takeLine(in, &budget) catch |err| return if (err == error.HeadersTooLarge) error.InvalidChunk else err).len != 0) return error.InvalidChunk;
                    r.framing = .chunk_size;
                    continue;
                }
                const n = try in.stream(w, limit.min(.limited64(left)));
                r.framing = .{ .chunk = left - n };
                return n;
            },
            .close => {
                return in.stream(w, limit) catch |err| {
                    if (err == error.EndOfStream) r.framing = .done;
                    return err;
                };
            },
        };
    }
};

const Idle = struct { conn: *Conn, since: Io.Timestamp };

fn serves(conn: *const Conn, target: Target) bool {
    return conn.port == target.port and (conn.session != null) == target.secure and std.ascii.eqlIgnoreCase(conn.host, target.host);
}

/// One for the program; its methods can be called from several tasks at once.
pub const Client = struct {
    gpa: Allocator,
    io: Io,
    config: Config,
    /// The roots that are trusted. Null loads those of the system at the first HTTPS request.
    trust: ?*const Trust = null,
    system: ?Trust = null,
    mutex: Io.Mutex = .init,
    idle: std.ArrayList(Idle) = .empty,
    /// Connections made, for the tests and the metrics.
    dialed: std.atomic.Value(usize) = .init(0),

    pub fn init(gpa: Allocator, io: Io, config: Config) Client {
        return .{ .gpa = gpa, .io = io, .config = config };
    }

    /// When no request is running any more.
    pub fn deinit(c: *Client) void {
        for (c.idle.items) |idle| idle.conn.destroy();
        c.idle.deinit(c.gpa);
        if (c.system) |*trust| trust.deinit();
    }

    fn roots(c: *Client) !*const Trust {
        if (c.trust) |trust| return trust;
        try c.mutex.lock(c.io);
        defer c.mutex.unlock(c.io);
        if (c.system == null) c.system = try conn_module.systemTrust(c.gpa, c.io);
        return &c.system.?;
    }

    /// The newest idle connection to the target, after dropping the expired ones.
    fn acquire(c: *Client, target: Target) ?*Conn {
        const now = Io.Timestamp.now(c.io, .awake);
        while (true) {
            var found: ?Idle = null;
            var expired: ?Idle = null;
            {
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                var i = c.idle.items.len;
                while (i > 0) {
                    i -= 1;
                    const idle = c.idle.items[i];
                    if (idle.since.durationTo(now).nanoseconds >= c.config.idle_timeout.nanoseconds) {
                        expired = c.idle.orderedRemove(i);
                        break;
                    }
                    if (serves(idle.conn, target)) {
                        found = c.idle.orderedRemove(i);
                        break;
                    }
                }
            }
            if (expired) |idle| {
                idle.conn.destroy();
                continue;
            }
            return if (found) |idle| idle.conn else null;
        }
    }

    /// Never allocates: `dial` has made the room.
    fn release(c: *Client, conn: *Conn, target: Target) void {
        var evicted: ?*Conn = null;
        {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            var same: usize = 0;
            for (c.idle.items) |idle| {
                if (serves(idle.conn, target)) same += 1;
            }
            if (same >= c.config.max_idle_per_host or c.config.max_idle == 0) {
                evicted = conn;
            } else {
                if (c.idle.items.len >= c.config.max_idle) evicted = c.idle.orderedRemove(0).conn;
                c.idle.appendAssumeCapacity(.{ .conn = conn, .since = .now(c.io, .awake) });
            }
        }
        if (evicted) |old| old.destroy();
    }

    fn reserve(c: *Client) !void {
        try c.mutex.lock(c.io);
        defer c.mutex.unlock(c.io);
        try c.idle.ensureTotalCapacityPrecise(c.gpa, c.config.max_idle);
    }

    fn dial(c: *Client, target: Target, deadline: Io.Timeout) !*Conn {
        try c.reserve();
        const trust: ?*const Trust = if (target.secure) try c.roots() else null;
        var limit: Limit = .{};
        limit.arm(conn_module.earlier(deadline, conn_module.after(c.io, c.config.connect_timeout)));
        defer limit.clear();
        const conn = Conn.dial(c.gpa, c.io, target.host, target.port, c.config.allow) catch |err| return if (limit.fired()) error.Timeout else err;
        errdefer conn.destroy();
        if (trust) |t| conn.startTls(t, target.host) catch |err| return if (limit.fired()) error.Timeout else err;
        _ = c.dialed.fetchAdd(1, .monotonic);
        return conn;
    }

    /// Sends the request and reads the head of the answer, following redirects. The body is read
    /// from the response, which must be closed. `arena` must outlive it.
    pub fn send(c: *Client, arena: Allocator, request: Request) !*Response {
        if (!isToken(request.method)) return error.InvalidMethod;
        for (request.headers) |h| {
            if (!isToken(h.name) or std.mem.findAny(u8, h.value, "\r\n\x00") != null) return error.InvalidHeader;
        }
        const deadline = conn_module.after(c.io, request.timeout);
        const first = try parseTarget(arena, request.url);
        var target = first;
        var method = request.method;
        var body = request.body;
        var referer: ?Bytes = null;
        var strip_secrets = false;
        var strip_body_headers = false;
        var redirects: usize = 0;
        while (true) {
            const r = try c.roundTrip(arena, .{ .request = request, .method = method, .body = body, .target = target, .referer = referer, .strip_secrets = strip_secrets, .strip_body_headers = strip_body_headers }, deadline);
            const status = r.status;
            const location = r.header("location") orelse "";
            const moved = status == 301 or status == 302 or status == 303;
            const kept = status == 307 or status == 308;
            // A stream is gone once sent, so such a request is not repeated: the caller gets the answer.
            if (!(moved or kept) or location.len == 0 or request.max_redirects == 0 or (kept and body == .stream)) return r;
            errdefer r.close();
            if (redirects >= request.max_redirects) return error.TooManyRedirects;
            redirects += 1;
            const next = try resolve(arena, target, location);
            if (moved) {
                if (!std.mem.eql(u8, method, "GET") and !std.mem.eql(u8, method, "HEAD")) method = "GET";
                body = .none;
                strip_body_headers = true;
            }
            const same = std.ascii.eqlIgnoreCase(next.host, first.host) or
                (std.mem.findAny(u8, next.host, ":%") == null and next.host.len > first.host.len and
                    std.ascii.endsWithIgnoreCase(next.host, first.host) and next.host[next.host.len - first.host.len - 1] == '.');
            // Unlike Go also dropped from https to http, where they would travel in the open.
            if (!same or (target.secure and !next.secure)) strip_secrets = true;
            referer = if (target.secure and !next.secure) null else findHeader(request.headers, "referer") orelse try target.url(arena);
            r.close();
            target = next;
        }
    }

    const Hop = struct {
        request: Request,
        method: Bytes,
        body: Body,
        target: Target,
        referer: ?Bytes,
        strip_secrets: bool,
        strip_body_headers: bool,
    };

    fn roundTrip(c: *Client, arena: Allocator, hop: Hop, deadline: Io.Timeout) !*Response {
        // As Go: only what can be sent twice without harm, and only when an idle connection was dead.
        const replayable = hop.body != .stream and (isAny(hop.method, &.{ "GET", "HEAD", "OPTIONS", "TRACE" }) or
            findHeader(hop.request.headers, "idempotency-key") != null or findHeader(hop.request.headers, "x-idempotency-key") != null);
        var pooled = c.acquire(hop.target);
        while (true) {
            const conn = pooled orelse try c.dial(hop.target, deadline);
            var got_bytes = false;
            var timer: Limit = .{};
            timer.arm(conn_module.earlier(deadline, conn_module.after(c.io, c.config.stall_timeout)));
            const head = exchange(c, arena, conn, hop, &got_bytes, &timer, deadline) catch |err| {
                const timed_out = timer.fired();
                timer.clear();
                conn.destroy();
                if (timed_out) return error.Timeout;
                if (pooled != null and replayable and !got_bytes and err != error.Canceled and err != error.OutOfMemory) {
                    pooled = null;
                    continue;
                }
                return err;
            };
            timer.clear();
            errdefer conn.destroy();
            return c.response(arena, conn, hop, head, deadline);
        }
    }

    fn response(c: *Client, arena: Allocator, conn: *Conn, hop: Hop, head: Head, deadline: Io.Timeout) !*Response {
        const r = try arena.create(Response);
        const buffer = try arena.alloc(u8, 4096);
        r.* = .{
            .client = c,
            .status = head.status,
            .headers = head.headers,
            .url = try hop.target.url(arena),
            .body = undefined,
            .conn = conn,
            .target = hop.target,
            .keep_alive = head.keep_alive,
            .framing = head.framing,
            .deadline = deadline,
            .raw = .{ .vtable = &.{ .stream = Response.streamRaw }, .buffer = buffer, .seek = 0, .end = 0 },
        };
        r.body = &r.raw;
        // Go asks for gzip itself, and then hides it, unless the caller takes care of encodings or ranges.
        if (head.gzip and head.framing != .done and wantsGzip(hop)) {
            const gzip = try arena.create(std.compress.flate.Decompress);
            gzip.* = .init(&r.raw, .gzip, try arena.alloc(u8, std.compress.flate.max_window_len));
            r.gzip = gzip;
            r.body = &gzip.reader;
            var kept: std.ArrayList(Header) = .empty;
            for (head.headers) |h| {
                if (!isAny(h.name, &.{ "content-encoding", "content-length" })) try kept.append(arena, h);
            }
            r.headers = kept.items;
        }
        return r;
    }

    fn wantsGzip(hop: Hop) bool {
        return !std.mem.eql(u8, hop.method, "HEAD") and findHeader(hop.request.headers, "accept-encoding") == null and
            findHeader(hop.request.headers, "range") == null;
    }

    fn writeHead(c: *Client, arena: Allocator, w: *Writer, hop: Hop) !void {
        const t = hop.target;
        try w.print("{s} {s} HTTP/1.1\r\n", .{ hop.method, t.path });
        const ip6 = std.mem.findScalar(u8, t.host, ':') != null;
        try w.print("Host: {s}{s}{s}", .{ if (ip6) "[" else "", t.host, if (ip6) "]" else "" });
        if (t.port != @as(u16, if (t.secure) 443 else 80)) try w.print(":{d}", .{t.port});
        try w.writeAll("\r\n");
        const agent = findHeader(hop.request.headers, "user-agent") orelse c.config.user_agent;
        if (agent.len > 0) try w.print("User-Agent: {s}\r\n", .{agent});
        switch (hop.body) {
            .none => if (isAny(hop.method, &.{ "POST", "PUT", "PATCH" })) try w.writeAll("Content-Length: 0\r\n"),
            .bytes => |bytes| try w.print("Content-Length: {d}\r\n", .{bytes.len}),
            .stream => |s| if (s.length) |n| try w.print("Content-Length: {d}\r\n", .{n}) else try w.writeAll("Transfer-Encoding: chunked\r\n"),
        }
        for (hop.request.headers) |h| {
            if (isAny(h.name, &.{ "host", "user-agent", "content-length", "transfer-encoding", "trailer" })) continue;
            if (hop.strip_secrets and isAny(h.name, &.{ "authorization", "www-authenticate", "cookie", "cookie2", "proxy-authorization", "proxy-authenticate" })) continue;
            if (hop.strip_body_headers and isAny(h.name, &.{ "content-encoding", "content-language", "content-location", "content-type" })) continue;
            if (hop.referer != null and std.ascii.eqlIgnoreCase(h.name, "referer")) continue;
            try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        }
        if (t.userinfo) |userinfo| {
            if (findHeader(hop.request.headers, "authorization") == null) {
                const pair = if (std.mem.findScalar(u8, userinfo, ':') == null) try std.mem.concat(arena, u8, &.{ userinfo, ":" }) else userinfo;
                const codec = std.base64.standard.Encoder;
                const encoded = codec.encode(try arena.alloc(u8, codec.calcSize(pair.len)), pair);
                try w.print("Authorization: Basic {s}\r\n", .{encoded});
            }
        }
        if (hop.referer) |referer| try w.print("Referer: {s}\r\n", .{referer});
        if (wantsGzip(hop)) try w.writeAll("Accept-Encoding: gzip\r\n");
        try w.writeAll("\r\n");
    }

    /// Writes the body; each piece gets the time of one operation.
    fn writeBody(c: *Client, w: *Writer, body: Body, timer: *Limit, deadline: Io.Timeout) !void {
        switch (body) {
            .none => {},
            .bytes => |bytes| {
                var chunks = std.mem.window(u8, bytes, 64 * 1024, 64 * 1024);
                while (chunks.next()) |chunk| {
                    timer.arm(conn_module.earlier(deadline, conn_module.after(c.io, c.config.stall_timeout)));
                    try w.writeAll(chunk);
                }
            },
            .stream => |s| {
                var piece: [16 * 1024]u8 = undefined;
                var left = s.length;
                while (left == null or left.? > 0) {
                    timer.arm(conn_module.earlier(deadline, conn_module.after(c.io, c.config.stall_timeout)));
                    // At most `piece.len`, so it fits. `left` is only unwrapped when set.
                    const want = if (left) |n| @min(piece.len, n) else piece.len;
                    const n = s.reader.readSliceShort(piece[0..@intCast(want)]) catch return error.BodyReadFailed;
                    if (n == 0) break;
                    if (left) |*l| l.* -= n else try w.print("{x}\r\n", .{n});
                    try w.writeAll(piece[0..n]);
                    if (left == null) try w.writeAll("\r\n");
                }
                if (left) |l| {
                    if (l != 0) return error.BodyTooShort;
                } else try w.writeAll("0\r\n\r\n");
            },
        }
    }

    fn exchange(c: *Client, arena: Allocator, conn: *Conn, hop: Hop, got_bytes: *bool, timer: *Limit, deadline: Io.Timeout) !Head {
        const written = blk: {
            c.writeHead(arena, conn.writer, hop) catch |err| break :blk err;
            c.writeBody(conn.writer, hop.body, timer, deadline) catch |err| break :blk err;
            conn.writer.flush() catch |err| break :blk err;
            break :blk {};
        };
        written catch |err| {
            if (err != error.WriteFailed) return err;
            const cause = conn.writeError();
            if (cause == error.Canceled) return cause;
            // A server may answer and close before it has read everything (413, 401).
            return readHead(arena, conn.reader, hop.method, got_bytes) catch return cause;
        };
        timer.arm(conn_module.earlier(deadline, conn_module.after(c.io, c.config.stall_timeout)));
        var head = readHead(arena, conn.reader, hop.method, got_bytes) catch |err| return switch (err) {
            error.ReadFailed => conn.readError(),
            else => err,
        };
        if (std.ascii.eqlIgnoreCase(findHeader(hop.request.headers, "connection") orelse "", "close")) head.keep_alive = false;
        return head;
    }

    /// This client as the S3 driver, `filesystem.File.fromUrl` and the OAuth2 providers take it.
    pub fn interface(c: *Client) api.Client {
        return .{ .ctx = c, .send = sendApi };
    }

    fn sendApi(ctx: *anyopaque, arena: Allocator, request: api.Request) anyerror!api.Response {
        // The other side of `interface`.
        const c: *Client = @ptrCast(@alignCast(ctx));
        const headers = try arena.alloc(Header, request.headers.len);
        for (headers, request.headers) |*h, from| h.* = .{ .name = from.name, .value = from.value };
        const r = try c.send(arena, .{
            .method = request.extension_method orelse @tagName(request.method),
            .url = request.url,
            .headers = headers,
            .body = if (request.body) |reader| .{ .stream = .{ .reader = reader, .length = request.content_length } } else .none,
            .timeout = request.timeout,
        });
        errdefer r.close();
        const out = try arena.alloc(api.Header, r.headers.len);
        for (out, r.headers) |*h, from| h.* = .{ .name = from.name, .value = from.value };
        return .{ .status = r.status, .headers = out, .body = r.body, .ctx = r, .release = closeApi };
    }

    fn closeApi(ctx: ?*anyopaque) void {
        // Set by `sendApi`.
        const r: *Response = @ptrCast(@alignCast(ctx.?));
        r.close();
    }
};
