// Partial port of: apis/serve.go (the settings of its http.Server and its graceful shutdown; missing: HTTPS from ACME)
//! How PocketZig runs Dusty on the open internet: what `serve` uses and what `test/stress/hostile.zig` attacks.
//! Dusty's defaults are not safe there (see docs/LIBRARIES.md).
const std = @import("std");
const dusty = @import("dusty");
const Broker = @import("../subscriptions/Broker.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Borrowed for the life of the server. A listener with `tls` speaks TLS.
    listeners: []const dusty.Listener,
    /// How many connections may be open; more wait in the kernel's queue. Null for no limit.
    max_connections: ?u32 = 10_000,
    /// For the handshake and for the head of a request. `Event` then sets its own limits.
    head_timeout: Io.Duration = .fromSeconds(60),
    /// How long a connection may wait for its next request.
    idle_timeout: Io.Duration = .fromSeconds(60),
    /// How long a stop waits for the requests in progress (Go: 1 s).
    shutdown_timeout: Io.Duration = .fromSeconds(1),
};

pub fn config(options: Options) dusty.ServerConfig {
    return .{
        .listeners = options.listeners,
        .max_connections = options.max_connections,
        .timeout = .{ .request = options.head_timeout, .keepalive = options.idle_timeout, .shutdown = options.shutdown_timeout },
        .request = .{
            // The whole head has to fit (15 KiB of it; Go allows 1 MiB), and every request that is being served,
            // each realtime connection included, holds this much.
            .buffer_size = 16 * 1024,
            // Go has no limit. Each takes 33 bytes twice per request, and both must fit in what the arena keeps.
            .max_header_count = 128,
            // Go has no limit; Dusty's lookup is linear.
            .max_query_count = 1024,
            // Go does not decode request bodies.
            .decompress = false,
            // An idle connection holds no buffers, and the pool keeps little of what a large request needed.
            .keep_buffers_between_requests = false,
            .arena_retain_limit = 16 * 1024,
        },
        .response = .{ .write_buffer_size = 8 * 1024 },
    };
}

/// Runs `server` until this task is cancelled. Realtime connections have no end of their own, so their
/// clients are closed first; otherwise every stop would take the whole shutdown timeout.
pub fn run(server: anytype, io: Io, broker: ?*Broker) !void {
    const Run = struct {
        fn serve(s: @TypeOf(server), s_io: Io, done: *Io.Event) anyerror!void {
            defer done.set(s_io);
            return s.run();
        }
    };
    var done: Io.Event = .unset;
    var task = try io.concurrent(Run.serve, .{ server, io, &done });
    done.wait(io) catch |err| {
        if (broker) |b| closeClients(b, server.allocator);
        // It ends with `error.Canceled`, which is what is returned.
        task.cancel(io) catch {};
        return err;
    };
    return task.await(io);
}

fn closeClients(broker: *Broker, gpa: Allocator) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // Without memory for the list the shutdown timeout ends them.
    const clients = broker.clients(arena.allocator()) catch return;
    defer Broker.release(clients);
    for (clients) |client| client.discard();
}

/// A limit on the requests of one address that are in progress at the same time, realtime connections
/// included. PocketBase has none, so nothing uses it unless asked to. Connections that send no request are
/// not seen here: Dusty accepts them without asking.
pub const PerAddress = struct {
    most: u32,
    mutex: Io.Mutex = .init,
    /// Only addresses with requests in progress. Never grows past what `init` reserved.
    counts: std.array_hash_map.Auto([16]u8, u32) = .empty,
    addresses: usize,

    /// Room for `addresses` of them at once; a further one is refused.
    pub fn init(gpa: Allocator, most: u32, addresses: usize) Allocator.Error!PerAddress {
        var out: PerAddress = .{ .most = most, .addresses = addresses };
        errdefer out.counts.deinit(gpa);
        try out.counts.ensureTotalCapacity(gpa, addresses);
        return out;
    }

    pub fn deinit(self: *PerAddress, gpa: Allocator) void {
        self.counts.deinit(gpa);
    }

    /// False when this address has `most` already. After true, call `leave`.
    pub fn enter(self: *PerAddress, io: Io, address: Io.net.IpAddress) bool {
        const k = key(address);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.counts.getPtr(k)) |count| {
            if (count.* >= self.most) return false;
            count.* += 1;
        } else {
            if (self.most == 0 or self.counts.count() >= self.addresses) return false;
            self.counts.putAssumeCapacity(k, 1);
        }
        return true;
    }

    pub fn leave(self: *PerAddress, io: Io, address: Io.net.IpAddress) void {
        const k = key(address);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const count = self.counts.getPtr(k) orelse return;
        if (count.* > 1) count.* -= 1 else _ = self.counts.swapRemove(k);
    }

    /// IPv4 as IPv4 in IPv6, so that one client counts once on a listener of both.
    fn key(address: Io.net.IpAddress) [16]u8 {
        return switch (address) {
            .ip4 => |a| .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff } ++ a.bytes,
            .ip6 => |a| a.bytes,
        };
    }
};

test "PerAddress: a limit for each address and for how many are followed" {
    const io = std.testing.io;
    var limit: PerAddress = try .init(std.testing.allocator, 2, 2);
    defer limit.deinit(std.testing.allocator);
    const a: Io.net.IpAddress = .{ .ip4 = .loopback(1) };
    const b: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 1 }, .port = 2 } };
    const c: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 2 }, .port = 3 } };
    try std.testing.expect(limit.enter(io, a));
    // The port does not count.
    try std.testing.expect(limit.enter(io, .{ .ip4 = .loopback(9) }));
    try std.testing.expect(!limit.enter(io, a));
    try std.testing.expect(limit.enter(io, b));
    try std.testing.expect(!limit.enter(io, c));
    limit.leave(io, b);
    try std.testing.expect(limit.enter(io, c));
    limit.leave(io, a);
    try std.testing.expect(limit.enter(io, a));
}

test "PerAddress.init without memory" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var limit: PerAddress = try .init(gpa, 1, 16);
            limit.deinit(gpa);
        }
    }.run, .{});
}

test config {
    const listeners = [_]dusty.Listener{.{ .address = .{ .ip = .{ .ip4 = .loopback(0) } } }};
    const got = config(.{ .listeners = &listeners });
    try std.testing.expect(!got.request.decompress and !got.request.keep_buffers_between_requests);
    try std.testing.expectEqual(16 * 1024, got.request.arena_retain_limit);
    try std.testing.expect(got.timeout.request != null and got.timeout.keepalive != null);
}
