// Ported from: apis/health.go
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const json = @import("../tools/json.zig");

pub fn bind(api: *Router) !void {
    _ = try api.get("/health", health);
}

fn health(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var details: json.Object = .empty;
    if (a.hasSuperuserAuth()) {
        const common = [_][]const u8{ "CF-Connecting-IP", "Fly-Client-IP", "X-Forwarded-For" };
        const header = found: {
            for (a.settings.value.trusted_proxy.headers) |name| {
                if (e.requestHeader(name).len != 0) break :found name;
            }
            for (common) |name| {
                if (e.requestHeader(name).len != 0) break :found name;
            }
            break :found "";
        };
        try details.put(e.arena, "canBackup", .{ .bool = !a.app.shared.active_backup.load(.acquire) });
        // Sorted, as Go writes a map.
        try details.put(e.arena, "possibleProxyHeader", .{ .string = header });
        try details.put(e.arena, "realIP", .{ .string = try a.realIP() });
    }
    var response: json.Object = .empty;
    try response.put(e.arena, "message", .{ .string = "API is healthy." });
    try response.put(e.arena, "code", .{ .integer = 200 });
    try response.put(e.arena, "data", .{ .object = details });
    try e.json(200, .{ .object = response });
}
