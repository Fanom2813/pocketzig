// Partial port of: core/event_request.go (missing: IPv6 zone identifiers)
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const App = @import("../core/App.zig");
const Info = @import("../core/request_info.zig");
pub const Enrich = *const fn (*@This(), []const *@import("../core/Record.zig")) anyerror!void;
const Self = @This();
const Bytes = []const u8;

/// The optFinalizer of Go's record handlers. It runs once, after the change and before the hooks end.
pub const Finalizer = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) @import("../tools/router/Event.zig").Error!void,
    ran: bool = false,

    pub fn run(f: *Finalizer) @import("../tools/router/Event.zig").Error!void {
        if (f.ran) return;
        f.ran = true;
        try f.call(f.context);
    }
};

event: *Event,
app: App,
collections: *@import("../core/collections.zig").Snapshot,
settings: *@import("../core/settings_model.zig").Snapshot,
auth: ?*@import("../core/Record.zig") = null,
enrich: ?Enrich = @import("record_enrich.zig").enrich,
timing: []@import("middlewares/rate_limit.zig").Slot = &.{},
background: ?*std.Io.Group = null,
hooks: ?*@import("request_hooks.zig").Hooks = null,
cached: ?Info = null,
logger: ?*@import("../core/log_printer.zig").LogWriter = null,
limits: []@import("middlewares/rate_limit.zig").Slot = &.{},
/// Counters of OAuth2 states. Clients make these up, so they must not push out the counters in `limits`.
states: []@import("middlewares/rate_limit.zig").Slot = &.{},
redirect_hosts: []const Bytes = &.{},
cors_origins: []const Bytes = &.{},
/// Set for a request of a batch whose request hooks have handlers: what follows it runs inside them.
finalizer: ?*Finalizer = null,

/// Attach at a stable address for the duration of dispatch.
pub fn init(self: *Self, event: *Event, app: App) !void {
    if (event.api != null) return error.AlreadyAttached;
    self.* = .{
        .event = event,
        .app = app,
        .collections = try app.collections(),
        .settings = app.settings(),
    };
    event.api = self;
}

pub fn deinit(self: *Self) void {
    self.event.api = null;
    self.settings.release();
    self.collections.release();
}

pub fn hasSuperuserAuth(self: *const Self) bool {
    return (Info{ .auth = self.auth }).hasSuperuserAuth();
}

fn pairs(e: *Event, source: []const Event.Pair) Event.Error![]const Info.Pair {
    const result = try e.arena.alloc(Info.Pair, source.len);
    for (result, source) |*dst, src| dst.* = .{ .name = src.key, .value = src.value };
    return result;
}

/// Borrowed until dispatch ends. Header names are normalized by Info.header.
pub fn requestInfo(self: *Self) Event.Error!*Info {
    const e = self.event;
    if (self.cached == null) {
        const body = try e.bindBody();
        self.cached = .{
            .method = e.method,
            .body = switch (body) {
                .object => body.object,
                .null => .empty,
                else => return error.BadRequest,
            },
            .query = try pairs(e, try e.query()),
            .headers = try pairs(e, e.incoming),
        };
    }
    const info = if (self.cached) |*value| value else return error.Internal;
    info.auth = self.auth;
    info.context = Info.context_default;
    if (e.get("infoContext")) |v| {
        if (v == .string and v.string.len != 0) info.context = v.string;
    }
    return info;
}

fn firstValid(e: *Event, iterator: anytype) Event.Error!?Bytes {
    var it = iterator;
    while (it.next()) |part| {
        const ip = std.Io.net.IpAddress.parse(std.mem.trim(u8, part, " \t\r\n"), 0) catch continue;
        return try Event.formatIP(e.arena, ip);
    }
    return null;
}

/// The proxy controls the last occurrence of a repeated header.
pub fn realIP(self: *const Self) Event.Error!Bytes {
    const e = self.event;
    const proxy = self.settings.value.trusted_proxy;
    for (proxy.headers) |name| {
        var line = e.requestHeader(name);
        for (e.incoming) |h| {
            if (std.ascii.eqlIgnoreCase(h.key, name)) line = h.value;
        }
        const ip = if (proxy.use_leftmost_ip)
            try firstValid(e, std.mem.splitScalar(u8, line, ','))
        else
            try firstValid(e, std.mem.splitBackwardsScalar(u8, line, ','));
        if (ip) |address| return address;
    }
    return e.remoteIP();
}
