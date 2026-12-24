// Ported from: tools/filesystem/internal/s3blob/s3/tests/client.go
// Ported from: tools/filesystem/internal/s3blob/s3/tests/headers.go
//! The HTTP client of the tests: answers from a list of stubs, each used once. A header value that starts
//! with "~" only has to be contained (Go writes a regular expression there).
const std = @import("std");
const Allocator = std.mem.Allocator;
const http = @import("http.zig");
const S3 = @import("S3.zig");
const Bytes = []const u8;

pub const Stub = struct {
    method: std.http.Method,
    /// "*": any.
    url: Bytes,
    expect: []const http.Header = &.{},
    body: ?Bytes = null,
    status: u16 = 200,
    headers: []const http.Header = &.{},
    answer: Bytes = "",
};

pub const Mock = struct {
    stubs: []const Stub,
    used: [16]bool = @splat(false),
    mutex: std.Io.Mutex = .init,
    /// Responses that were not closed.
    open: std.atomic.Value(i32) = .init(0),
    /// Print the request that no stub takes.
    quiet: bool = false,

    pub fn client(mock: *Mock) http.Client {
        return .{ .ctx = mock, .send = send };
    }

    /// A client of "test_bucket" at example.com with the keys of the Go tests.
    pub fn s3(mock: *Mock, endpoint: Bytes) S3 {
        return .{
            .client = mock.client(),
            .io = std.testing.io,
            .region = "test_region",
            .bucket = "test_bucket",
            .endpoint = endpoint,
            .access_key = "123",
            .secret_key = "abc",
        };
    }

    pub fn expectNoRemaining(mock: *Mock) !void {
        for (mock.stubs, mock.used[0..mock.stubs.len]) |stub, used| {
            if (used) continue;
            std.debug.print("not processed: {t} {s}\n", .{ stub.method, stub.url });
            return error.StubsRemaining;
        }
        try std.testing.expectEqual(0, mock.open.load(.monotonic));
    }

    fn send(ctx: *anyopaque, arena: Allocator, request: http.Request) anyerror!http.Response {
        const mock: *Mock = @ptrCast(@alignCast(ctx));
        const body: Bytes = if (request.body) |reader| try reader.allocRemaining(arena, .unlimited) else "";
        try std.testing.expectEqual(request.content_length, body.len);

        mock.mutex.lockUncancelable(std.testing.io);
        defer mock.mutex.unlock(std.testing.io);
        stubs: for (mock.stubs, 0..) |stub, i| {
            if (mock.used[i] or stub.method != request.method) continue;
            if (!std.mem.eql(u8, stub.url, "*") and !std.mem.eql(u8, stub.url, request.url)) continue;
            for (stub.expect) |expected| {
                const value = http.find(request.headers, expected.name) orelse "";
                const matches = if (std.mem.startsWith(u8, expected.value, "~"))
                    std.mem.find(u8, value, expected.value[1..]) != null
                else
                    std.mem.eql(u8, value, expected.value);
                if (!matches) continue :stubs;
            }
            if (stub.body) |expected| if (!std.mem.eql(u8, expected, body)) continue;
            mock.used[i] = true;
            const reader = try arena.create(std.Io.Reader);
            reader.* = .fixed(stub.answer);
            _ = mock.open.fetchAdd(1, .monotonic);
            return .{ .status = stub.status, .headers = stub.headers, .body = reader, .ctx = mock, .release = release };
        }
        if (!mock.quiet) {
            std.debug.print("no stub for {t} {s}\nbody: {s}\n", .{ request.method, request.url, body });
            for (request.headers) |header| std.debug.print("  {s}: {s}\n", .{ header.name, header.value });
        }
        return error.NoStub;
    }

    fn release(ctx: ?*anyopaque) void {
        const mock: *Mock = @ptrCast(@alignCast(ctx.?)); // `send` sets it.
        _ = mock.open.fetchSub(1, .monotonic);
    }
};
