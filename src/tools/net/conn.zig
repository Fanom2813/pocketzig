//! One outgoing connection: a socket, TLS on it when asked, and the time limits of its operations.
//! It needs the zio runtime.
const std = @import("std");
const zio = @import("zio");
const tls = @import("tls");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

pub const Trust = tls.config.TrustStore;

/// The certificates that the system trusts.
pub fn systemTrust(gpa: Allocator, io: Io) !Trust {
    var trust: Trust = try .init();
    errdefer trust.deinit();
    try trust.addSystemBundle(gpa, io);
    return trust;
}

/// Ends the blocking calls of the running task at a moment. It stays where it is while armed.
/// After a failure, `fired` says whether the failure was its doing.
pub const Limit = struct {
    timer: zio.AutoCancel = .init,

    pub fn arm(limit: *Limit, until: Io.Timeout) void {
        if (until == .none) return;
        limit.timer.setClock(.fromStd(until), .fromStdTimeout(until));
    }

    pub fn clear(limit: *Limit) void {
        limit.timer.clear();
    }

    /// True once. A cancel by someone else is not the timer's.
    pub fn fired(limit: *Limit) bool {
        return limit.timer.check(error.Canceled);
    }
};

/// The deadline `duration` from now; `.none` for null.
pub fn after(io: Io, duration: ?Io.Duration) Io.Timeout {
    const raw = duration orelse return .none;
    return (Io.Timeout{ .duration = .{ .raw = raw, .clock = .awake } }).toDeadline(io);
}

/// The earlier of two deadlines.
pub fn earlier(a: Io.Timeout, b: Io.Timeout) Io.Timeout {
    if (a == .none) return b;
    if (b == .none) return a;
    return if (a.deadline.raw.nanoseconds <= b.deadline.raw.nanoseconds) a else b;
}

/// A host name or address that may go into a request line or a handshake.
pub fn validHost(host: Bytes) bool {
    if (host.len == 0 or host.len > Io.net.HostName.max_len) return false;
    if (Io.net.IpAddress.parse(host, 0)) |_| return true else |_| {}
    for (host) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') return false;
    }
    return true;
}

pub const Conn = struct {
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    /// The four buffers and the host name in one.
    memory: []u8,
    host: Bytes,
    port: u16,
    net_reader: Io.net.Stream.Reader,
    net_writer: Io.net.Stream.Writer,
    /// The readers and writers below point into the struct: a `Conn` is never moved.
    session: ?tls.Connection = null,
    tls_reader: tls.Connection.Reader = undefined,
    tls_writer: tls.Connection.Writer = undefined,
    /// What the protocol reads and writes.
    reader: *Io.Reader,
    writer: *Io.Writer,

    const net_in: usize = @max(tls.input_buffer_len, 16 * 1024);
    const net_out: usize = @max(tls.output_buffer_len, 4 * 1024);
    const clear_in = 16 * 1024;
    const clear_out = 4 * 1024;

    /// Which of the resolved addresses may be connected to.
    pub const Allow = *const fn (Io.net.IpAddress) bool;

    /// Connects to `host`, a name or an address without brackets. The caller bounds the time.
    /// With `allow`, only to an address it accepts: the one checked is the one connected to, so a name that
    /// resolves to something else a moment later (DNS rebinding) does not help.
    pub fn dial(gpa: Allocator, io: Io, host: Bytes, port: u16, allow: ?Allow) !*Conn {
        if (!validHost(host)) return error.InvalidHost;
        const stream = try connect(io, host, port, allow);
        errdefer stream.close(io);
        const buffers: usize = net_in + net_out + clear_in + clear_out;
        const memory = try gpa.alloc(u8, buffers + host.len);
        errdefer gpa.free(memory);
        @memcpy(memory[buffers..], host);
        const conn = try gpa.create(Conn);
        conn.* = .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .memory = memory,
            .host = memory[buffers..],
            .port = port,
            .net_reader = stream.reader(io, memory[0..net_in]),
            .net_writer = stream.writer(io, memory[net_in..][0..net_out]),
            .reader = undefined,
            .writer = undefined,
        };
        conn.reader = &conn.net_reader.interface;
        conn.writer = &conn.net_writer.interface;
        return conn;
    }

    fn connect(io: Io, host: Bytes, port: u16, allow: ?Allow) !Io.net.Stream {
        const options: Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
        if (Io.net.IpAddress.parse(host, port)) |address| {
            if (allow) |ok| if (!ok(address)) return error.DisallowedAddress;
            return address.connect(io, options);
        } else |_| {}
        const name: Io.net.HostName = try .init(host);
        const ok = allow orelse return name.connect(io, port, options);
        // `lookup` does not block on a queue with room for 16 or more, and closes it.
        var results: [32]Io.net.HostName.LookupResult = undefined;
        var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&results);
        try name.lookup(io, &queue, .{ .port = port });
        var failure: anyerror = error.UnknownHostName;
        while (queue.getOneUncancelable(io)) |result| switch (result) {
            .address => |address| {
                if (!ok(address)) {
                    failure = error.DisallowedAddress;
                    continue;
                }
                return address.connect(io, options) catch |err| {
                    if (err == error.Canceled) return err;
                    failure = err;
                    continue;
                };
            },
            .canonical_name => {},
        } else |_| {}
        return failure;
    }

    /// The handshake, checking the certificate chain and `host` against `trust`.
    pub fn startTls(conn: *Conn, trust: *const Trust, host: Bytes) !void {
        if (conn.session != null) return error.TlsAlreadyStarted;
        // What came before the handshake is not protected and may not be read after it.
        if (conn.net_reader.interface.bufferedLen() != 0) return error.DataBeforeHandshake;
        conn.session = tls.client(&conn.net_reader.interface, &conn.net_writer.interface, .{
            .io = conn.io,
            .gpa = conn.gpa,
            .host = host,
            .root_ca = trust,
            // An end without close_notify is a cut, as for Go.
            .strict_close_notify = true,
        }) catch |err| return switch (err) {
            error.ReadFailed => conn.net_reader.err orelse err,
            error.WriteFailed => conn.net_writer.err orelse err,
            else => err,
        };
        // `session` was just set.
        const rest = conn.memory[net_in + net_out ..];
        conn.tls_reader = conn.session.?.reader(rest[0..clear_in]);
        conn.tls_writer = conn.session.?.writer(rest[clear_in..][0..clear_out]);
        conn.reader = &conn.tls_reader.interface;
        conn.writer = &conn.tls_writer.interface;
    }

    /// What a `ReadFailed` was.
    pub fn readError(conn: *const Conn) anyerror {
        if (conn.session != null) {
            if (conn.tls_reader.err) |err| {
                if (err != error.ReadFailed) return err;
            }
        }
        return conn.net_reader.err orelse error.ReadFailed;
    }

    /// What a `WriteFailed` was.
    pub fn writeError(conn: *const Conn) anyerror {
        if (conn.session != null) {
            if (conn.tls_writer.err) |err| {
                if (err != error.WriteFailed) return err;
            }
        }
        return conn.net_writer.err orelse error.WriteFailed;
    }

    pub fn destroy(conn: *Conn) void {
        if (conn.session) |*session| session.deinit();
        conn.stream.close(conn.io);
        conn.gpa.free(conn.memory);
        conn.gpa.destroy(conn);
    }
};
