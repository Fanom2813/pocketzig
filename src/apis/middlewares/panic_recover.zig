// Partial port of: apis/middlewares.go panicRecover (missing: panic interception and stack logging)
// A Zig panic ends the process and handlers return errors, so there is nothing to recover: errors pass on to the
// middlewares around this one and to the router, as in Go. The middleware keeps its place and id for `unbind`.
const std = @import("std");
const Event = @import("../../tools/router/Event.zig");
const Router = @import("../../tools/router/Router.zig");
pub const middleware: Router.Middleware = .{ .id = "pbPanicRecover", .priority = -1030, .call = apply };

pub fn apply(e: *Event) Event.Error!void {
    try e.next();
}

fn failing(_: *Event) Event.Error!void {
    return error.Internal;
}
test "PanicRecover passes returned errors on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var e: Event = .{ .arena = arena.allocator(), .chain = &.{.{ .call = failing }} };
    try std.testing.expectError(error.Internal, apply(&e));
    try std.testing.expect(!e.written());
}
