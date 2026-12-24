// Ported from: apis/middlewares.go (securityHeaders)
const Event = @import("../../tools/router/Event.zig");
const Router = @import("../../tools/router/Router.zig");
pub const middleware: Router.Middleware = .{ .id = "pbSecurityHeaders", .priority = -1010, .call = apply };

pub fn apply(e: *Event) Event.Error!void {
    try e.header("X-XSS-Protection", "1; mode=block");
    try e.header("X-Content-Type-Options", "nosniff");
    try e.header("X-Frame-Options", "SAMEORIGIN");
    try e.header("Cross-Origin-Opener-Policy", "same-origin");
    try e.next();
}
