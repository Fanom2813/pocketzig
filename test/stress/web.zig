//! Time and allocations of an ordinary JSON GET through the router, the middlewares and Event, with the request in memory.
//! Build with -Doptimize=ReleaseFast. The clock of a virtual machine can jump, so the best of several rounds counts.
const std = @import("std");
const pocketzig = @import("pocketzig");
const Router = pocketzig.tools.router.Router;
const Event = pocketzig.tools.router.Event;
const middlewares = pocketzig.apis.middlewares;
const rate_limit = middlewares.rate_limit;
const A = std.mem.Allocator;

/// Counts what the request takes from its arena.
const Counting = struct {
    child: A,
    calls: usize = 0,
    bytes: usize = 0,

    fn allocator(self: *Counting) A {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.bytes += len;
        return self.child.rawAlloc(len, alignment, ra);
    }
    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(buf, alignment, len, ra);
        if (ok and len > buf.len) self.bytes += len - buf.len;
        return ok;
    }
    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const result = self.child.rawRemap(buf, alignment, len, ra);
        if (result != null and len > buf.len) self.bytes += len - buf.len;
        return result;
    }
    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(buf, alignment, ra);
    }
};

var slots: [256]rate_limit.Slot = @splat(.{});
const rules = [_]rate_limit.Rule{.{ .label = "/api/", .max_requests = std.math.maxInt(u32), .duration = 10, .slots = &slots }};

fn limit(e: *Event) Event.Error!void {
    try rate_limit.apply(e, .{ .rules = &rules, .now = 1, .ip = e.remoteIP() });
}

fn view(e: *Event) Event.Error!void {
    var record: pocketzig.tools.json.Object = .empty;
    try record.ensureTotalCapacity(e.arena, 6);
    record.putAssumeCapacity("collectionId", .{ .string = "pbc_3142635823" });
    record.putAssumeCapacity("collectionName", .{ .string = "posts" });
    record.putAssumeCapacity("id", .{ .string = try e.pathValue("id") });
    record.putAssumeCapacity("title", .{ .string = "Hello" });
    record.putAssumeCapacity("public", .{ .bool = true });
    record.putAssumeCapacity("views", .{ .integer = 42 });
    try e.json(200, .{ .object = record });
}

fn request(mux: Router.Mux, a: A) !usize {
    var e: Event = .{
        .arena = a,
        .path = "/api/collections/posts/records/q1w2e3r4t5y6u7i",
        .remote = "192.0.2.1",
        .incoming = &.{
            .{ .key = "Host", .value = "example.com" },
            .{ .key = "User-Agent", .value = "stress" },
            .{ .key = "Accept", .value = "application/json" },
            .{ .key = "Accept-Encoding", .value = "gzip" },
            .{ .key = "Authorization", .value = "token" },
            .{ .key = "Origin", .value = "https://app.example.com" },
        },
    };
    defer e.deinit();
    try mux.serve(&e, null);
    if (e.status() != 200) return error.WrongAnswer;
    return e.output.len;
}

/// The clock can go back on a virtual machine.
fn keep(best: *i96, spent: std.Io.Duration) void {
    const ns = spent.toNanoseconds();
    if (ns > 0) best.* = @min(best.*, ns);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var setup: std.heap.ArenaAllocator = .init(init.gpa);
    defer setup.deinit();
    var router: Router = .{ .arena = setup.allocator() };
    _ = try router.bind(middlewares.cors.middleware);
    _ = try router.bind(middlewares.panic_recover.middleware);
    _ = try router.bind(middlewares.security_headers.middleware);
    _ = try router.bind(middlewares.body_limit.middleware);
    _ = try router.bind(.{ .id = rate_limit.id, .priority = rate_limit.priority, .call = limit });
    const api = try router.group("/api");
    // About as many routes as PocketBase has.
    for (0..20) |i| {
        const prefix = try setup.allocator().print("/part{d}", .{i});
        _ = try api.get(prefix, view);
        _ = try api.post(prefix, view);
        const item = try setup.allocator().print("/part{d}/{{id}}", .{i});
        _ = try api.get(item, view);
        _ = try api.patch(item, view);
        _ = try api.delete(item, view);
    }
    _ = try api.get("/collections/{collection}/records", view);
    _ = try api.get("/collections/{collection}/records/{id}", view);
    const mux = try router.buildMux();

    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    var counting: Counting = .{ .child = arena.allocator() };
    const size = try request(mux, counting.allocator());
    std.debug.print("answer {d} bytes, {d} allocations, {d} bytes from the arena\n", .{ size, counting.calls, counting.bytes });

    const count = 200_000;
    const paths = [_][]const u8{ "/api/collections/posts/records/q1w2e3r4t5y6u7i", "/api/part19/q1w2e3r4t5y6u7i", "/api/part7" };
    var best: [2]i96 = @splat(std.math.maxInt(i96));
    var sum: usize = 0;
    for (0..7) |_| {
        var start: std.Io.Timestamp = .now(io, .awake);
        for (0..count) |_| {
            var path: []const u8 = paths[sum % paths.len];
            std.mem.doNotOptimizeAway(&path);
            const found = mux.match("GET", path);
            if (found != .found) return error.WrongAnswer;
            sum +%= found.found.pattern.parts.len;
        }
        keep(&best[0], start.durationTo(.now(io, .awake)));
        start = .now(io, .awake);
        for (0..count) |_| {
            _ = arena.reset(.retain_capacity);
            sum +%= try request(mux, arena.allocator());
        }
        keep(&best[1], start.durationTo(.now(io, .awake)));
    }
    std.mem.doNotOptimizeAway(sum);
    std.debug.print("match {d} ns, request {d} ns\n", .{ @divTrunc(best[0], count), @divTrunc(best[1], count) });
}
