// Partial port of: apis/serve.go (missing: HTTPS, ACME, installer, listener fields on ServeEvent)
const std = @import("std");
const dusty = @import("dusty");
const base = @import("base.zig");
const bootstrap = @import("../core/bootstrap.zig");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const server_limits = @import("../tools/net/server.zig");
const cors = @import("middlewares/cors.zig");
const Bytes = []const u8;
const Adapter = struct {
    handler: base.Handler,
    tmp: ?std.Io.Dir,

    pub fn notFound(self: *Adapter, req: *dusty.Request, res: *dusty.Response) !void {
        try Event.serveWith(&self.handler, req, res, self.tmp);
    }
};

pub const File = struct { path: Bytes, mime: Bytes, bytes: Bytes };
const csp = "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' http://127.0.0.1:* https://tile.openstreetmap.org data: blob:; connect-src 'self' http://127.0.0.1:* https://nominatim.openstreetmap.org; script-src 'self' http://127.0.0.1:*; frame-ancestors 'none'";

pub fn bindUI(router: *Router, comptime files: []const File, comptime dev: bool) !void {
    if (files.len == 0) return;
    const route = try router.get("/_/{path...}", struct {
        fn serve(e: *Event) Event.Error!void {
            try e.set("__skipSuccessActivityLogger", .{ .bool = true });
            const path = try e.pathValue("path");
            if (std.mem.eql(u8, path, "index.html")) return base.redirectPath(e, "/_/");
            if (!dev and path.len != 0 and e.responseHeader("Cache-Control").len == 0)
                try e.header("Cache-Control", "max-age=1209600, stale-while-revalidate=86400");
            if (e.responseHeader("Content-Security-Policy").len == 0) try e.header("Content-Security-Policy", csp);
            const key = if (path.len == 0) "index.html" else path;
            for (files) |file| {
                if (std.mem.eql(u8, key, file.path)) return e.blob(200, file.mime, file.bytes);
            }
            return e.notFoundError("File not found", .none);
        }
    }.serve);
    try route.bind(@import("middlewares/gzip.zig").middleware);
}

const Server = dusty.Server(Adapter);
pub const Options = struct {
    /// Only the listeners and the body limit are taken from it: the rest is `tools/net/server.zig`'s.
    config: dusty.ServerConfig,
    /// The origins that CORS allows (`--origins`).
    origins: []const Bytes = &.{"*"},
    hooks: ?*@import("request_hooks.zig").Hooks = null,
    enrich: @import("ApiEvent.zig").Enrich = @import("record_enrich.zig").enrich,
    tmp: ?std.Io.Dir = null,
    redirect_hosts: []const Bytes = &.{},
    counter_capacity: usize = 4096,
};

/// Keep the router arena, options and bootstrapped app alive until run returns.
/// Cancel the owning Io task to stop Dusty before terminating the app.
pub fn run(boot: bootstrap.Bootstrapped, router: *Router, options: Options) !void {
    try router.bind(.{ .id = cors.middleware.id, .priority = cors.middleware.priority, .call = allowOrigins });
    if (options.redirect_hosts.len != 0) try router.bind(@import("middlewares.zig").wwwRedirect);
    const start: Start = .{ .boot = boot, .router = router, .options = options };
    try bootstrap.serve(boot.app, router.arena, start, Start.listen);
}

fn allowOrigins(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    try cors.apply(e, .{ .origins = a.cors_origins });
}

const Start = struct {
    boot: bootstrap.Bootstrapped,
    router: *Router,
    options: Options,

    fn listen(self: Start, event: *@import("../core/events.zig").ServeEvent) anyerror!void {
        const limits = try event.arena.alloc(@import("middlewares/rate_limit.zig").Slot, self.options.counter_capacity);
        for (limits) |*slot| slot.* = .{};
        const timing = try event.arena.alloc(@import("middlewares/rate_limit.zig").Slot, self.options.counter_capacity);
        for (timing) |*slot| slot.* = .{};
        const states = try event.arena.alloc(@import("middlewares/rate_limit.zig").Slot, self.options.counter_capacity);
        for (states) |*slot| slot.* = .{};
        // Without these nothing is broadcast.
        try @import("realtime.zig").bindEvents(event.app);
        var background: std.Io.Group = .init;
        defer background.cancel(event.app.io());
        var adapter: Adapter = .{
            .tmp = self.options.tmp,
            .handler = .{
                .app = event.app,
                .hooks = self.options.hooks,
                .background = &background,
                .timing = timing,
                .enrich = self.options.enrich,
                .mux = try self.router.buildMux(),
                .logger = self.boot.logger,
                .limits = limits,
                .states = states,
                .redirect_hosts = self.options.redirect_hosts,
                .cors_origins = self.options.origins,
            },
        };
        var config = server_limits.config(.{ .listeners = self.options.config.listeners });
        config.request.max_body_size = self.options.config.request.max_body_size;
        var server = Server.init(event.app.shared.gpa, event.app.io(), config, &adapter);
        defer server.deinit();
        try server_limits.run(&server, event.app.io(), &event.app.shared.subscriptions);
    }
};
