// Partial port of: apis/middlewares.go (missing: benign transport error classification, raw log details, panic interception)
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const Middleware = @import("../tools/router/Router.zig").Middleware;
const ApiEvent = @import("ApiEvent.zig");
const limiter = @import("middlewares/rate_limit.zig");
const Bytes = []const u8;
const Timestamp = std.Io.Timestamp;

pub const panicRecover = @import("middlewares/panic_recover.zig").middleware;
pub const securityHeaders = @import("middlewares/security_headers.zig").middleware;
pub const bodyLimit = @import("middlewares/body_limit.zig").middleware;
pub const activityLogger: Middleware = .{ .id = "pbActivityLogger", .priority = -1040, .call = activity };
pub const loadAuthToken: Middleware = .{ .id = "pbLoadAuthToken", .priority = -1020, .call = load };
pub const rejectUnknownToken: Middleware = .{ .id = "pbRejectUnknownToken", .priority = 9999, .call = reject };
pub const superuserIPsWhitelist: Middleware = .{ .id = "pbSuperuserIPsWhitelist", .priority = -1015, .call = whitelist };
pub const rateLimit: Middleware = .{ .id = limiter.id, .priority = limiter.priority, .call = limit };
pub const wwwRedirect: Middleware = .{ .id = "pbWWWRedirect", .priority = -99999, .call = redirect };
pub const requireGuestOnly: Middleware = .{ .id = "pbRequireGuestOnly", .call = guest };
pub const requireSuperuserAuth: Middleware = .{ .id = "pbRequireSuperuserAuth", .call = requireAuth(&.{"_superusers"}).call };
pub const skipSuccessActivityLog: Middleware = .{ .id = "pbSkipSuccessActivityLog", .call = skip };
const skip_key = "__skipSuccessActivityLogger";
const unauthorized = "The request requires valid record authorization token.";

fn api(e: *Event) Event.Error!*ApiEvent {
    return e.api orelse error.Internal;
}

fn token(e: *Event) Bytes {
    const raw = e.requestHeader("Authorization");
    return if (raw.len > 7 and std.ascii.eqlIgnoreCase(raw[0..7], "Bearer ")) raw[7..] else raw;
}

fn load(e: *Event) Event.Error!void {
    const a = try api(e);
    const raw = token(e);
    if (a.auth == null and raw.len != 0) {
        const now = Timestamp.now(a.app.io(), .real).toSeconds();
        a.auth = @import("../core/record_query.zig").findAuthRecordByToken(a.app, e.arena, a.collections, raw, &.{"auth"}, now) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }
    try e.next();
}

fn reject(e: *Event) Event.Error!void {
    if ((try api(e)).auth == null and token(e).len != 0)
        return e.unauthorizedError("", .{ .text = "unknown authorization token" });
    try e.next();
}

fn whitelist(e: *Event) Event.Error!void {
    const a = try api(e);
    const ips = a.settings.value.superuser_ips;
    if (a.hasSuperuserAuth() and ips.len != 0 and !limiter.excluded(try a.realIP(), ips))
        return e.forbiddenError("", .{ .text = "superuser IP is not whitelisted" });
    try e.next();
}

fn limit(e: *Event) Event.Error!void {
    const a = try api(e);
    const settings = a.settings.value.rate_limits;
    if (!settings.enabled or a.hasSuperuserAuth()) return e.next();
    const ip = try a.realIP();
    if (ip.len == 0 or limiter.excluded(ip, settings.excluded_ips)) return e.next();
    const pattern = if (e.pattern) |p| p.str else e.path;
    const path = try @import("../tools/router/Pattern.zig").decode(e.arena, e.path);
    const method_path = try e.arena.print("{s} {s}", .{ e.method, path });
    var labels = [_]Bytes{ "", "", method_path, path };
    var scope = pattern;
    var first: usize = 2;
    if (std.mem.endsWith(u8, pattern, "/{collection}/records") or std.mem.endsWith(u8, pattern, "/{collection}/records/{id}")) {
        if (a.collections.find(try e.pathValue("collection"))) |c| {
            const action: Bytes = if (std.mem.eql(u8, e.method, "POST")) "create" else if (std.mem.eql(u8, e.method, "PATCH")) "update" else if (std.mem.eql(u8, e.method, "DELETE")) "delete" else if (std.mem.endsWith(u8, pattern, "/{id}")) "view" else "list";
            labels[0] = try e.arena.print("{s}:{s}", .{ c.name, action });
            labels[1] = try e.arena.print("*:{s}", .{action});
            scope = try e.arena.print("{s}/{s}/{s}", .{ c.id, pattern, action });
            first = 0;
        }
    }
    const source = settings.findRateLimitRule(labels[first..], &.{ "", if (a.auth == null) "@guest" else "@auth" }) orelse return e.next();
    const key = try e.arena.print("{s}/{s}/{s}/{d}/{d}", .{ scope, source.label, source.audience, source.max_requests, source.duration });
    const rule: limiter.Rule = .{
        .label = source.label, .slots = a.limits,
        .seed = std.hash.Wyhash.hash(0, key),
        .max_requests = std.math.cast(u32, source.max_requests) orelse return error.Internal,
        .duration = std.math.cast(u32, source.duration) orelse return error.Internal,
    };
    const now = std.math.cast(u32, Timestamp.now(a.app.io(), .real).toSeconds()) orelse return error.Internal;
    if (!rule.consume(ip, now)) return e.tooManyRequestsError("", .none);
    try e.next();
}

fn guest(e: *Event) Event.Error!void {
    if ((try api(e)).auth != null) return e.badRequestError("The request can be accessed only by guests.", .none);
    try e.next();
}

pub fn requireAuth(comptime names: []const Bytes) Middleware {
    return .{ .id = "pbRequireAuth", .call = struct {
        fn check(e: *Event) Event.Error!void {
            const auth = (try api(e)).auth orelse return e.unauthorizedError(unauthorized, .none);
            if (names.len == 0) return e.next();
            for (names) |name| if (std.mem.eql(u8, name, auth.collection.name)) return e.next();
            return e.forbiddenError("The authorized record is not allowed to perform this action.", .none);
        }
    }.check };
}

pub fn requireSuperuserOrOwnerAuth(comptime param: Bytes) Middleware {
    return .{ .id = "pbRequireSuperuserOrOwnerAuth", .call = struct {
        fn check(e: *Event) Event.Error!void {
            const a = try api(e);
            const auth = a.auth orelse return e.unauthorizedError("The request requires superuser or record authorization token.", .none);
            if (!a.hasSuperuserAuth() and !std.mem.eql(u8, auth.id, try e.pathValue(if (param.len == 0) "id" else param)))
                return e.forbiddenError("You are not allowed to perform this request.", .none);
            try e.next();
        }
    }.check };
}

pub fn requireSameCollectionContextAuth(comptime param: Bytes) Middleware {
    return .{ .id = "pbRequireSameCollectionContextAuth", .call = struct {
        fn check(e: *Event) Event.Error!void {
            const a = try api(e);
            const auth = a.auth orelse return e.unauthorizedError(unauthorized, .none);
            if (a.collections.find(try e.pathValue(if (param.len == 0) "collection" else param))) |c| {
                if (std.mem.eql(u8, c.id, auth.collection.id)) return e.next();
            }
            return e.forbiddenError(try e.arena.print("The request requires auth record from {s} collection.", .{auth.collection.name}), .none);
        }
    }.check };
}

fn uri(e: *Event) Event.Error!Bytes {
    if (e.query_string.len == 0) return e.path;
    return e.arena.print("{s}?{s}", .{ e.path, e.query_string });
}

fn redirect(e: *Event) Event.Error!void {
    const host = e.requestHeader("Host");
    if (std.mem.startsWith(u8, host, "www.")) {
        for ((try api(e)).redirect_hosts) |allowed| {
            if (std.mem.eql(u8, host, allowed))
                return e.redirect(307, try e.arena.print("{s}://{s}{s}", .{ if (e.isTLS()) "https" else "http", host[4..], try uri(e) }));
        }
    }
    try e.next();
}

fn skip(e: *Event) Event.Error!void {
    try e.set(skip_key, .{ .bool = true });
    try e.next();
}

fn activity(e: *Event) Event.Error!void {
    const a = try api(e);
    if (a.logger == null or a.settings.value.logs.max_days == 0) return e.next();
    const start = Timestamp.now(a.app.io(), .awake);
    const result = e.next();
    const ok = if (result) |_| e.code >= 200 and e.code < 400 else |_| false;
    if (!ok or e.get(skip_key) == null) log(a, start, ok) catch |err| {
        if (a.logger) |logger| logger.log(.err, @errorName(err), &.{});
    };
    return result;
}

fn cut(s: Bytes, max: usize) Bytes {
    return s[0..@min(s.len, max)];
}

fn log(a: *ApiEvent, start: Timestamp, ok: bool) Event.Error!void {
    const logger = a.logger orelse return;
    const e = a.event;
    const settings = a.settings.value.logs;
    const elapsed = start.durationTo(Timestamp.now(a.app.io(), .awake)).toNanoseconds();
    const method = cut(e.method, 50);
    const url = cut(try uri(e), 3000);
    var attrs: std.ArrayList(@import("../tools/logger.zig").Attr) = .empty;
    try attrs.appendSlice(e.arena, &.{
        .{ .key = "type", .value = .{ .string = "request" } },
        .{ .key = "url", .value = .{ .string = url } },
        .{ .key = "method", .value = .{ .string = method } },
        .{ .key = "referer", .value = .{ .string = cut(e.requestHeader("Referer"), 2000) } },
        .{ .key = "userAgent", .value = .{ .string = cut(e.requestHeader("User-Agent"), 2000) } },
        .{ .key = "status", .value = .{ .integer = e.code } },
        .{ .key = "execTime", .value = .{ .float = @as(f64, @floatFromInt(elapsed)) / 1e6 } },
        .{ .key = "auth", .value = .{ .string = if (a.auth) |r| r.collection.name else "" } },
    });
    if (e.failure) |f| try attrs.append(e.arena, .{ .key = "error", .value = .{ .string = f.message } });
    if (e.get("pbLogMeta")) |v| try attrs.append(e.arena, .{ .key = "meta", .value = v });
    if (a.auth) |r| {
        if (settings.log_auth_id) try attrs.append(e.arena, .{ .key = "authId", .value = .{ .string = r.id } });
    }
    if (settings.log_ip) {
        try attrs.append(e.arena, .{ .key = "userIP", .value = .{ .string = try a.realIP() } });
        try attrs.append(e.arena, .{ .key = "remoteIP", .value = .{ .string = e.remoteIP() } });
    }
    const decoded = try @import("../tools/router/Pattern.zig").decode(e.arena, url);
    logger.log(if (ok) .info else .err, try e.arena.print("{s} {s}", .{ method, decoded }), attrs.items);
}
