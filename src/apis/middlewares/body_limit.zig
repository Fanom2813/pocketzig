// Ported from: apis/middlewares_body_limit.go (App supplies the collection limit)
const std = @import("std");
const Event = @import("../../tools/router/Event.zig");
const Router = @import("../../tools/router/Router.zig");
pub const default_limit = 32 << 20;
pub const middleware: Router.Middleware = .{ .id = "pbBodyLimit", .priority = -990, .call = applyDefault };

fn applyDefault(e: *Event) Event.Error!void {
    try apply(e, default_limit);
}
pub fn apply(e: *Event, limit: usize) Event.Error!void {
    e.limit = if (limit == 0) std.math.maxInt(usize) else limit;
    if ((e.length orelse 0) > e.limit) return error.TooLarge;
    try e.next();
}

fn bindTwice(e: *Event) Event.Error!void {
    _ = try e.bindAny();
    try e.json(200, try e.bindAny());
}
test "BodyLimitMiddleware eager and lazy exact and oversized, reread and EOF" {
    for ([_]usize{ default_limit, 20 }) |limit| {
        for ([_]bool{ true, false }) |lazy| {
            for ([_]usize{ 0, 2 }) |extra| {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const body = try a.alloc(u8, limit + extra);
                @memset(body, 'a');
                body[0] = '"';
                body[body.len - 1] = '"';
                var input: std.Io.Reader = .fixed(body);
                var e: Event = .{
                    .arena = a,
                    .method = "POST",
                    .input = &input,
                    .length = if (lazy) null else body.len,
                    .incoming = &.{.{ .key = "Content-Type", .value = "application/json" }},
                    .chain = &.{.{ .call = bindTwice }},
                };
                apply(&e, limit) catch |err| try e.handleError(err);
                try std.testing.expect(e.code == @as(u10, if (extra == 0) 200 else 413));
                if (extra == 0 and lazy) try std.testing.expectEqualStrings(body, try e.readBody());
            }
        }
    }
}

fn readRaw(e: *Event) Event.Error!void {
    try e.string(200, try e.readBody());
}
test "BodyLimitMiddleware raw read of a body exactly at the limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "\"aaaaaaaaaaaaaaaaaa\""; // 20 bytes
    var input: std.Io.Reader = .fixed(body);
    var e: Event = .{ .arena = arena.allocator(), .input = &input, .chain = &.{.{ .call = readRaw }} };
    try apply(&e, body.len);
    try std.testing.expectEqualStrings(body, e.output);
}
