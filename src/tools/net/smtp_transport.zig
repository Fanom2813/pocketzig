//! SMTP over a socket, with TLS from the start or by STARTTLS.
const std = @import("std");
const conn_module = @import("conn.zig");
const smtp = @import("../mailer/smtp.zig");
const mailer = @import("../mailer/mailer.zig");
const mime = @import("../mailer/mime.zig");
const Conn = conn_module.Conn;
const Limit = conn_module.Limit;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = struct {
    port: u16 = 587,
    /// TLS from the first byte (the "TLS" setting of PocketBase). Otherwise STARTTLS when the server offers it.
    implicit_tls: bool = false,
    /// Resolving, connecting and the implicit handshake.
    connect_timeout: ?Io.Duration = .fromSeconds(30),
    /// The whole sending, connecting included.
    timeout: ?Io.Duration = .fromSeconds(300),
};

pub const SmtpTransport = struct {
    conn: *Conn,
    trust: *const conn_module.Trust,
    host: []const u8,
    encrypted: bool,

    /// Connects. `trust` and `host` must outlive the transport, which must not move while
    /// `transport()` is in use. The caller bounds the time.
    pub fn open(gpa: Allocator, io: Io, trust: *const conn_module.Trust, host: []const u8, port: u16, implicit_tls: bool) !SmtpTransport {
        const conn: *Conn = try .dial(gpa, io, host, port, null);
        errdefer conn.destroy();
        if (implicit_tls) try conn.startTls(trust, host);
        return .{ .conn = conn, .trust = trust, .host = host, .encrypted = implicit_tls };
    }

    pub fn close(t: *SmtpTransport) void {
        t.conn.destroy();
    }

    pub fn transport(t: *SmtpTransport) smtp.Transport {
        return .{
            .streams = .{ .reader = t.conn.reader, .writer = t.conn.writer },
            .encrypted = t.encrypted,
            .start_tls = if (t.encrypted) null else .{ .ctx = t, .run = startTls },
        };
    }

    fn startTls(ctx: *anyopaque) anyerror!smtp.Streams {
        // The other side of `transport`.
        const t: *SmtpTransport = @ptrCast(@alignCast(ctx));
        try t.conn.startTls(t.trust, t.host);
        t.encrypted = true;
        return .{ .reader = t.conn.reader, .writer = t.conn.writer };
    }
};

/// Connects, sends `message` and closes, within the time limits. `client.host` is the server.
/// On `error.Smtp`, `diag` says why.
pub fn send(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    trust: *const conn_module.Trust,
    client: smtp.Smtp,
    options: Options,
    message: mailer.Message,
    stamp: mime.Stamp,
    diag: *smtp.Smtp.Diagnostic,
) !void {
    var total: Limit = .{};
    total.arm(conn_module.after(io, options.timeout));
    defer total.clear();
    return attempt(gpa, io, arena, trust, client, options, message, stamp, diag) catch |err| {
        if (total.fired()) return error.Timeout;
        return err;
    };
}

fn attempt(gpa: Allocator, io: Io, arena: Allocator, trust: *const conn_module.Trust, client: smtp.Smtp, options: Options, message: mailer.Message, stamp: mime.Stamp, diag: *smtp.Smtp.Diagnostic) !void {
    var connect: Limit = .{};
    connect.arm(conn_module.after(io, options.connect_timeout));
    var t = SmtpTransport.open(gpa, io, trust, client.host, options.port, options.implicit_tls) catch |err| {
        const timed_out = connect.fired();
        connect.clear();
        return if (timed_out) error.Timeout else err;
    };
    connect.clear();
    defer t.close();
    client.send(arena, t.transport(), message, stamp, diag) catch |err| {
        // The session only sees `ReadFailed`; a cancel is passed on.
        if (t.conn.readError() == error.Canceled or t.conn.writeError() == error.Canceled) return error.Canceled;
        return err;
    };
}
