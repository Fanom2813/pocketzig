// Ported from: tools/filesystem/internal/s3blob/s3/s3.go (HTTPClient)
//! How the rest of the program asks for something over HTTP: S3, `filesystem.File.fromUrl` and the OAuth2
//! providers. `http_client.zig` is the real one; whoever else implements it answers for this:
//! - `send` can be called from several threads at once (the uploader sends parts in parallel).
//! - The request is only borrowed until `send` returns. The URL is sent as it is, not escaped again.
//! - `body` is read to its end and has `content_length` bytes. A "Content-Length" header, when there is one,
//!   says the same, so it is not sent twice.
//! - The headers of the response live in the arena given to `send`. Its body is valid until `close`.
//!   A HEAD response has an empty body.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Header = struct { name: Bytes, value: Bytes };

pub const Request = struct {
    method: std.http.Method,
    /// A verb outside std.http.Method, borrowed until send returns.
    extension_method: ?Bytes = null,
    url: Bytes,
    headers: []const Header = &.{},
    body: ?*std.Io.Reader = null,
    content_length: u64 = 0,
    /// From the call to the end of the response body. Null for none: only a stall ends it.
    timeout: ?std.Io.Duration = null,
};

pub const Response = struct {
    status: u16 = 200,
    headers: []const Header = &.{},
    body: *std.Io.Reader,
    ctx: ?*anyopaque = null,
    /// Gives the connection back. Null when there is nothing to give back.
    release: ?*const fn (ctx: ?*anyopaque) void = null,

    pub fn header(response: Response, name: Bytes) ?Bytes {
        return find(response.headers, name);
    }

    /// At most `max` bytes of the body; the rest is left.
    pub fn readHead(response: Response, arena: Allocator, max: usize) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        while (out.items.len < max) {
            try out.ensureUnusedCapacity(arena, 1);
            const free = out.unusedCapacitySlice();
            const n = try response.body.readSliceShort(free[0..@min(free.len, max - out.items.len)]);
            if (n == 0) break;
            out.items.len += n;
        }
        return out.items;
    }

    pub fn close(response: Response) void {
        if (response.release) |release| release(response.ctx);
    }
};

pub const Client = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, arena: Allocator, request: Request) anyerror!Response,
};

/// The first header of that name; names are compared without case.
pub fn find(headers: []const Header, name: Bytes) ?Bytes {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}
