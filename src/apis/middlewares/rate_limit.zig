// Partial port of: apis/middlewares_rate_limit.go (missing: App collection tag resolution and settings reload)
const std = @import("std");
const Event = @import("../../tools/router/Event.zig");
const S = []const u8;
const m = std.mem;
const Atomic = std.atomic.Value(u64);
pub const id = "pbRateLimit";
pub const priority = -1000;

/// One table per rule, allocated and zero-initialized by the settings owner.
/// The high word is the second in which the window ends, because rules of different durations share a table.
/// Low word zero marks replacement in progress if the high word is nonzero.
pub const Slot = struct {
    hash: Atomic = .init(0),
    window: Atomic = .init(0),
};
pub const Rule = struct {
    label: S,
    max_requests: u32,
    duration: u32,
    audience: enum { all, auth, guest } = .all,
    slots: []Slot,
    seed: u64 = 0,

    /// Bounded probing. When all probed windows are active, a new client takes the one that ends first, so that a flood
    /// of addresses does not lock the others out. Only the thread replacing a slot writes its hash.
    pub fn consume(rule: Rule, ip: S, now: u32) bool {
        if (rule.slots.len == 0 or rule.max_requests == 0) return false;
        const hash = std.hash.Wyhash.hash(rule.seed, ip);
        const first = std.math.cast(usize, hash % rule.slots.len) orelse return false;
        const fresh = (@as(u64, now +| rule.duration) << 32) | 1;
        const busy = @as(u64, 1) << 32;
        retry: while (true) {
            var free: ?*Slot = null;
            var old: u64 = 0;
            var first_end: ?*Slot = null;
            var first_end_state: u64 = 0;
            var index = first;
            for (0..@min(rule.slots.len, 16)) |_| {
                const slot = &rule.slots[index];
                index = if (index + 1 == rule.slots.len) 0 else index + 1;
                const state = slot.window.load(.acquire);
                if (state == busy) continue :retry;
                if (now >= state >> 32) {
                    if (free == null) {
                        free = slot;
                        old = state;
                    }
                    continue;
                }
                if (slot.hash.load(.acquire) != hash) {
                    if (first_end == null or state >> 32 < first_end_state >> 32) {
                        first_end = slot;
                        first_end_state = state;
                    }
                    continue;
                }
                if ((state & 0xffffffff) >= rule.max_requests) return false;
                if (slot.window.cmpxchgWeak(state, state + 1, .acq_rel, .acquire) == null) return true;
                continue :retry;
            }
            const slot = free orelse blk: {
                old = first_end_state;
                break :blk first_end orelse return false;
            };
            if (slot.window.cmpxchgWeak(old, busy, .acq_rel, .acquire) != null) continue;
            slot.hash.store(hash, .release);
            slot.window.store(fresh, .release);
            return true;
        }
    }
};
pub const Options = struct {
    rules: []const Rule,
    now: u32,
    ip: S,
    enabled: bool = true,
    authenticated: bool = false,
    superuser: bool = false,
    excluded: []const S = &.{},
    /// Separates the counters of rules that several targets share, such as one collection from another.
    scope: []const u8 = "",
};
fn prefix(a: S, b: S, bits: usize) bool {
    if (bits > a.len * 8 or a.len != b.len) return false;
    const n = bits / 8;
    if (!m.eql(u8, a[0..n], b[0..n])) return false;
    if (bits % 8 == 0) return true;
    const shift: u3 = @truncate(8 - bits % 8);
    return a[n] >> shift == b[n] >> shift;
}
pub fn excluded(ip: S, list: []const S) bool {
    if (list.len == 0) return false;
    const addr = std.Io.net.IpAddress.parse(ip, 0) catch return false;
    for (list) |item| {
        const slash = m.findScalar(u8, item, '/') orelse item.len;
        const net = std.Io.net.IpAddress.parse(item[0..slash], 0) catch continue;
        const bits: usize = if (slash < item.len) std.fmt.parseInt(usize, item[slash + 1 ..], 10) catch continue else if (net == .ip4) 32 else 128;
        if (net == .ip4 and addr == .ip4 and prefix(&net.ip4.bytes, &addr.ip4.bytes, bits)) return true;
        if (net == .ip6 and addr == .ip6 and prefix(&net.ip6.bytes, &addr.ip6.bytes, bits)) return true;
    }
    return false;
}
fn select(e: *Event, o: Options) ?Rule {
    for ([_]bool{ true, false }) |qualified| {
        var fallback: ?Rule = null;
        for (o.rules) |rule| {
            if ((rule.audience == .auth and !o.authenticated) or (rule.audience == .guest and o.authenticated)) continue;
            var label = rule.label;
            if (qualified) {
                if (!m.startsWith(u8, label, e.method) or label.len <= e.method.len or label[e.method.len] != ' ') continue;
                label = label[e.method.len + 1 ..];
            }
            if (m.eql(u8, label, e.path)) return rule;
            if (fallback == null and m.endsWith(u8, label, "/") and
                (m.startsWith(u8, e.path, label) or m.eql(u8, e.path, label[0 .. label.len - 1]))) fallback = rule;
        }
        if (fallback) |rule| return rule;
    }
    return null;
}
pub fn apply(e: *Event, o: Options) Event.Error!void {
    if (o.enabled and !o.superuser and o.ip.len != 0 and !excluded(o.ip, o.excluded)) {
        if (select(e, o)) |found| {
            var rule = found;
            if (o.scope.len != 0) rule.seed = std.hash.Wyhash.hash(rule.seed, o.scope);
            if (!rule.consume(o.ip, o.now)) return e.fail(429, "", .none);
        }
    }
    try e.next();
}

test "DefaultRateLimitMiddleware" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tables: [5][8]Slot = @splat(@splat(.{}));
    const rules = [_]Rule{
        .{ .label = "/rate/", .duration = 1, .max_requests = 2, .slots = &tables[0] },
        .{ .label = "/rate/b", .duration = 1, .max_requests = 3, .slots = &tables[1] },
        .{ .label = "POST /rate/b", .duration = 1, .max_requests = 1, .slots = &tables[2] },
        .{ .label = "/rate/guest", .duration = 1, .max_requests = 1, .audience = .guest, .slots = &tables[3] },
        .{ .label = "/rate/auth", .duration = 1, .max_requests = 1, .audience = .auth, .slots = &tables[4] },
    };
    var ms: u32 = 0;
    for ([_]struct { S, u32, bool, u10 }{
        .{ "/norate", 0, false, 200 },
        .{ "/norate", 0, false, 200 },
        .{ "/norate", 0, false, 200 },
        .{ "/norate", 0, false, 200 },
        .{ "/norate", 0, false, 200 },
        .{ "/rate/a", 0, false, 200 },
        .{ "/rate/a", 900, false, 200 },
        .{ "/rate/a", 900, false, 200 },
        .{ "/rate/a", 0, false, 200 },
        .{ "/rate/a", 0, false, 429 },
        .{ "/rate/a", 0, false, 429 },
        .{ "/rate/a", 1000, false, 200 },
        .{ "/rate/a", 0, false, 200 },
        .{ "/rate/a", 0, false, 429 },
        .{ "/rate/b", 0, false, 200 },
        .{ "/rate/b", 0, false, 200 },
        .{ "/rate/b", 0, false, 200 },
        .{ "/rate/b", 0, false, 429 },
        .{ "/rate/b", 1000, false, 200 },
        .{ "/rate/b", 0, false, 200 },
        .{ "/rate/b", 0, false, 200 },
        .{ "/rate/b", 0, false, 429 },
        .{ "/rate/auth", 0, false, 200 },
        .{ "/rate/auth", 0, false, 200 },
        .{ "/rate/auth", 0, false, 429 },
        .{ "/rate/auth", 0, false, 429 },
        .{ "/rate/auth", 0, true, 200 },
        .{ "/rate/auth", 0, true, 429 },
        .{ "/rate/auth", 0, true, 429 },
        .{ "/rate/guest", 0, false, 200 },
        .{ "/rate/guest", 0, false, 429 },
        .{ "/rate/guest", 0, false, 429 },
        .{ "/rate/guest", 1000, true, 200 },
        .{ "/rate/guest", 0, true, 200 },
        .{ "/rate/guest", 0, true, 429 },
        .{ "/rate/guest", 0, true, 429 },
    }) |tc| {
        ms += tc[1];
        var e: Event = .{ .arena = arena.allocator(), .path = tc[0] };
        apply(&e, .{ .rules = &rules, .authenticated = tc[2], .ip = "192.0.2.1", .now = ms / 1000 }) catch |err| try e.handleError(err);
        e.noContent(200);
        try std.testing.expect(e.code == tc[3]);
    }
}
test "DefaultRateLimitMiddlewareSkipChecks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (0..5) |scenario| {
        var slots: [4]Slot = @splat(.{});
        const rule: Rule = .{ .label = "/rate", .max_requests = 1, .duration = 5, .slots = &slots };
        for (0..3) |i| {
            var e: Event = .{ .arena = arena.allocator(), .path = "/rate" };
            apply(&e, .{
                .rules = &.{rule},
                .ip = "127.0.0.1",
                .now = 100,
                .enabled = scenario != 1,
                .superuser = scenario == 2,
                .excluded = switch (scenario) {
                    3 => &.{"10.0.0.0"},
                    4 => &.{"127.0.0.1"},
                    else => &.{},
                },
            }) catch |err| try e.handleError(err);
            e.noContent(200);
            try std.testing.expect(e.code == @as(u10, if (i > 0 and (scenario == 0 or scenario == 3)) 429 else 200));
        }
    }
}

test "DefaultRateLimitMiddleware full table takes the window that ends first" {
    var slots: [2]Slot = @splat(.{});
    const rule: Rule = .{ .label = "/", .max_requests = 1, .duration = 100, .slots = &slots };
    try std.testing.expect(rule.consume("a", 1));
    try std.testing.expect(rule.consume("b", 2));
    try std.testing.expect(rule.consume("c", 3));
    try std.testing.expect(!rule.consume("b", 4));
    try std.testing.expect(!rule.consume("c", 4));
}

test "a rule does not end the windows of a longer one in the same table" {
    var slots: [4]Slot = @splat(.{});
    const long: Rule = .{ .label = "", .max_requests = 1, .duration = 180, .slots = &slots, .seed = 1 };
    const short: Rule = .{ .label = "", .max_requests = 1, .duration = 3, .slots = &slots, .seed = 2 };
    try std.testing.expect(long.consume("a", 1));
    for (0..50) |i| {
        var buffer: [8]u8 = undefined;
        try std.testing.expect(short.consume(try std.fmt.bufPrint(&buffer, "{d}", .{i}), @intCast(10 + i * 3)));
    }
    try std.testing.expect(!long.consume("a", 180));
    try std.testing.expect(long.consume("a", 181));

    // Also in a full table.
    slots = @splat(.{});
    try std.testing.expect(long.consume("a", 1));
    for (0..50) |i| {
        var buffer: [8]u8 = undefined;
        try std.testing.expect(short.consume(try std.fmt.bufPrint(&buffer, "{d}", .{i}), 2));
    }
    try std.testing.expect(!long.consume("a", 3));
}
